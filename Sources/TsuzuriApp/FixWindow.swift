import AppKit
import ApplicationServices
import Observation
import SwiftUI
import TsuzuriCore
import TsuzuriEngines

/// 使うアプリで選ばれた字を読む(設計書「誤りに気づいたときに直す(段階5)」)。
/// アクセシビリティ API の選ばれた文字の属性で読み、読めないアプリ(Electron 製など)ではクリップボードを借りて ⌘C で読み、すぐ戻す
enum SelectionReader {
    /// 読んだ選択。貼り直す直前に同じ所かを確かめるため、入力欄の要素と範囲も残す
    struct Selection {
        let text: String
        let anchor: SelectionAnchor
        /// アクセシビリティで読めたときの入力欄
        let element: AXUIElement?

        /// 貼る直前に読み直した選択と比べ、同じ所がまだ選ばれているか
        func stillSelected(_ current: Selection?) -> Bool {
            let sameElement = element.map { original in current?.element.map { CFEqual(original, $0) } ?? false }
            return PasteBack.canPaste(original: anchor, current: current?.anchor, sameElement: sameElement)
        }
    }

    /// - Parameter pid: 読むアプリ(いちばん前のアプリ)。⌘C で読むとき、待つ間に前のアプリが替わっていないかを見る
    static func read(pid: pid_t) async -> Selection? {
        if let selection = accessibilitySelection(pid: pid), !selection.text.isEmpty { return selection }
        guard let text = await copySelection(pid: pid) else { return nil }
        return Selection(text: text, anchor: SelectionAnchor(pid: pid, text: text, range: nil), element: nil)
    }

    static func accessibilitySelection(pid: pid_t) -> Selection? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected) == .success,
              let text = selected as? String else { return nil }
        // 範囲が読めないと、貼る直前に同じ所かを確かめられない(その場合は貼らない)
        var rangeValue: CFTypeRef?
        var range: Range<Int>?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
           let rangeValue, CFGetTypeID(rangeValue) == AXValueGetTypeID() {
            var cfRange = CFRange()
            if AXValueGetValue(rangeValue as! AXValue, .cfRange, &cfRange) {
                range = cfRange.location..<(cfRange.location + cfRange.length)
            }
        }
        return Selection(text: text, anchor: SelectionAnchor(pid: pid, text: text, range: range), element: element)
    }

    static let copyTimeout = Duration.milliseconds(300)
    static let copyPollInterval = Duration.milliseconds(20)

    /// ⌘C を送って選んだ字を写し、元の中身へ戻す。何も選ばれていなければ nil。
    /// 変化が自分の ⌘C によるものと確かめられないとき(2回以上変わった・前のアプリが替わった)は、読まず、戻しもしない
    /// (待つ間に本人やほかのアプリがしたコピーを取り込んだり、消したりしないため)
    static func copySelection(pid: pid_t) async -> String? {
        let pasteboard = NSPasteboard.general
        let saved = Paster.snapshot(pasteboard)
        let before = pasteboard.changeCount
        sendCommandC()
        var waited = Duration.zero
        while pasteboard.changeCount == before, waited < copyTimeout {
            try? await Task.sleep(for: copyPollInterval)
            waited += copyPollInterval
        }
        let copied = pasteboard.changeCount
        guard copied != before else { return nil }
        let sameApp = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        guard CopyCheck.isOurCopy(before: before, after: copied, sameApp: sameApp) else { return nil }
        let text = pasteboard.string(forType: .string)
        if CopyCheck.canRestore(copied: copied, now: pasteboard.changeCount) {
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
        return text
    }

    static func sendCommandC() {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        let cKey: CGKeyCode = 8
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: cKey, keyDown: keyDown) else { continue }
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: KeyMonitor.syntheticMarker)
            event.post(tap: .cghidEventTap)
        }
    }
}

/// 直す窓の中身。出た字・正しい表記・読みを打ち、辞書に入れる。すでにある語なら、その語の置き換え元に足す
@Observable
final class FixModel {
    /// 選んだ字が長すぎるときは、文を選んだとみなして窓の中で選び直してもらう
    static let maximumSelection = 30

    var heard: String {
        didSet { if heard != oldValue { modeTouched = false } }
    }
    var surface = ""
    var reading = ""
    var modeChoice: InsertionMode = .replace
    /// 本人が扱いを選んだか(選んでいなければ、出た字と表記から初期値を決める)
    var modeTouched = false
    /// 選ばずに押したとき、窓の中で選ぶための直前の文
    let context: String?
    /// 使うアプリで字を選んで押したか(選んでいれば、入れたあとにその所へ正しい表記を貼る)
    let fromSelection: Bool
    private(set) var readingSuggestions: [String] = []
    private(set) var suggestingReadings = false
    private(set) var message: String?

    @ObservationIgnored let dictionary: DictionaryStore
    @ObservationIgnored var onFinish: ((DictionaryFix.Result?) -> Void)?

    init(heard: String, context: String?, fromSelection: Bool, dictionary: DictionaryStore) {
        self.heard = heard
        self.context = context
        self.fromSelection = fromSelection
        self.dictionary = dictionary
        if let reading = DictionaryTerms.reading(heard) { self.reading = reading }
        surface = suggestions.first ?? ""
    }

    var entries: [DictionaryEntry] { dictionary.dictionary.entries }

    /// 表記の欄に出す候補(打った字で始まる語・含む語と、出た字に読みが近い語)
    var suggestions: [String] {
        FixSuggestions.suggest(typed: surface, heard: heard, entries: entries)
            .filter { DictionaryTerms.key($0) != DictionaryTerms.key(surface) || surface.isEmpty }
    }

    /// 打った表記と同じ語とみなせる、辞書の語
    var existing: DictionaryEntry? {
        DictionaryTerms.index(of: surface, in: entries).map { entries[$0] }
    }

    var canReplace: Bool { TermReplacer.kind(of: heard) != .unsupported }

    var mode: InsertionMode {
        get { modeTouched ? modeChoice : InsertionMode.initial(heard: heard, surface: surface) }
        set {
            modeChoice = newValue
            modeTouched = true
        }
    }

    var canSubmit: Bool {
        !heard.trimmingCharacters(in: .whitespaces).isEmpty && !surface.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// どの語に足すかの説明
    var destination: String {
        guard !surface.trimmingCharacters(in: .whitespaces).isEmpty else { return "正しい表記を打つと、辞書の語を候補に出します" }
        if let existing {
            let variants = existing.from.count
            return "辞書にある「\(existing.surface)」に足します(化けた表記 \(variants)つ)"
        }
        return "新しい語として足します"
    }

    func choose(_ surface: String) {
        self.surface = surface
        if let entry = existing, !entry.hintReadings.isEmpty, DictionaryTerms.reading(reading) == DictionaryTerms.reading(heard) {
            // すでに読みを持つ語なら、出た字を読みとして足さない
            reading = ""
        }
    }

    func suggestReadings() {
        let surface = surface.trimmingCharacters(in: .whitespaces)
        guard !surface.isEmpty, !suggestingReadings else { return }
        suggestingReadings = true
        Task {
            defer { suggestingReadings = false }
            do {
                readingSuggestions = try await ReadingSuggester.suggest(for: surface, excluding: existing?.hintReadings ?? [])
                if readingSuggestions.isEmpty { message = "読みの候補は出ませんでした" }
            } catch {
                message = "読みを提案できませんでした(\(error.localizedDescription))"
            }
        }
    }

    func submit() {
        guard canSubmit else { return }
        do {
            let result = try dictionary.applyFix(heard: heard, surface: surface, reading: reading, mode: mode, context: context)
            onFinish?(result)
        } catch {
            message = "\(error)"
        }
    }

    func cancel() {
        onFinish?(nil)
    }
}

/// 直す窓。選んだ所の近くに出し、Return で辞書に入れ、Esc で閉じる
final class FixPanel {
    private var panel: NSPanel?

    func show(_ model: FixModel) {
        close()
        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 440, height: 360),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = "辞書に入れて直す"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: FixView(model: model))
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        var origin = CGPoint(x: mouse.x - 220, y: mouse.y - 380)
        if let visible = screen?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - 448)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - 368)
        }
        panel.setFrameOrigin(origin)
        self.panel = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.close()
        panel = nil
    }
}

struct FixView: View {
    @Bindable var model: FixModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.fromSelection, let context = model.context {
                Text("直す所を選んでください").font(.caption).foregroundStyle(.secondary)
                SelectableText(text: context, selection: $model.heard)
                    .frame(height: 64)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            }
            Text("出た字").font(.caption).foregroundStyle(.secondary)
            if model.fromSelection {
                Text(model.heard).font(.title3.weight(.semibold)).foregroundStyle(.red).lineLimit(1)
            } else {
                TextField("誤って出た字", text: $model.heard).textFieldStyle(.roundedBorder)
            }
            Text("正しい表記").font(.caption).foregroundStyle(.secondary)
            TextField("例: Claude Code", text: $model.surface)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.submit() }
            HStack(spacing: 6) {
                ForEach(model.suggestions, id: \.self) { surface in
                    Button(surface) { model.choose(surface) }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            Text(model.destination).font(.caption).foregroundStyle(model.existing == nil ? Color.secondary : Color.accentColor)
            Text("読み(任意。カタカナかひらがな。Haas-ja へのヒントにだけ使う)").font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(model.existing?.hintReadings.first ?? "例: クロードコード", text: $model.reading)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.submit() }
                Button(model.suggestingReadings ? "待っています…" : "読みを提案") { model.suggestReadings() }
                    .disabled(!ReadingSuggester.isAvailable || model.suggestingReadings || model.surface.isEmpty)
            }
            if !model.readingSuggestions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(model.readingSuggestions, id: \.self) { reading in
                        Button(reading) { model.reading = reading }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
            Picker("出た字の扱い", selection: Binding(get: { model.mode }, set: { model.mode = $0 })) {
                Text("次から置き換える(\(model.heard) → \(model.surface.isEmpty ? "正しい表記" : model.surface))").tag(InsertionMode.replace)
                Text("置き換えない(ヒントだけ。ふつうの語と重なるとき)").tag(InsertionMode.hintOnly)
            }
            .pickerStyle(.radioGroup)
            .disabled(!model.canReplace)
            .help(model.canReplace ? "" : "漢字・かなの字は置き換えに使いません(ヒントだけ)")
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("取り消す") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(model.fromSelection ? "入れて直す" : "辞書に入れる") { model.submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canSubmit)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

/// 選べるが打てない文。選んだ所を `selection` に返す(直す窓で、直前の文から直す所を選ぶ)
struct SelectableText: NSViewRepresentable {
    let text: String
    @Binding var selection: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.font = .systemFont(ofSize: 14)
        view.string = text
        view.drawsBackground = false
        view.delegate = context.coordinator
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let selection: Binding<String>

        init(selection: Binding<String>) {
            self.selection = selection
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let range = view.selectedRange()
            guard range.length > 0, range.length <= FixModel.maximumSelection else { return }
            selection.wrappedValue = (view.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

extension FixPanel {
    /// 動作の確かめ用。直す窓を本物の窓に出し、中身を PNG に写し取る
    static func render(dictionary: DictionaryStore, to directory: URL) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let samples: [(name: String, model: FixModel)] = [
            ("fix-selection", FixModel(heard: "ジェミーニ", context: nil, fromSelection: true, dictionary: dictionary)),
            ("fix-context", FixModel(heard: "", context: "PR を出したので、オルカー で差分を確認してください", fromSelection: false, dictionary: dictionary)),
        ]
        for sample in samples {
            let window = NSWindow(contentViewController: NSHostingController(rootView: FixView(model: sample.model)))
            window.styleMask = [.titled]
            window.title = "辞書に入れて直す"
            window.center()
            window.orderFront(nil)
            try? await Task.sleep(for: .milliseconds(900))
            try? window.contentView?.pngSnapshot()?.write(to: directory.appending(path: "\(sample.name).png"))
            window.close()
        }
    }
}
