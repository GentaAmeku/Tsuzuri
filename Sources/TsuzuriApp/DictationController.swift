import AppKit
import Carbon
import KeyboardShortcuts
import Observation
import os
import TsuzuriCore
import TsuzuriEngines

/// アプリ全体のまとめ役。キーの出来事を状態の移り変わりに通し、録音・認識・整える・貼り付け・履歴をつなぐ。
/// 認識は Mac 内(WhisperKit か Haas-ja)で、止めてから録音をまとめて文字にする。話している途中の文字は Apple の認識で出す
@Observable
final class DictationController {
    enum Phase {
        case idle
        case recording
        case finishing
    }

    private(set) var phase: Phase = .idle
    /// キーの検知が動いているか(アクセシビリティの権限が要る)
    private(set) var isListening = false
    let hud = RecordingHUD()
    let store = AppStore()
    let dictionary: DictionaryStore
    /// 辞書の候補(段階3)
    let candidates: CandidateStore
    let local: LocalRecognizer
    let permissions = Permissions()

    @ObservationIgnored private var machine = HotkeyStateMachine()
    @ObservationIgnored private var keyMonitor: KeyMonitor?
    @ObservationIgnored private var run: DictationRun?
    /// 録音中に Return が押され、貼り付けたあとに Return を送るか(段階4)
    @ObservationIgnored private var submitAfterPaste = false
    /// 止めたときにいちばん前にあったアプリ。貼る前に替わっていたら貼らない(端末などへの打ち込みを防ぐ)
    @ObservationIgnored private var pasteTarget: pid_t?
    /// 話している途中の文字(Apple の認識で表示だけに使う)
    @ObservationIgnored private var livePreview: Task<AppleSpeechLive?, Never>?
    @ObservationIgnored private static let liveLogger = Logger(subsystem: "work.ameku.Tsuzuri", category: "live")
    @ObservationIgnored private var chordTimer: Task<Void, Never>?
    /// 直前に貼った文(直す窓で、選ばずに直すとき)
    @ObservationIgnored private(set) var lastDelivered: String?
    @ObservationIgnored private lazy var settingsWindow = SettingsWindow(controller: self)
    @ObservationIgnored private lazy var dictionaryWindow = DictionaryWindow(store: dictionary, candidates: candidates)
    @ObservationIgnored private let fixPanel = FixPanel()

    init() {
        local = LocalRecognizer(choice: store.localEngine)
        dictionary = DictionaryStore(directory: store.directory)
        candidates = CandidateStore(directory: store.directory, dictionary: dictionary)
        machine.settings = store.hotkeySettings
        // 録音中の表示の停止ボタンは、録音キーで止めたときと同じ流れに通す
        hud.onStop = { [weak self] in _ = self?.handle(.stopButton) }
    }

    /// 録音キーと操作の方式。設定の窓で変えると、次の押下から効く
    var hotkeySettings: HotkeySettings {
        get { store.hotkeySettings }
        set {
            store.hotkeySettings = newValue
            machine.settings = newValue
            keyMonitor?.key = newValue.key
        }
    }

    /// Mac 内の認識。設定の窓とメニューで変えると、前の方を片付けて選んだ方を読み込む
    var localEngine: LocalEngineChoice {
        get { store.localEngine }
        set {
            store.localEngine = newValue
            local.use(newValue)
        }
    }

    var keyLabel: String { store.hotkeySettings.key.label }

    var isReady: Bool { isListening && permissions.microphone == .authorized }

    var lastText: String? { DictationHistory.lastText(in: store.history) }

    var statusLine: String {
        switch phase {
        case .recording: return "録音中(\(keyLabel)で止める・Return で貼って送信・Esc で取り消す)"
        case .finishing: return "文字にしています"
        case .idle:
            if !isListening { return "アクセシビリティの権限が要ります" }
            if permissions.microphone != .authorized { return "マイクの権限が要ります" }
            if dictionary.loadError != nil { return "辞書のファイルを読めません(設定を見てください)" }
            return "待機中(\(keyLabel)で録音)"
        }
    }

    func start() {
        store.purgeOldAudio()
        // 最初の録音を待たせないよう、Mac 内の認識を裏で読み込んでおく
        local.prewarm()
        startListening()
        if !permissions.allGranted {
            showSettings()
        }
        reportSetupStatus()
    }

    /// セットアップの doctor が読めるよう、権限と状態を3秒ごとに見直し、変わったら `setup-status.json` に書く
    private func reportSetupStatus() {
        let url = store.directory.appending(path: "setup-status.json")
        Task { [weak self] in
            var last: SetupStatus?
            while let self {
                let status = SetupStatus.current(listening: self.isListening)
                if status != last {
                    do {
                        try status.write(to: url)
                        last = status
                    } catch {
                        NSLog("Tsuzuri: セットアップの状態を書けません: \(error)")
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // MARK: キーの検知

    /// アクセシビリティの権限が付くまで、1秒ごとにキーの検知を始め直す
    private func startListening() {
        let monitor = KeyMonitor(key: store.hotkeySettings.key) { [weak self] event in
            self?.handle(event) ?? false
        }
        if monitor.start() {
            keyMonitor = monitor
            isListening = true
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.permissions.refresh()
            self?.startListening()
        }
    }

    /// キーの出来事を処理する。戻り値は、そのキーを相手のアプリに届けないか
    func handle(_ event: HotkeyStateMachine.Event) -> Bool {
        let output = machine.handle(event)
        for action in output.actions {
            perform(action)
        }
        return output.consume
    }

    private func perform(_ action: HotkeyStateMachine.Action) {
        switch action {
        case .startCapture: startCapture()
        case .discard, .cancel: cancel()
        case .stop: stop()
        case .submitAfterPaste:
            submitAfterPaste = true
            hud.willSubmit = true
        }
    }

    // MARK: 1回の音声入力

    private func startCapture() {
        guard phase == .idle else {
            // 直前の録音を認識し直している間は、新しく録らない
            machine.reset()
            return
        }
        if IsSecureEventInputEnabled() {
            return abort("パスワードなどの安全な入力の間は録音しません")
        }
        guard permissions.microphone == .authorized else {
            showSettings()
            return abort("マイクの権限がありません。設定から許可してください")
        }
        dictionary.reloadIfChanged()
        let run = DictationRun(hud: hud)
        do {
            try run.startCapture()
        } catch {
            return abort("録音を始められません(\(error))")
        }
        // 表示は押した瞬間に出し、同時押し(⌘C など)と分かったら消す(設計書「録音中の表示は段階4で直す」)
        self.run = run
        submitAfterPaste = false
        phase = .recording
        hud.theme = store.hudTheme
        hud.showRecording()
        if store.localLivePreview { startLivePreview(for: run) }
        let window = machine.settings.chordWindowSeconds
        chordTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(window))
            guard !Task.isCancelled else { return }
            _ = self?.handle(.chordWindowElapsed)
        }
    }

    private func abort(_ message: String) {
        machine.reset()
        phase = .idle
        hud.notice(message)
    }

    /// Apple の認識で、話している途中の文字を出す。準備ができるまでの音はためておいて渡す。
    /// 使えなければ(日本語のモデルが無いなど)何も出さず、録音と貼る文字には響かない
    private func startLivePreview(for run: DictationRun) {
        let hud = hud
        let shaper = dictionary.shaper(waObunSpacing: store.waObunSpacing)
        let terms = Array(dictionary.hintTerms().prefix(WhisperKitEngine.hintLimit))
        livePreview = Task {
            do {
                let live = try await AppleSpeechLive.start(terms: terms)
                live.onUpdate = { final, volatile in
                    Task { @MainActor in Self.showShaped(on: hud, shaper: shaper, final: final, tentative: volatile) }
                }
                run.tap.attach { samples in live.feed(samples) }
                return live
            } catch {
                // 理由を後から読めるよう、伏せずに残す(録音の中身は入らない)
                Self.liveLogger.error("話している途中の文字を出せません: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    /// 話している途中の文字を、貼る文字と同じ規則(つなぎ言葉・辞書の置き換え・和欧間スペース)で整えて表示に出す
    private static func showShaped(on hud: RecordingHUD, shaper: TextShaper, final: String, tentative: String) {
        let shaped = shaper.shapePartial(final: final, tentative: tentative)
        hud.showPartial(final: String(shaped.text.prefix(shaped.finalLength)), tentative: String(shaped.text.dropFirst(shaped.finalLength)))
    }

    /// 途中の文字の認識を捨てる(止めた・取り消した)。表示した文字は確定待ちの間そのまま残る
    private func stopLivePreview(_ run: DictationRun?) {
        run?.tap.close()
        guard let livePreview else { return }
        self.livePreview = nil
        Task { await livePreview.value?.cancel() }
    }

    private func cancel() {
        stopLivePreview(run)
        chordTimer?.cancel()
        run?.cancel()
        run = nil
        submitAfterPaste = false
        phase = .idle
        hud.hide()
    }

    private func stop() {
        chordTimer?.cancel()
        guard let run else { return }
        phase = .finishing
        pasteTarget = NSWorkspace.shared.frontmostApplication?.processIdentifier
        hud.showFinishing("Mac 内で認識しています")
        Task {
            await recognize(run.stopRecording(), run: run)
            if self.run === run {
                self.run = nil
                phase = .idle
                _ = handle(.finished)
            }
        }
    }

    /// 手元の録音を Mac 内で認識する
    private func recognize(_ samples: [Float], run: DictationRun) async {
        stopLivePreview(run)
        let audio = store.saveAudio(samples, startedAt: run.startedAt)
        // 無音に近い録音を渡すと、Whisper は文を作ってしまう
        guard SpeechPresence.hasSpeech(samples) else {
            hud.notice("聞き取れる言葉がありませんでした")
            return
        }
        hud.showFinishing("Mac 内で認識しています")
        do {
            let hints = dictionary.hintEntries()
            let text = try await local.transcribe(samples, hints: hints)
            guard !run.isCancelled else { return }
            await deliver(text, engine: local.choice.rawValue, audio: audio, startedAt: run.startedAt, samples: samples, hints: hints)
        } catch {
            guard !run.isCancelled else { return }
            let message = "\(error)"
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            store.record(HistoryEntry(date: run.startedAt, app: app, engine: local.choice.rawValue, raw: "", text: "", audio: audio, error: message))
            hud.notice(audio == nil ? message : "\(message)。録音は履歴に残しました")
        }
    }

    /// 整えて貼り、履歴と使われた回数を残す。貼ったあとに裏で辞書の候補を洗い出し、Haas-ja ならヒントの誤爆を調べる
    private func deliver(_ text: String, engine: String, audio: String?, startedAt: Date, samples: [Float], hints: [DictionaryEntry]) async {
        guard !text.isEmpty else {
            hud.notice("聞き取れる言葉がありませんでした")
            return
        }
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let shapedResult = dictionary.shaper(waObunSpacing: store.waObunSpacing).shapeReporting(text)
        let shaped = shapedResult.text
        store.record(HistoryEntry(date: startedAt, app: app, engine: engine, raw: text, text: shaped, audio: audio))
        lastDelivered = shaped
        let submit = submitAfterPaste
        submitAfterPaste = false
        let target = pasteTarget
        pasteTarget = nil
        switch await Paster.paste(shaped, target: target) {
        case .pasted:
            // 録音中に Return が押されていたら、貼り終えてから送る
            if submit { Paster.sendReturn() }
            // 貼り終えたら、停止ボタンの場所にチェックを描き、誤りの直し方を案内してから消す(毎回出す。2026-12-10 本人)
            hud.complete(hint: fixHint)
        case .clipboardOnly:
            hud.notice(submit ? "入力欄が無いので、送らずにクリップボードに残しました" : "入力欄が無いので、クリップボードに残しました")
        case .appChanged:
            hud.notice(submit ? "貼る前にアプリが替わったので、送らずにクリップボードに残しました" : "貼る前にアプリが替わったので、クリップボードに残しました")
        case .secureInput:
            // refuseSecureInput を付けていないので、ここへは来ない
            break
        }
        candidates.scan(shaped, app: app)
        checkMisfires(raw: text, shaped: shapedResult, samples: samples, hints: hints, app: app)
    }

    /// 貼ったあとの直し方の案内
    var fixHint: String? {
        guard let shortcut = KeyboardShortcuts.getShortcut(for: .fixSelection) else { return nil }
        return "違っていたら、その所を選んで \(shortcut.description) で直せます"
    }

    /// Haas-ja のとき、ヒントとして渡した辞書の語が出た文は、ヒントなしでも認識して比べる(設計書「ヒントの誤爆を見つける」)。
    /// 比べたあとに使われた回数を数える。WhisperKit は1回に数秒かかるので比べない。ヒントなしの認識に失敗したら、比べずに数える
    private func checkMisfires(raw: String, shaped: (text: String, replacements: [TermReplacer.Replacement]), samples: [Float], hints: [DictionaryEntry], app: String?) {
        let surfaces = hints.map(\.surface)
        guard local.choice == .haas, !samples.isEmpty, HintMisfire.appears(surfaces, in: raw) else {
            dictionary.recordDelivery(shaped.text, replacements: shaped.replacements)
            return
        }
        let entries = dictionary.dictionary.entries
        Task {
            var findings: [HintMisfire.Finding] = []
            do {
                let plain = try await local.transcribe(samples, hints: [])
                findings = HintMisfire.compare(hinted: raw, plain: plain, hintedSurfaces: surfaces, entries: entries)
            } catch {
                NSLog("Tsuzuri: ヒントなしの認識に失敗したので、誤爆を調べません: \(error)")
            }
            dictionary.recordDelivery(shaped.text, replacements: shaped.replacements, findings: findings)
            candidates.addMisfires(findings, app: app)
        }
    }

    // MARK: メニューと設定

    /// ⌃⌥⌘V とメニューから。直前の文字をもう一度貼る
    func pasteLast() {
        guard phase == .idle, let text = lastText else { return }
        Task {
            // メニューから選んだときは、メニューが閉じて元のアプリに戻るのを待つ
            try? await Task.sleep(for: .milliseconds(150))
            if await Paster.paste(text) != .pasted {
                hud.notice("入力欄が無いので、クリップボードに残しました")
            }
        }
    }

    /// 音声を残した最新の履歴(認識し直しの対象)
    var lastRecording: HistoryEntry? {
        store.history.last { $0.audio != nil }
    }

    /// 直前の録音を、Mac 内でもう一度文字にして貼る。誤った文字を選んでから使うと、選んだ部分が置き換わる
    func reRecognizeLast() {
        guard phase == .idle, let entry = lastRecording, let name = entry.audio else { return }
        phase = .finishing
        hud.showFinishing("Mac 内で認識し直しています")
        Task {
            defer { phase = .idle }
            // メニューが閉じて元のアプリに戻るのを待ち、そのアプリを貼る先として覚える
            try? await Task.sleep(for: .milliseconds(150))
            pasteTarget = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let samples: [Float]
            do {
                samples = try AudioFile.readSamples(from: store.audioURL(name))
            } catch {
                return hud.notice("録音を読めません(\(error))")
            }
            do {
                let hints = dictionary.hintEntries()
                let text = try await local.transcribe(samples, hints: hints)
                await deliver(text, engine: local.choice.rawValue, audio: name, startedAt: Date(), samples: samples, hints: hints)
            } catch {
                hud.notice("認識し直せませんでした(\(error))")
            }
        }
    }

    func copy(_ entry: HistoryEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
    }

    func showDictionary() {
        dictionaryWindow.show(section: .words)
    }

    /// 辞書の候補は、辞書の窓の「候補」に出す(段階5)
    func showCandidates() {
        dictionaryWindow.show(section: .candidates)
    }

    // MARK: 誤りを選んで直す(段階5)

    /// 直すキー(⌃⌥⌘D)とメニューから。使うアプリで選んだ字をアクセシビリティで読み、直す窓を出す。
    /// 読めないとき(選んでいない・読めないアプリ)は、クリップボードは読まず、窓で出た字を打ってもらう(直前の文があれば、そこから選べる)
    func fixSelection(fromMenu: Bool = false) {
        guard phase == .idle else { return }
        if IsSecureEventInputEnabled() {
            return hud.notice("パスワードなどの安全な入力の間は、選んだ字を読みません")
        }
        Task {
            // メニューから選んだときは、メニューが閉じて元のアプリに戻るのを待つ
            if fromMenu { try? await Task.sleep(for: .milliseconds(150)) }
            let target = NSWorkspace.shared.frontmostApplication
            let ours = target?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            // 待つ間に安全な入力へ替わっていることがあるので、読む直前にもう一度確かめる
            let secure = IsSecureEventInputEnabled()
            var selection: SelectionReader.Selection?
            if !secure, !ours, let pid = target?.processIdentifier {
                selection = SelectionReader.read(pid: pid)
            }
            let start = FixStart.decide(secureInput: secure, accessibilityText: selection?.text)
            let selected: String?
            switch start {
            case .secureInput:
                return hud.notice("パスワードなどの安全な入力の間は、選んだ字を読みません")
            case .selection(let text):
                selected = text
            case .manualEntry:
                selected = nil
                selection = nil
            }
            dictionary.reloadIfChanged()
            let context = lastDelivered ?? lastText
            let note: String? = selected == nil && !ours ? "選んだ字を読めませんでした。出た字を打つか、直前の文から選んでください(選んだ所は直さず、辞書に入れるだけです)" : nil
            let model = FixModel(heard: selected ?? "", context: context, fromSelection: selected != nil, note: note, dictionary: dictionary)
            model.onFinish = { [weak self] result in
                guard let self else { return }
                self.fixPanel.close()
                guard let result else {
                    target?.activate()
                    return
                }
                Task { await self.finishFix(result, model: model, target: target, selection: selection) }
            }
            fixPanel.show(model)
        }
    }

    /// 入れたあと、元のアプリに戻し、選んだままの所に正しい表記を貼る。戻れなければ貼らずにクリップボードに残す。
    /// 貼る直前に選んだ所を読み直し、同じ欄の同じ所がまだ選ばれていなければ貼らない(別の欄や別の選択を上書きしないため)
    private func finishFix(_ result: DictionaryFix.Result, model: FixModel, target: NSRunningApplication?, selection: SelectionReader.Selection?) async {
        let added = switch result.outcome {
        case .added: "「\(result.surface)」を辞書に足しました"
        case .extended: "「\(model.heard)」を「\(result.surface)」に足しました"
        case .unchanged: "「\(result.surface)」はもう辞書にあります"
        }
        guard model.fromSelection, let selection, let target, target.activate() else {
            return hud.notice(added + "。次の音声入力から効きます")
        }
        try? await Task.sleep(for: .milliseconds(250))
        // 読み直す直前に、安全な入力(パスワード欄など)に替わっていないかを確かめる。替わっていれば読まず、貼らない
        guard FixStart.mayReadAgain(secureInput: IsSecureEventInputEnabled()) else {
            return hud.notice(added + "。安全な入力の間なので、貼り直していません")
        }
        let current = SelectionReader.read(pid: target.processIdentifier)
        guard selection.stillSelected(current) else {
            return hud.notice(added + "。選んだ所が変わっていたので、貼り直していません")
        }
        switch await Paster.paste(result.surface, target: target.processIdentifier, refuseSecureInput: true) {
        case .pasted: hud.notice(added + "。選んだ所も直しました")
        case .clipboardOnly, .appChanged: hud.notice(added + "。直した表記はクリップボードに残しました")
        case .secureInput: hud.notice(added + "。安全な入力の間なので、貼り直していません")
        }
    }

    /// 動作の確かめ用。録音中の表示を見本の文字で出し、少したったら確定待ちに変えて消す
    func previewHUD(theme: HUDTheme) {
        hud.theme = theme
        hud.showRecording()
        hud.showPartial(final: "テストの件、午後に", tentative: "確認します")
        hud.level = 0.6
        Task {
            try? await Task.sleep(for: .seconds(4))
            hud.willSubmit = true
            hud.showFinishing("Mac 内で認識しています")
            try? await Task.sleep(for: .seconds(4))
            hud.complete()
        }
    }

    func showSettings() {
        permissions.refresh()
        settingsWindow.show()
    }
}
