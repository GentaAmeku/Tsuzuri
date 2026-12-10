import AppKit
import Observation
import SwiftUI
import TsuzuriCore
import TsuzuriEngines

/// 辞書の窓の中身(設計書「辞書の窓を作り直す」)。左に区分、真ん中に語の一覧、右に選んだ語の中身。
/// 直しはその場で保存する。保存の直前にファイルを読み直し、手で直した中身の上に当てる
@Observable
final class DictionaryModel {
    enum Section: Hashable {
        case words
        case candidates
        case fillers
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "すべて"
        case hinted = "ヒントに渡す"
        case resting = "休み中"
        case misfire = "誤爆の疑い"
        case overlap = "重なり"
        case fixed = "直した語"

        var id: String { rawValue }
    }

    /// ヒントに渡すかの3択(ファイルの形は今の `hint` と `pinned` のまま)
    enum HintMode: String, CaseIterable, Identifiable {
        case auto = "使っていれば(自動)"
        case always = "いつも"
        case never = "渡さない"

        var id: String { rawValue }
    }

    /// 一覧の1行
    struct Row: Identifiable, Equatable {
        let entry: DictionaryEntry
        let stats: TermStats
        let state: State
        let overlaps: Bool

        var id: String { entry.surface }
    }

    enum State: Equatable {
        case always, never, misfire(Int), resting, new, hinted

        var label: String {
            switch self {
            case .always: "いつも"
            case .never: "渡さない"
            case let .misfire(count): "誤爆 \(count)"
            case .resting: "休み中"
            case .new: "新しい"
            case .hinted: "渡す"
            }
        }
    }

    var section: Section = .words
    var filter: Filter = .all
    var search = ""
    var addText = ""
    var selection: String?
    var readingDraft = ""
    var variantDraft = ""
    var surfaceDraft = ""
    private(set) var message: String?
    private(set) var readingSuggestions: [String] = []
    private(set) var suggestingReadings = false

    @ObservationIgnored let store: DictionaryStore
    @ObservationIgnored let candidates: CandidateWindowModel
    /// 今日の日時(写し取るときに固定する)
    @ObservationIgnored var now: () -> Date = Date.init

    init(store: DictionaryStore, candidates: CandidateStore) {
        self.store = store
        self.candidates = CandidateWindowModel(store: candidates)
    }

    var entries: [DictionaryEntry] { store.dictionary.entries }
    var issues: [DictionaryEditing.Issue] { DictionaryEditing.issues(entries) }

    /// 重なり(同じ語・同じ置き換え元)にかかわる語
    var overlapping: Set<String> {
        var result: Set<String> = []
        for issue in issues {
            switch issue {
            case let .sameTerm(surfaces): result.formUnion(surfaces)
            case let .sharedFrom(_, surfaces): result.formUnion(surfaces)
            case let .fromIsAnotherSurface(surface, _): result.insert(surface)
            default: break
            }
        }
        return result
    }

    var rows: [Row] {
        let date = now()
        let overlapping = overlapping
        return entries.map { entry in
            let stats = store.stats(for: entry.surface, now: date)
            return Row(entry: entry, stats: stats, state: state(of: entry, stats: stats, now: date), overlaps: overlapping.contains(entry.surface))
        }
    }

    func state(of entry: DictionaryEntry, stats: TermStats, now: Date) -> State {
        if !entry.hint { return .never }
        if stats.isMisfireSuspect { return .misfire(stats.effects.misfire) }
        if entry.pinned { return .always }
        if store.isResting(entry, now: now) { return .resting }
        if let added = store.addedAt(entry.surface), added >= now.addingTimeInterval(-Double(HintSelector.recentDays) * 86_400) { return .new }
        return .hinted
    }

    func count(_ filter: Filter, in rows: [Row]) -> Int {
        rows.filter { matches($0, filter) }.count
    }

    func matches(_ row: Row, _ filter: Filter) -> Bool {
        switch filter {
        case .all: true
        case .hinted: [.always, .new, .hinted].contains(row.state)
        case .resting: row.state == .resting
        case .misfire: row.stats.isMisfireSuspect
        case .overlap: row.overlaps
        case .fixed: row.stats.effects.userFixed > 0
        }
    }

    /// 絞り込みと探す欄を当てた一覧。足した日時の新しい順、日時の無い語はファイルの順で後ろ
    var visibleRows: [Row] {
        let keyword = DictionaryTerms.key(search)
        let all = rows
        let filtered = all.filter { row in
            matches(row, filter) && (keyword.isEmpty || ([row.entry.surface] + row.entry.from + row.entry.readings).contains { DictionaryTerms.key($0).contains(keyword) })
        }
        let dated = filtered.enumerated().map { (offset: $0.offset, row: $0.element, date: store.addedAt($0.element.entry.surface)) }
        return dated.sorted { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case let (l?, r?): l > r
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): lhs.offset < rhs.offset
            }
        }.map(\.row)
    }

    var selected: Row? {
        guard let selection else { return nil }
        return rows.first { $0.id == selection }
    }

    func select(_ surface: String?) {
        selection = surface
        surfaceDraft = surface ?? ""
        readingDraft = ""
        variantDraft = ""
        readingSuggestions = []
    }

    // MARK: 直す(どれもその場で保存する)

    private func perform(_ done: String, _ action: () throws -> Void) {
        do {
            try action()
            message = done
        } catch {
            message = "\(error)"
        }
    }

    /// 上の欄から語を足す。同じ語とみなせる語がもうあれば、新しい語を作らずにその語を選ぶ
    func add() {
        let surface = addText.trimmingCharacters(in: .whitespaces)
        guard !surface.isEmpty else { return }
        if let index = DictionaryTerms.index(of: surface, in: entries) {
            select(entries[index].surface)
            message = "「\(entries[index].surface)」はもう辞書にあります。化けた表記は右の置き換え元に足してください"
            addText = ""
            return
        }
        perform("「\(surface)」を足しました。その語を含む文を話して、正しく出るか確かめてください") {
            try store.edit { $0 + [DictionaryEntry(surface: surface, from: [], hint: true, pinned: false, source: .manual)] }
        }
        addText = ""
        filter = .all
        select(surface)
    }

    func renameSelected() {
        guard let row = selected else { return }
        let draft = surfaceDraft.trimmingCharacters(in: .whitespaces)
        guard !draft.isEmpty, draft != row.entry.surface else { return }
        if entries.contains(where: { $0.surface == draft }) {
            message = "「\(draft)」はもう辞書にあります。まとめるなら「この語にまとめる」を使ってください"
            return
        }
        perform("表記を「\(draft)」に直しました") { try store.rename(row.entry.surface, to: draft) }
        select(draft)
    }

    func update(_ surface: String, _ change: @escaping (DictionaryEntry) -> DictionaryEntry, done: String) {
        perform(done) {
            try store.edit { entries in entries.map { $0.surface == surface ? change($0) : $0 } }
        }
    }

    func hintMode(of entry: DictionaryEntry) -> HintMode {
        if !entry.hint { return .never }
        return entry.pinned ? .always : .auto
    }

    func setHintMode(_ mode: HintMode, for entry: DictionaryEntry) {
        update(entry.surface, { $0.with(hint: mode != .never, pinned: mode == .always) }, done: "「\(entry.surface)」をヒントに\(mode == .never ? "渡さないようにしました" : mode == .always ? "いつも渡すようにしました" : "使っていれば渡すようにしました")")
    }

    func addReading(to entry: DictionaryEntry, _ text: String) {
        guard let reading = DictionaryTerms.reading(text) else {
            message = "読みはカタカナかひらがなで書いてください"
            return
        }
        guard !entry.readings.contains(reading) else { return }
        update(entry.surface, { $0.with(readings: $0.readings + [reading]) }, done: "読み「\(reading)」を足しました。Haas-ja へのヒントにだけ使い、置き換えには使いません")
        readingDraft = ""
        readingSuggestions.removeAll { $0 == reading }
    }

    func removeReading(_ reading: String, from entry: DictionaryEntry) {
        update(entry.surface, { $0.with(readings: $0.readings.filter { $0 != reading }) }, done: "読み「\(reading)」を消しました")
    }

    func addVariant(to entry: DictionaryEntry, _ text: String) {
        let variant = text.trimmingCharacters(in: .whitespaces)
        guard !variant.isEmpty else { return }
        guard !entry.from.map(DictionaryTerms.key).contains(DictionaryTerms.key(variant)) else {
            message = "「\(variant)」はもうあります"
            return
        }
        update(entry.surface, { $0.with(from: $0.from + [variant]) }, done: TermReplacer.kind(of: variant) == .unsupported
            ? "「\(variant)」は漢字・ひらがなを含むので、置き換えには使いません"
            : "「\(variant)」で出たら「\(entry.surface)」に直します")
        variantDraft = ""
    }

    func removeVariant(_ variant: String, from entry: DictionaryEntry) {
        update(entry.surface, { $0.with(from: $0.from.filter { $0 != variant }) }, done: "置き換え元「\(variant)」を消しました")
    }

    /// 置き換え元を読みへ移す(一般の語と重なり、置き換えを効かせたくないとき)
    func moveVariantToReading(_ variant: String, of entry: DictionaryEntry) {
        guard let reading = DictionaryTerms.reading(variant) else { return }
        update(entry.surface, { current in
            current.with(from: current.from.filter { $0 != variant }, readings: current.readings.contains(reading) ? current.readings : current.readings + [reading])
        }, done: "「\(variant)」を読みに移しました。置き換えには使わず、ヒントにだけ渡します")
    }

    func merge(_ source: String, into target: String) {
        perform("「\(source)」を「\(target)」にまとめました") { try store.merge(source, into: target) }
        select(target)
    }

    /// まとめる先の候補(同じ語とみなせる語・同じ置き換え元を持つ語)
    func mergeTargets(for entry: DictionaryEntry) -> [String] {
        var result: [String] = []
        for issue in issues {
            switch issue {
            case let .sameTerm(surfaces) where surfaces.contains(entry.surface):
                result += surfaces.filter { $0 != entry.surface }
            case let .sharedFrom(_, surfaces) where surfaces.contains(entry.surface):
                result += surfaces.filter { $0 != entry.surface }
            case let .fromIsAnotherSurface(surface, from) where surface == entry.surface:
                result.append(from)
            default:
                break
            }
        }
        var seen: Set<String> = []
        return result.filter { seen.insert($0).inserted }
    }

    func delete(_ entry: DictionaryEntry) {
        perform("「\(entry.surface)」を消しました") { try store.edit { $0.filter { $0.surface != entry.surface } } }
        select(nil)
    }

    func suggestReadings(for entry: DictionaryEntry) {
        guard !suggestingReadings else { return }
        suggestingReadings = true
        Task {
            defer { suggestingReadings = false }
            do {
                readingSuggestions = try await ReadingSuggester.suggest(for: entry.surface, excluding: entry.hintReadings)
                if readingSuggestions.isEmpty { message = "「\(entry.surface)」の読みの候補は出ませんでした" }
            } catch {
                message = "読みを提案できませんでした(\(error.localizedDescription))"
            }
        }
    }

    // MARK: つなぎ言葉

    var fillersText: String {
        get { DictionaryEditing.joinList(store.dictionary.fillers) }
        set { perform("つなぎ言葉を保存しました") { try store.edit({ _ in nil }, fillers: DictionaryEditing.parseList(newValue)) } }
    }
}

/// 辞書の窓
final class DictionaryWindow {
    private let model: DictionaryModel
    private var window: NSWindow?

    init(store: DictionaryStore, candidates: CandidateStore) {
        model = DictionaryModel(store: store, candidates: candidates)
    }

    func show(section: DictionaryModel.Section) {
        model.store.reloadIfChanged()
        model.section = section
        let window = window ?? makeWindow()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: DictionaryView(model: model)))
        window.title = "Tsuzuri の辞書"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 1080, height: 680))
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}

struct DictionaryView: View {
    @Bindable var model: DictionaryModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                switch model.section {
                case .words: words
                case .candidates: CandidateListView(model: model.candidates, dictionary: model.store)
                case .fillers: fillers
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 960, minHeight: 560)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            sidebarItem("語", count: model.entries.count, section: .words)
            sidebarItem("候補", count: model.candidates.store.file.items.count, section: .candidates, highlight: true)
            sidebarItem("つなぎ言葉", count: nil, section: .fillers)
            Spacer()
        }
        .padding(8)
        .frame(width: 150)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
    }

    private func sidebarItem(_ title: String, count: Int?, section: DictionaryModel.Section, highlight: Bool = false) -> some View {
        Button {
            model.section = section
        } label: {
            HStack {
                Text(title)
                Spacer()
                if let count {
                    Text("\(count)")
                        .monospacedDigit()
                        .foregroundStyle(highlight && count > 0 ? Color.white : Color.secondary)
                        .padding(.horizontal, highlight && count > 0 ? 6 : 0)
                        .background(Capsule().fill(highlight && count > 0 ? Color.red.opacity(0.8) : Color.clear))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(model.section == section ? Color.accentColor.opacity(0.18) : Color.clear))
        }
        .buttonStyle(.plain)
    }

    // MARK: 語

    private var words: some View {
        let rows = model.rows
        let visible = model.visibleRows
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("語を足す(正しい表記を打って Return)", text: $model.addText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.add() }
                TextField("探す", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            .padding(10)
            HStack(spacing: 6) {
                ForEach(DictionaryModel.Filter.allCases) { filter in
                    Button("\(filter.rawValue) \(model.count(filter, in: rows))") { model.filter = filter }
                        .buttonStyle(.bordered)
                        .tint(model.filter == filter ? .accentColor : nil)
                        .controlSize(.small)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            Divider()
            HStack(spacing: 0) {
                Table(visible, selection: Binding(get: { model.selection }, set: { model.select($0) })) {
                    TableColumn("語") { row in Text(row.entry.surface).fontWeight(.medium) }
                        .width(min: 90, ideal: 120)
                    TableColumn("読み") { row in Text(row.entry.hintReadings.first ?? "—").foregroundStyle(.secondary) }
                        .width(min: 70, ideal: 90)
                    TableColumn("置き換え元") { row in
                        Text(Self.variantSummary(row.entry.from)).foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 110)
                    TableColumn("出た/直した") { row in
                        Text("\(row.stats.used) / \(row.stats.fixed)").monospacedDigit()
                    }
                    .width(min: 64, ideal: 72)
                    TableColumn("状態") { row in
                        HStack(spacing: 4) {
                            StateBadge(state: row.state)
                            if row.overlaps { Badge(text: "重なり", color: .orange) }
                        }
                    }
                    .width(min: 90, ideal: 120)
                }
                .frame(minWidth: 500)
                Divider()
                detail
                    .frame(width: 370)
            }
            if let message = model.message {
                Divider()
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
        }
    }

    static func variantSummary(_ from: [String]) -> String {
        guard let first = from.first else { return "—" }
        return from.count > 1 ? "\(first) 他\(from.count - 1)" : first
    }

    @ViewBuilder private var detail: some View {
        if let row = model.selected {
            WordDetail(model: model, row: row)
        } else {
            VStack(spacing: 8) {
                Text("語を選ぶと、読み・化けた表記・効き目が出ます").foregroundStyle(.secondary)
                Text("同じ語の化けた表記(jemini・ジェミニなど)は、1つの語の置き換え元にまとめます。効き目も語の単位で数えます。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: つなぎ言葉

    private var fillers: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("つなぎ言葉").font(.headline)
            Text("文頭か読点の前にあって、1語に分かれたものだけ消します(「あのー、」は消し、「あの件」は消しません)。「、」で区切ります。")
                .font(.callout).foregroundStyle(.secondary)
            FillersEditor(model: model)
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }
}

/// つなぎ言葉の欄。打ち終えて Return で保存する
struct FillersEditor: View {
    let model: DictionaryModel
    @State private var text = ""

    var body: some View {
        TextField("えー、えーと、あのー", text: $text)
            .textFieldStyle(.roundedBorder)
            .onSubmit { model.fillersText = text }
            .onAppear { text = model.fillersText }
    }
}

/// 右の詳しい中身
struct WordDetail: View {
    @Bindable var model: DictionaryModel
    let row: DictionaryModel.Row

    private var entry: DictionaryEntry { row.entry }
    private var usage: TermUsage { model.store.usage[entry.surface] ?? TermUsage() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                TextField("表記", text: $model.surfaceDraft)
                    .font(.title2.weight(.semibold))
                    .textFieldStyle(.plain)
                    .onSubmit { model.renameSelected() }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                warnings
                section("読み(認識へのヒントにだけ使う。置き換えない)") {
                    FlowChips(items: entry.readings, tint: .blue) { model.removeReading($0, from: entry) }
                    if entry.readings.isEmpty, !entry.hintReadings.isEmpty {
                        Text("置き換え元のカタカナ(\(entry.hintReadings.joined(separator: "・")))を読みとしても渡しています")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        TextField("読みを足す(カタカナ)", text: $model.readingDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { model.addReading(to: entry, model.readingDraft) }
                        Button(model.suggestingReadings ? "待っています…" : "読みを提案") { model.suggestReadings(for: entry) }
                            .disabled(!ReadingSuggester.isAvailable || model.suggestingReadings)
                            .help("Apple Intelligence にカタカナの読みの候補を出させます。誤った読みも出るので、合うものだけ押してください")
                    }
                    if !model.readingSuggestions.isEmpty {
                        HStack {
                            ForEach(model.readingSuggestions, id: \.self) { reading in
                                Button("+ \(reading)") { model.addReading(to: entry, reading) }.buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                }
                section("置き換え元(この字で出たら \(entry.surface) に直す。化けた表記をここにまとめる)") {
                    if entry.from.isEmpty {
                        Text("まだありません").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(entry.from, id: \.self) { variant in
                        HStack(spacing: 6) {
                            Text(variant)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange.opacity(0.15)))
                            Text(variantLine(variant)).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if TermReplacer.kind(of: variant) == .katakana {
                                Button("読みへ移す") { model.moveVariantToReading(variant, of: entry) }
                                    .controlSize(.small)
                                    .help("一般の語と重なるとき(メイン → main など)、置き換えをやめてヒントにだけ渡します")
                            }
                            Button { model.removeVariant(variant, from: entry) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                        }
                    }
                    TextField("化けた表記を足す", text: $model.variantDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.addVariant(to: entry, model.variantDraft) }
                }
                section("ヒントに渡す") {
                    Picker("", selection: Binding(get: { model.hintMode(of: entry) }, set: { model.setHintMode($0, for: entry) })) {
                        ForEach(DictionaryModel.HintMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if row.state == .resting {
                        Text("30日使われていないので、ヒントに渡していません。置き換えは効き、置き換わればヒントに戻ります")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                section("この30日" + (model.store.usage.isEmpty ? "" : "(ヒントで直した・誤爆は Haas-ja のときだけ)")) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                        stat("\(row.stats.used)", "出た")
                        stat("\(row.stats.effects.replaced)", "置き換えで直した")
                        stat("\(row.stats.effects.hintFixed)", "ヒントで直した")
                        stat("\(row.stats.effects.misfire)", "誤爆の疑い")
                        stat("\(row.stats.effects.userFixed)", "本人が直した")
                        stat(row.stats.lastUsedAt.map(Self.dayFormatter.string(from:)) ?? "—", "最後に出た日")
                    }
                }
                if !usage.examples.isEmpty {
                    section("最近の例(前後20字)") {
                        ForEach(usage.examples, id: \.self) { example in
                            Text(example).font(.caption).lineLimit(2)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("この語を消す", role: .destructive) { model.delete(entry) }
                }
            }
            .padding(14)
        }
    }

    private var subtitle: String {
        var parts: [String] = [entry.source == .auto ? "候補から入れた語" : "手で足した語"]
        if let added = model.store.addedAt(entry.surface) { parts.append("\(Self.dayFormatter.string(from: added)) に追加") }
        return parts.joined(separator: "・")
    }

    @ViewBuilder private var warnings: some View {
        if row.stats.isMisfireSuspect, entry.hint {
            VStack(alignment: .leading, spacing: 6) {
                Text("誤爆の疑い \(row.stats.effects.misfire)回・ヒントで直した \(row.stats.effects.hintFixed)回(30日)").fontWeight(.semibold)
                Text("辞書に無い語が「\(entry.surface)」に寄せられたらしい所があります。ヒントに渡さないと、置き換えだけが効きます。")
                    .font(.callout)
                Button("渡さないにする") { model.setHintMode(.never, for: entry) }.buttonStyle(.borderedProminent)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        }
        let targets = model.mergeTargets(for: entry)
        if !targets.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("同じ語か、同じ置き換え元を持つ語があります").fontWeight(.semibold)
                ForEach(targets, id: \.self) { target in
                    HStack {
                        Text("「\(target)」")
                        Spacer()
                        Button("「\(target)」にまとめる") { model.merge(entry.surface, into: target) }.controlSize(.small)
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.12)))
        }
    }

    private func variantLine(_ variant: String) -> String {
        guard let use = usage.variants[variant], use.count > 0 else { return "まだ直していない" }
        let last = use.lastSeenAt.map { "・最後 \(Self.dayFormatter.string(from: $0))" } ?? ""
        return "\(use.count)回直した\(last)"
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.25)))
    }

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter
    }()
}

/// 消せる札を並べる
struct FlowChips: View {
    let items: [String]
    let tint: Color
    let onRemove: (String) -> Void

    var body: some View {
        if !items.isEmpty {
            HStack(spacing: 6) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 4) {
                        Text(item)
                        Button { onRemove(item) } label: { Image(systemName: "xmark") }.buttonStyle(.plain).font(.caption2)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(tint.opacity(0.15)))
                }
            }
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
    }
}

struct StateBadge: View {
    let state: DictionaryModel.State

    var body: some View {
        switch state {
        case .always: Badge(text: state.label, color: .indigo)
        case .never, .resting: Badge(text: state.label, color: .gray)
        case .misfire: Badge(text: state.label, color: .red)
        case .new, .hinted: Badge(text: state.label, color: .green)
        }
    }
}

extension DictionaryWindow {
    /// 動作の確かめ用。辞書の窓を本物の窓に出し、語(選んだ語あり)・候補・つなぎ言葉を PNG に写し取る
    static func render(store: DictionaryStore, candidates: CandidateStore, to directory: URL, select: String?) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = DictionaryModel(store: store, candidates: candidates)
        let window = NSWindow(contentViewController: NSHostingController(rootView: DictionaryView(model: model)))
        window.styleMask = [.titled, .closable, .resizable]
        window.title = "Tsuzuri の辞書"
        window.setContentSize(NSSize(width: 1080, height: 680))
        window.center()
        window.orderFront(nil)
        model.select(select ?? store.dictionary.entries.first?.surface)
        for (name, section) in [("dictionary-words", DictionaryModel.Section.words), ("dictionary-candidates", .candidates)] {
            model.section = section
            try? await Task.sleep(for: .milliseconds(900))
            try? window.contentView?.pngSnapshot()?.write(to: directory.appending(path: "\(name).png"))
        }
        window.close()
    }
}
