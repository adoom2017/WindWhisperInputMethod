import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum FengYuPreferencesTab: String, CaseIterable, Identifiable {
    case input
    case translation
    case appearance
    case appRules
    case sync

    var id: String { rawValue }

    var title: String {
        switch self {
        case .input: "输入与标点"
        case .translation: "翻译"
        case .appearance: "外观与排版"
        case .appRules: "应用规则"
        case .sync: "数据同步"
        }
    }
}

private struct AppRuleDraft: Identifiable, Equatable {
    let id: UUID
    var displayName: String
    var bundleIdentifier: String
    var mode: AppInputMode
    var source: AppInputModeRuleSource

    init(rule: AppInputModeEffectiveRule) {
        id = UUID()
        displayName = rule.displayName
        bundleIdentifier = rule.bundleIdentifier
        mode = rule.mode
        source = rule.source
    }

    init(
        id: UUID = UUID(),
        displayName: String = "",
        bundleIdentifier: String = "",
        mode: AppInputMode = .english,
        source: AppInputModeRuleSource = .user
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.mode = mode
        self.source = source
    }
}

@MainActor
private final class FengYuPreferencesModel: ObservableObject {
    @Published var selectedTab: FengYuPreferencesTab
    @Published var settings: FengYuSettingsSnapshot
    @Published var rules: [AppRuleDraft]
    @Published var ruleSelection = Set<UUID>()
    @Published var migrateOnSyncDirChange = true
    @Published var errorMessage: String?
    @Published var statusMessage: String?

    let chineseFontChoices: [String]
    let englishFontChoices: [String]

    private let settingsStore: FengYuSettingsStore
    private let appModeCoordinator: AppInputModeCoordinator
    private var savedRules: [AppRuleDraft]
    nonisolated(unsafe) private var settingsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var rulesObserver: NSObjectProtocol?
    var closeWindow: (() -> Void)?

    init(
        initialTab: FengYuPreferencesTab = .input,
        settingsStore: FengYuSettingsStore = .shared,
        appModeCoordinator: AppInputModeCoordinator = .shared
    ) {
        self.selectedTab = initialTab
        self.settingsStore = settingsStore
        self.appModeCoordinator = appModeCoordinator
        let snapshot = settingsStore.snapshot
        self.settings = snapshot
        let loadedRules = appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
        self.rules = loadedRules
        self.savedRules = loadedRules

        let installed = NSFontManager.shared.availableFontFamilies.sorted()
        self.chineseFontChoices = Self.prioritizedFonts(
            preferred: [
                "PingFang SC",
                "Hiragino Sans GB",
                "Songti SC",
                "Heiti SC",
                "Kaiti SC",
                "STHeiti",
                "STSong",
                "Yuanti SC",
            ],
            installed: installed,
            current: snapshot.chineseFontName
        )
        self.englishFontChoices = Self.prioritizedFonts(
            preferred: [
                "SF Pro",
                "SF Mono",
                "Helvetica Neue",
                "Avenir Next",
                "Menlo",
                "Monaco",
                "JetBrains Mono",
                "Fira Code",
                "Inter",
            ],
            installed: installed,
            current: snapshot.englishFontName
        )

        settingsObserver = NotificationCenter.default.addObserver(
            forName: .fengYuSettingsDidChange,
            object: settingsStore,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let latest = self.settingsStore.snapshot
                if self.settings != latest {
                    self.settings = latest
                }
            }
        }
        rulesObserver = NotificationCenter.default.addObserver(
            forName: .fengYuAppRulesDidChange,
            object: appModeCoordinator,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.hasUnsavedRuleChanges else { return }
                let refreshed = self.appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
                self.rules = refreshed
                self.savedRules = refreshed
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        if let rulesObserver {
            NotificationCenter.default.removeObserver(rulesObserver)
        }
    }

    func stopObserving() {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let rulesObserver {
            NotificationCenter.default.removeObserver(rulesObserver)
            self.rulesObserver = nil
        }
    }

    var hasUnsavedRuleChanges: Bool {
        rules != savedRules
    }

    func updateSettings(_ transform: (inout FengYuSettingsSnapshot) -> Void) {
        settingsStore.update(transform)
        settings = settingsStore.snapshot
    }

    func resetInputDefaults() {
        let defaults = FengYuSettingsSnapshot.defaults
        updateSettings {
            $0.schema = defaults.schema
            $0.usesSimplifiedChinese = defaults.usesSimplifiedChinese
            $0.usesFullWidth = defaults.usesFullWidth
            $0.usesASCIIPunctuation = defaults.usesASCIIPunctuation
            $0.autoPairPunctuation = defaults.autoPairPunctuation
            $0.punctuationConversions = defaults.punctuationConversions
            $0.contextRecommendationEnabled = defaults.contextRecommendationEnabled
            $0.contextSentenceCompositionEnabled = defaults.contextSentenceCompositionEnabled
            $0.contextNextWordPredictionEnabled = defaults.contextNextWordPredictionEnabled
        }
    }

    func resetAppearanceDefaults() {
        let defaults = FengYuSettingsSnapshot.defaults
        updateSettings {
            $0.candidateOrientation = defaults.candidateOrientation
            $0.colorScheme = defaults.colorScheme
            $0.candidateLayoutDensity = defaults.candidateLayoutDensity
            $0.candidateCornerRadius = defaults.candidateCornerRadius
            $0.candidatePadding = defaults.candidatePadding
            $0.chineseFontName = defaults.chineseFontName
            $0.englishFontName = defaults.englishFontName
        }
    }

    func resetTranslationDefaults() {
        let defaults = FengYuSettingsSnapshot.defaults
        updateSettings {
            $0.showEnglishGloss = defaults.showEnglishGloss
            $0.showPhonetic = defaults.showPhonetic
            $0.candidateTranslationEnabled = defaults.candidateTranslationEnabled
            $0.translationTargetLanguage = defaults.translationTargetLanguage
            $0.onlineTranslationProvider = defaults.onlineTranslationProvider
            $0.onlineTranslationEndpoint = defaults.onlineTranslationEndpoint
            $0.deepLTranslationEndpoint = defaults.deepLTranslationEndpoint
            $0.onlineTranslationModel = defaults.onlineTranslationModel
            $0.preferOnlineTranslation = defaults.preferOnlineTranslation
        }
        _ = TranslationCredentialStore.saveAPIKey("")
    }

    var activeAppBundleIdentifier: String? {
        appModeCoordinator.activeAppBundleIdentifier
    }

    var activeAppDisplayName: String? {
        appModeCoordinator.activeAppDisplayName
    }

    var activeAppEffectiveRule: AppInputMode? {
        guard let bundleID = activeAppBundleIdentifier else { return nil }
        if hasUnsavedRuleChanges {
            let key = AppInputModeRulesStore.normalizeBundleIdentifier(bundleID)
            return rules.first {
                AppInputModeRulesStore.normalizeBundleIdentifier($0.bundleIdentifier) == key
            }?.mode
        }
        return appModeCoordinator.effectiveRule(for: bundleID)
    }

    func applyCurrentAppRule(_ action: AppInputModeRuleAction) {
        guard let bundleID = activeAppBundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !bundleID.isEmpty
        else {
            return
        }
        if !hasUnsavedRuleChanges {
            do {
                try appModeCoordinator.setRule(action, for: bundleID)
                let reloaded = appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
                rules = reloaded
                savedRules = reloaded
                ruleSelection.removeAll()
                errorMessage = nil
                switch action {
                case .chinese:
                    statusMessage = "已将当前应用设为默认中文。"
                case .english:
                    statusMessage = "已将当前应用设为默认英文。"
                case .none:
                    statusMessage = "已清除当前应用规则。"
                }
            } catch {
                errorMessage = error.localizedDescription
                statusMessage = nil
            }
            return
        }

        let key = AppInputModeRulesStore.normalizeBundleIdentifier(bundleID)
        let existingIndex = rules.firstIndex {
            AppInputModeRulesStore.normalizeBundleIdentifier($0.bundleIdentifier) == key
        }
        switch action {
        case .chinese, .english:
            let mode: AppInputMode = action == .chinese ? .chinese : .english
            if let existingIndex {
                rules[existingIndex].mode = mode
                if rules[existingIndex].source == .builtIn {
                    rules[existingIndex].source = .overridden
                }
                ruleSelection = [rules[existingIndex].id]
            } else {
                let draft = AppRuleDraft(
                    displayName: AppInputModeRulesStore.resolvedAppDisplayName(for: bundleID),
                    bundleIdentifier: bundleID,
                    mode: mode,
                    source: .user
                )
                rules.append(draft)
                ruleSelection = [draft.id]
            }
        case .none:
            if let existingIndex {
                rules.remove(at: existingIndex)
                ruleSelection.removeAll()
            }
        }
        errorMessage = nil
        statusMessage = "已更新当前应用规则，点击“保存应用规则”生效。"
    }

    func addEmptyRule() -> UUID {
        let draft = AppRuleDraft()
        rules.append(draft)
        ruleSelection = [draft.id]
        errorMessage = nil
        statusMessage = nil
        return draft.id
    }

    func addApplicationFromPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择应用程序"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let appURL = panel.url else {
            return
        }
        guard let bundle = Bundle(url: appURL),
            let bundleIdentifier = bundle.bundleIdentifier,
            !bundleIdentifier.isEmpty
        else {
            errorMessage = "所选应用不包含有效的 Bundle ID。"
            statusMessage = nil
            return
        }

        let normalizedKey = AppInputModeRulesStore.normalizeBundleIdentifier(bundleIdentifier)
        if let existingIndex = rules.firstIndex(where: {
            AppInputModeRulesStore.normalizeBundleIdentifier($0.bundleIdentifier) == normalizedKey
        }) {
            ruleSelection = [rules[existingIndex].id]
            errorMessage = nil
            statusMessage = "该应用已在规则列表中，已为你定位。"
            return
        }

        let name = AppInputModeRulesStore.resolvedAppDisplayName(for: bundleIdentifier)
        let draft = AppRuleDraft(
            displayName: name,
            bundleIdentifier: bundleIdentifier,
            mode: .english,
            source: .user
        )
        rules.append(draft)
        ruleSelection = [draft.id]
        errorMessage = nil
        statusMessage = "已添加 \(name)，点击“保存应用规则”使其生效。"
    }

    func deleteSelectedRules() {
        guard !ruleSelection.isEmpty else { return }
        rules.removeAll { ruleSelection.contains($0.id) }
        ruleSelection.removeAll()
        errorMessage = nil
        statusMessage = nil
    }

    func saveRules() {
        do {
            let effective = rules.map { draft in
                AppInputModeEffectiveRule(
                    bundleIdentifier: draft.bundleIdentifier,
                    displayName: draft.displayName,
                    mode: draft.mode,
                    source: draft.source
                )
            }
            try appModeCoordinator.saveEffectiveRules(effective)
            let reloaded = appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
            rules = reloaded
            savedRules = reloaded
            ruleSelection.removeAll()
            errorMessage = nil
            statusMessage = "应用规则已保存并生效。"
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    var deviceId: String {
        InputService.currentDeviceId()
    }

    var effectiveSyncDirectoryURL: URL {
        let custom = FengYuSettingsSnapshot.normalizedSyncDirectoryPath(settings.syncDirectoryPath)
        if custom.isEmpty {
            return InputServicePaths.defaultUserDataURL()
        }
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
    }

    var isUsingCustomSyncDirectory: Bool {
        !FengYuSettingsSnapshot.normalizedSyncDirectoryPath(settings.syncDirectoryPath).isEmpty
    }

    func chooseSyncDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择多端同步目录"
        panel.message = "请选择 iCloud Drive、OneDrive、Dropbox 或 Syncthing 同步目录。"
        panel.prompt = "选择同步目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = effectiveSyncDirectoryURL
        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }

        applySyncDirectory(selectedURL.path, isCustom: true)
    }

    func resetSyncDirectory() {
        applySyncDirectory("", isCustom: false)
    }

    func revealSyncDirectory() {
        let dir = effectiveSyncDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func reloadSyncDataNow() {
        guard !hasUnsavedRuleChanges else {
            errorMessage = "“应用规则”中有未保存修改，请先保存或撤销后再刷新同步数据。"
            statusMessage = nil
            return
        }
        do {
            let paths = try InputServicePaths.applicationDefaults()
            _ = try? CustomWordsStore.applicationDefaults().load()
            appModeCoordinator.refreshStoreFromApplicationDefaults()
            let reloadedRules = appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
            rules = reloadedRules
            savedRules = reloadedRules
            try NativeRuntime.shared.refreshConfiguration(paths: paths)
            NotificationCenter.default.post(name: .fengYuDidRefreshConfiguration, object: nil)
            errorMessage = nil
            statusMessage = "已重新加载同步目录中的词频、自定义词组与应用规则。"
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    private func applySyncDirectory(_ newCustomPath: String, isCustom: Bool) {
        guard !hasUnsavedRuleChanges else {
            errorMessage = "“应用规则”中有未保存修改，请先保存或撤销后再切换同步目录。"
            statusMessage = nil
            return
        }
        let previousURL = effectiveSyncDirectoryURL
        let targetURL = isCustom
            ? URL(fileURLWithPath: (newCustomPath as NSString).expandingTildeInPath, isDirectory: true)
            : InputServicePaths.defaultUserDataURL()
        do {
            if migrateOnSyncDirChange {
                try UserDataMigrator.migrate(from: previousURL, to: targetURL)
            }
            NotificationCenter.default.post(name: .fengYuWillRefreshConfiguration, object: nil)
            settingsStore.update { $0.syncDirectoryPath = isCustom ? newCustomPath : "" }
            let paths = try InputServicePaths.applicationDefaults()
            appModeCoordinator.refreshStoreFromApplicationDefaults()
            let reloadedRules = appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
            rules = reloadedRules
            savedRules = reloadedRules
            try NativeRuntime.shared.refreshConfiguration(paths: paths)
            NotificationCenter.default.post(name: .fengYuDidRefreshConfiguration, object: nil)
            errorMessage = nil
            statusMessage = isCustom
                ? "已切换同步目录并立即生效。"
                : "已恢复默认本地数据目录。"
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    func resetRulesToBuiltIn() {
        do {
            try appModeCoordinator.resetUserRules()
            let reloaded = appModeCoordinator.allEffectiveRules().map(AppRuleDraft.init(rule:))
            rules = reloaded
            savedRules = reloaded
            ruleSelection.removeAll()
            errorMessage = nil
            statusMessage = "已恢复全部内置应用规则。"
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    private static func prioritizedFonts(
        preferred: [String],
        installed: [String],
        current: String
    ) -> [String] {
        let installedSet = Set(installed)
        var ordered = [String]()
        var seen = Set<String>()
        for name in preferred where installedSet.contains(name) && seen.insert(name).inserted {
            ordered.append(name)
        }
        if !current.isEmpty, seen.insert(current).inserted {
            ordered.insert(current, at: 0)
        }
        for name in installed where seen.insert(name).inserted {
            ordered.append(name)
        }
        return ordered
    }
}

private struct CandidatePreviewRepresentable: NSViewRepresentable {
    let settings: FengYuSettingsSnapshot

    private static let previewMenu = MenuSnapshot(
        pageSize: 4,
        pageNumber: 0,
        isLastPage: false,
        highlightedIndex: 0,
        candidates: [
            CandidateSnapshot(text: "风语", comment: "fy"),
            CandidateSnapshot(text: "Swift6", comment: "eng"),
            CandidateSnapshot(text: "候选窗", comment: nil),
            CandidateSnapshot(text: "macOS", comment: "26"),
        ]
    )

    func makeNSView(context: Context) -> CandidatePreviewContainerView {
        CandidatePreviewContainerView()
    }

    func updateNSView(_ container: CandidatePreviewContainerView, context: Context) {
        container.update(settings: settings, menu: Self.previewMenu)
    }
}

private final class CandidatePreviewContainerView: NSView {
    private let candidateView = CandidateListView(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(candidateView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(settings: FengYuSettingsSnapshot, menu: MenuSnapshot) {
        let theme = CandidateWindowTheme.system(
            environment: .current,
            settings: settings
        )
        let appearance: NSAppearance?
        switch settings.colorScheme {
        case .system:
            appearance = nil
        case .light:
            appearance = NSAppearance(named: .aqua)
        case .dark:
            appearance = NSAppearance(named: .darkAqua)
        }
        candidateView.appearance = appearance
        candidateView.update(
            model: CandidateWindowModel(menu: menu),
            theme: theme,
            orientation: settings.candidateOrientation
        )
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let preferred = candidateView.preferredSize
        return NSSize(
            width: max(preferred.width + 16, 220),
            height: max(preferred.height + 16, 56)
        )
    }

    override func layout() {
        super.layout()
        let preferred = candidateView.preferredSize
        let size = NSSize(
            width: min(preferred.width, max(bounds.width - 8, 1)),
            height: min(preferred.height, max(bounds.height - 8, 1))
        )
        candidateView.frame = NSRect(
            x: floor((bounds.width - size.width) / 2),
            y: floor((bounds.height - size.height) / 2),
            width: size.width,
            height: size.height
        )
    }
}

private struct FengYuPreferencesView: View {
    @ObservedObject var model: FengYuPreferencesModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.selectedTab) {
                ForEach(FengYuPreferencesTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            switch model.selectedTab {
            case .input:
                InputPreferencesTab(model: model)
            case .translation:
                TranslationPreferencesTab(model: model)
            case .appearance:
                AppearancePreferencesTab(model: model)
            case .appRules:
                AppRulesPreferencesTab(model: model)
            case .sync:
                SyncPreferencesTab(model: model)
            }
        }
        .frame(minWidth: 640, idealWidth: 700, minHeight: 520, idealHeight: 600)
        .onChange(of: model.selectedTab) { _ in
            model.errorMessage = nil
            model.statusMessage = nil
        }
    }
}

private struct InputPreferencesTab: View {
    @ObservedObject var model: FengYuPreferencesModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("输入方案") {
                    LabeledContent("输入方案") {
                        Picker("", selection: schemaBinding) {
                            ForEach(FengYuSchema.allCases, id: \.self) { schema in
                                Text(schema.displayName).tag(schema)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    LabeledContent("中文简繁") {
                        Picker("", selection: simplifiedChineseBinding) {
                            Text("简体中文").tag(true)
                            Text("繁体中文").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    LabeledContent("字符宽度") {
                        Picker("", selection: fullWidthBinding) {
                            Text("半角").tag(false)
                            Text("全角").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                Section("标点与符号") {
                    LabeledContent("标点模式") {
                        Picker("", selection: asciiPunctuationBinding) {
                            Text("中文标点").tag(false)
                            Text("英文标点").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    Toggle(isOn: autoPairBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("成对符号自动补全")
                            Text("开启后，在中文模式下输入 \"、'、(、[、< 将自动成对输出“”、‘’、（）、【】、《》，并将光标移至符号中间。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                }

                Section {
                    ForEach(PunctuationConversion.allCases, id: \.self) { conversion in
                        Toggle(conversion.displayName, isOn: punctuationBinding(for: conversion))
                            .toggleStyle(.switch)
                    }
                    .disabled(model.settings.usesASCIIPunctuation)
                } header: {
                    Text("中文标点映射")
                } footer: {
                    Text(
                        model.settings.usesASCIIPunctuation
                            ? "切换为“中文标点”后可自定义各项中文标点映射。"
                            : "在中文标点模式下，按对应按键时自动转换为中文标点。"
                    )
                }

                Section {
                    Toggle("按上文智能选词", isOn: contextRecommendationBinding)
                        .toggleStyle(.switch)
                    Toggle("按上文长句组词", isOn: contextSentenceCompositionBinding)
                        .toggleStyle(.switch)
                    Toggle("打完一词后显示联想", isOn: contextNextWordPredictionBinding)
                        .toggleStyle(.switch)
                } header: {
                    Text("智能上文推荐（本机离线）")
                } footer: {
                    Text("使用内置小模型在本地 CPU 读取光标前上文进行重排、组句与联想，不联网、不读取密码框及终端窗口。")
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("恢复输入默认") {
                    model.resetInputDefaults()
                }
                Spacer()
                Button("完成") {
                    model.closeWindow?()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
    }

    private var schemaBinding: Binding<FengYuSchema> {
        Binding(
            get: { model.settings.schema },
            set: { value in model.updateSettings { $0.schema = value } }
        )
    }

    private var simplifiedChineseBinding: Binding<Bool> {
        Binding(
            get: { model.settings.usesSimplifiedChinese },
            set: { value in model.updateSettings { $0.usesSimplifiedChinese = value } }
        )
    }

    private var fullWidthBinding: Binding<Bool> {
        Binding(
            get: { model.settings.usesFullWidth },
            set: { value in model.updateSettings { $0.usesFullWidth = value } }
        )
    }

    private var asciiPunctuationBinding: Binding<Bool> {
        Binding(
            get: { model.settings.usesASCIIPunctuation },
            set: { value in model.updateSettings { $0.usesASCIIPunctuation = value } }
        )
    }

    private var autoPairBinding: Binding<Bool> {
        Binding(
            get: { model.settings.autoPairPunctuation },
            set: { value in model.updateSettings { $0.autoPairPunctuation = value } }
        )
    }

    private func punctuationBinding(for conversion: PunctuationConversion) -> Binding<Bool> {
        Binding(
            get: { model.settings.punctuationConversions.contains(conversion) },
            set: { enabled in
                model.updateSettings {
                    if enabled {
                        $0.punctuationConversions.insert(conversion)
                    } else {
                        $0.punctuationConversions.remove(conversion)
                    }
                }
            }
        )
    }

    private var contextRecommendationBinding: Binding<Bool> {
        Binding(
            get: { model.settings.contextRecommendationEnabled },
            set: { value in
                model.updateSettings { $0.contextRecommendationEnabled = value }
                ContextModelManager.shared.warmUpIfEnabled()
            }
        )
    }

    private var contextSentenceCompositionBinding: Binding<Bool> {
        Binding(
            get: { model.settings.contextSentenceCompositionEnabled },
            set: { value in
                model.updateSettings { $0.contextSentenceCompositionEnabled = value }
                ContextModelManager.shared.warmUpIfEnabled()
            }
        )
    }

    private var contextNextWordPredictionBinding: Binding<Bool> {
        Binding(
            get: { model.settings.contextNextWordPredictionEnabled },
            set: { value in
                model.updateSettings { $0.contextNextWordPredictionEnabled = value }
                ContextModelManager.shared.warmUpIfEnabled()
            }
        )
    }
}

private struct TranslationPreferencesTab: View {
    private enum Field: Hashable {
        case endpoint
        case model
        case apiKey
    }

    @ObservedObject var model: FengYuPreferencesModel
    @State private var endpointDraft = ""
    @State private var modelDraft = ""
    @State private var apiKeyDraft = TranslationCredentialStore.readAPIKey()
    @State private var isTesting = false
    @State private var testStatusMessage: String?
    @State private var testSucceeded = false
    @FocusState private var focusedField: Field?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("候选旁显示英文释义", isOn: showEnglishGlossBinding)
                        .toggleStyle(.switch)
                    Toggle("显示英文音标", isOn: showPhoneticBinding)
                        .toggleStyle(.switch)
                        .disabled(!model.settings.showEnglishGloss && !model.settings.candidateTranslationEnabled)
                } header: {
                    Text("离线释义")
                } footer: {
                    Text("查本机离线中英词表（ECDICT，不联网），在中文候选旁展示简短英文释义与国际音标。")
                }

                Section {
                    Toggle("按 Ctrl + Enter 翻译高亮候选", isOn: candidateTranslationBinding)
                        .toggleStyle(.switch)
                    Picker("目标语言", selection: targetLanguageBinding) {
                        ForEach(TranslationTargetLanguage.allCases, id: \.self) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .disabled(!model.settings.candidateTranslationEnabled)
                } header: {
                    Text("候选词翻译")
                } footer: {
                    Text("打字组合期间按下 Ctrl + Enter 翻译当前高亮候选：仅有 1 条译文时直接上屏，多条时弹出列表供选择；无编码时放行给应用。英文优先查本机词表，未收录句子在 macOS 26+ 使用系统离线翻译或下方可选在线服务。")
                }

                Section {
                    Picker("在线服务", selection: onlineProviderBinding) {
                        ForEach(OnlineTranslationProvider.allCases, id: \.self) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }

                    if model.settings.onlineTranslationProvider != .none {
                        TextField(
                            "接口地址",
                            text: $endpointDraft,
                            prompt: Text(endpointPrompt)
                        )
                        .focused($focusedField, equals: .endpoint)
                        .onSubmit { commitEndpointDraft() }

                        if model.settings.onlineTranslationProvider == .openAI {
                            TextField(
                                "模型名称",
                                text: $modelDraft,
                                prompt: Text("gpt-4o-mini")
                            )
                            .focused($focusedField, equals: .model)
                            .onSubmit { commitModelDraft() }
                        }
                        SecureField(
                            "API Key",
                            text: $apiKeyDraft,
                            prompt: Text("保存在本机钥匙串（本地地址可留空）")
                        )
                        .focused($focusedField, equals: .apiKey)
                        .onSubmit { _ = commitAPIKeyDraft() }

                        Toggle("英文词汇也优先使用在线翻译", isOn: preferOnlineBinding)
                            .toggleStyle(.switch)

                        HStack {
                            Button(isTesting ? "正在测试…" : "测试连接") {
                                runConnectionTest()
                            }
                            .disabled(isTesting)

                            if let testStatusMessage {
                                Text(testStatusMessage)
                                    .font(.caption)
                                    .foregroundStyle(testSucceeded ? Color.green : Color.red)
                                    .lineLimit(2)
                            }
                        }
                    }
                } header: {
                    Text("在线 / 自定义翻译（可选）")
                } footer: {
                    Text("仅在主动按下 Ctrl + Enter 时按需发送当前候选文本；密码框及终端窗口不会发起网络请求。API Key 仅保存在本机钥匙串，不进入同步目录。")
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("恢复翻译默认") {
                    model.resetTranslationDefaults()
                    apiKeyDraft = ""
                    syncDraftsFromSettings()
                    testStatusMessage = nil
                }
                Spacer()
                Button("完成") {
                    commitAllDrafts()
                    model.closeWindow?()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .onAppear {
            syncDraftsFromSettings()
        }
        .onDisappear {
            commitAllDrafts()
        }
        .onChange(of: focusedField) { previous in
            // Commit pending text field drafts only when focus leaves the field.
            if previous != .endpoint { commitEndpointDraft() }
            if previous != .model { commitModelDraft() }
            if previous != .apiKey, !apiKeyDraft.isEmpty || !TranslationCredentialStore.readAPIKey().isEmpty {
                _ = commitAPIKeyDraft()
            }
        }
    }

    private func syncDraftsFromSettings() {
        endpointDraft = model.settings.activeOnlineTranslationEndpoint
        modelDraft = model.settings.onlineTranslationModel
    }

    private func commitEndpointDraft(for providerOverride: OnlineTranslationProvider? = nil) {
        let provider = providerOverride ?? model.settings.onlineTranslationProvider
        switch provider {
        case .none:
            break
        case .openAI:
            if model.settings.onlineTranslationEndpoint != FengYuSettingsSnapshot.normalizedTranslationEndpoint(endpointDraft) {
                model.updateSettings { $0.onlineTranslationEndpoint = endpointDraft }
            }
        case .deepL:
            if model.settings.deepLTranslationEndpoint != FengYuSettingsSnapshot.normalizedTranslationEndpoint(endpointDraft) {
                model.updateSettings { $0.deepLTranslationEndpoint = endpointDraft }
            }
        }
    }

    private func commitModelDraft() {
        if model.settings.onlineTranslationModel != FengYuSettingsSnapshot.normalizedTranslationModel(modelDraft) {
            model.updateSettings { $0.onlineTranslationModel = modelDraft }
        }
    }

    @discardableResult
    private func commitAPIKeyDraft() -> Bool {
        if TranslationCredentialStore.saveAPIKey(apiKeyDraft) {
            return true
        }
        testSucceeded = false
        testStatusMessage = "保存 API Key 到钥匙串失败，请检查钥匙串访问权限。"
        return false
    }

    private func commitAllDrafts() {
        commitEndpointDraft()
        commitModelDraft()
        if model.settings.onlineTranslationProvider != .none {
            _ = commitAPIKeyDraft()
        }
    }

    private var endpointPrompt: String {
        switch model.settings.onlineTranslationProvider {
        case .none: ""
        case .openAI: "https://api.openai.com/v1 或 http://127.0.0.1:11434/v1"
        case .deepL: "https://api-free.deepl.com/v2/translate 或 DeepLX 地址"
        }
    }

    private var showEnglishGlossBinding: Binding<Bool> {
        Binding(
            get: { model.settings.showEnglishGloss },
            set: { value in model.updateSettings { $0.showEnglishGloss = value } }
        )
    }

    private var showPhoneticBinding: Binding<Bool> {
        Binding(
            get: { model.settings.showPhonetic },
            set: { value in model.updateSettings { $0.showPhonetic = value } }
        )
    }

    private var candidateTranslationBinding: Binding<Bool> {
        Binding(
            get: { model.settings.candidateTranslationEnabled },
            set: { value in model.updateSettings { $0.candidateTranslationEnabled = value } }
        )
    }

    private var targetLanguageBinding: Binding<TranslationTargetLanguage> {
        Binding(
            get: { model.settings.translationTargetLanguage },
            set: { value in model.updateSettings { $0.translationTargetLanguage = value } }
        )
    }

    private var onlineProviderBinding: Binding<OnlineTranslationProvider> {
        Binding(
            get: { model.settings.onlineTranslationProvider },
            set: { value in
                commitEndpointDraft()
                commitModelDraft()
                model.updateSettings { $0.onlineTranslationProvider = value }
                endpointDraft = model.settings.activeOnlineTranslationEndpoint
                modelDraft = model.settings.onlineTranslationModel
                testStatusMessage = nil
            }
        )
    }

    private var preferOnlineBinding: Binding<Bool> {
        Binding(
            get: { model.settings.preferOnlineTranslation },
            set: { value in model.updateSettings { $0.preferOnlineTranslation = value } }
        )
    }

    private func runConnectionTest() {
        commitAllDrafts()
        isTesting = true
        testStatusMessage = nil
        let provider = model.settings.onlineTranslationProvider
        let endpoint = model.settings.activeOnlineTranslationEndpoint
        let modelName = model.settings.onlineTranslationModel
        let target = model.settings.translationTargetLanguage
        let apiKey = apiKeyDraft
        Task {
            let result = await TranslationService.shared.testConnection(
                provider: provider,
                endpoint: endpoint,
                model: modelName,
                apiKey: apiKey,
                targetLanguage: target
            )
            await MainActor.run {
                isTesting = false
                switch result {
                case .success(let preview):
                    testSucceeded = true
                    testStatusMessage = "连接成功：「预算」→ \(preview)"
                case .failure(let error):
                    testSucceeded = false
                    testStatusMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct AppearancePreferencesTab: View {
    @ObservedObject var model: FengYuPreferencesModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("实时预览") {
                    CandidatePreviewRepresentable(settings: model.settings)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: model.settings.candidateOrientation == .vertical ? 176 : 64)
                }

                Section("候选窗布局") {
                    LabeledContent("候选排列") {
                        Picker("", selection: orientationBinding) {
                            ForEach(CandidateOrientation.allCases, id: \.self) { value in
                                Text(value.displayName).tag(value)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    LabeledContent("候选主题") {
                        Picker("", selection: colorSchemeBinding) {
                            ForEach(CandidateColorScheme.allCases, id: \.self) { value in
                                Text(value.displayName).tag(value)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    LabeledContent("布局密度") {
                        Picker("", selection: densityBinding) {
                            ForEach(CandidateLayoutDensity.allCases, id: \.self) { value in
                                Text(value.displayName).tag(value)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    LabeledContent("窗口圆角") {
                        HStack(spacing: 10) {
                            Slider(
                                value: cornerRadiusBinding,
                                in: Double(FengYuSettingsSnapshot.cornerRadiusRange.lowerBound)...Double(FengYuSettingsSnapshot.cornerRadiusRange.upperBound),
                                step: 1
                            )
                            .frame(width: 180)
                            Text("\(model.settings.candidateCornerRadius) pt")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 38, alignment: .trailing)
                        }
                    }

                    LabeledContent("窗口边距") {
                        HStack(spacing: 10) {
                            Slider(
                                value: paddingBinding,
                                in: Double(FengYuSettingsSnapshot.paddingRange.lowerBound)...Double(FengYuSettingsSnapshot.paddingRange.upperBound),
                                step: 1
                            )
                            .frame(width: 180)
                            Text("\(model.settings.candidatePadding) pt")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 38, alignment: .trailing)
                        }
                    }
                }

                Section {
                    LabeledContent("中文字体") {
                        Picker("", selection: chineseFontBinding) {
                            Text("跟随系统").tag("")
                            Divider()
                            ForEach(model.chineseFontChoices, id: \.self) { family in
                                Text(family).tag(family)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 220)
                    }

                    LabeledContent("英文字体") {
                        Picker("", selection: englishFontBinding) {
                            Text("跟随系统").tag("")
                            Divider()
                            ForEach(model.englishFontChoices, id: \.self) { family in
                                Text(family).tag(family)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 220)
                    }
                } header: {
                    Text("字体")
                } footer: {
                    Text("候选词、注释与序号会自动按字符类型分别采用中文字体与英文字体，并保持排版与渲染一致。")
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("恢复外观默认") {
                    model.resetAppearanceDefaults()
                }
                Spacer()
                Button("完成") {
                    model.closeWindow?()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
    }

    private var orientationBinding: Binding<CandidateOrientation> {
        Binding(
            get: { model.settings.candidateOrientation },
            set: { value in model.updateSettings { $0.candidateOrientation = value } }
        )
    }

    private var colorSchemeBinding: Binding<CandidateColorScheme> {
        Binding(
            get: { model.settings.colorScheme },
            set: { value in model.updateSettings { $0.colorScheme = value } }
        )
    }

    private var densityBinding: Binding<CandidateLayoutDensity> {
        Binding(
            get: { model.settings.candidateLayoutDensity },
            set: { value in model.updateSettings { $0.candidateLayoutDensity = value } }
        )
    }

    private var cornerRadiusBinding: Binding<Double> {
        Binding(
            get: { Double(model.settings.candidateCornerRadius) },
            set: { value in model.updateSettings { $0.candidateCornerRadius = Int(value.rounded()) } }
        )
    }

    private var paddingBinding: Binding<Double> {
        Binding(
            get: { Double(model.settings.candidatePadding) },
            set: { value in model.updateSettings { $0.candidatePadding = Int(value.rounded()) } }
        )
    }

    private var chineseFontBinding: Binding<String> {
        Binding(
            get: { model.settings.chineseFontName },
            set: { value in model.updateSettings { $0.chineseFontName = value } }
        )
    }

    private var englishFontBinding: Binding<String> {
        Binding(
            get: { model.settings.englishFontName },
            set: { value in model.updateSettings { $0.englishFontName = value } }
        )
    }
}

private struct AppRulesPreferencesTab: View {
    @ObservedObject var model: FengYuPreferencesModel
    @FocusState private var focusedRuleID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: rememberAppModeBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("按应用记忆上次中英状态")
                        Text("开启时，切换回某个应用会自动恢复上次在该应用中使用的中/英状态（首次访问按下方规则）；关闭时，每次切换均按下方规则应用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                if let activeBundleID = model.activeAppBundleIdentifier {
                    let activeRule = model.activeAppEffectiveRule
                    Divider()
                    HStack(spacing: 8) {
                        Text("当前应用：\(model.activeAppDisplayName ?? activeBundleID)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        CurrentAppRuleButton(
                            title: "默认中文",
                            isActive: activeRule == .chinese
                        ) {
                            model.applyCurrentAppRule(.chinese)
                        }
                        CurrentAppRuleButton(
                            title: "默认英文",
                            isActive: activeRule == .english
                        ) {
                            model.applyCurrentAppRule(.english)
                        }
                        Button("清除规则") {
                            model.applyCurrentAppRule(.none)
                        }
                        .buttonStyle(.bordered)
                        .disabled(activeRule == nil)
                    }
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            HStack(spacing: 8) {
                Button {
                    focusedRuleID = model.addEmptyRule()
                } label: {
                    Label("添加规则", systemImage: "plus")
                }

                Button {
                    model.addApplicationFromPanel()
                } label: {
                    Label("选择应用…", systemImage: "app.badge.plus")
                }

                Button {
                    model.deleteSelectedRules()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(model.ruleSelection.isEmpty)
                .help("删除所选规则")
                .accessibilityLabel("删除所选规则")

                Divider()
                    .frame(height: 18)

                Button("恢复内置规则") {
                    model.resetRulesToBuiltIn()
                }

                Spacer()
                Text("\(model.rules.count) 条规则")
                    .foregroundStyle(.secondary)
            }
            .padding(12)

            Divider()

            Table($model.rules, selection: $model.ruleSelection) {
                TableColumn("应用") { $rule in
                    TextField("应用名称", text: $rule.displayName)
                        .textFieldStyle(.plain)
                }
                .width(min: 110, ideal: 150)

                TableColumn("Bundle ID") { $rule in
                    TextField("com.example.App", text: $rule.bundleIdentifier)
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .monospaced))
                        .focused($focusedRuleID, equals: rule.id)
                }
                .width(min: 200, ideal: 260)

                TableColumn("默认模式") { $rule in
                    Picker("", selection: $rule.mode) {
                        ForEach(AppInputMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                .width(min: 90, ideal: 100, max: 120)

                TableColumn("来源") { $rule in
                    Text(rule.source.displayName)
                        .foregroundStyle(.secondary)
                }
                .width(min: 60, ideal: 70, max: 84)
            }
            .onDeleteCommand {
                model.deleteSelectedRules()
            }

            Divider()

            HStack(spacing: 10) {
                if let errorMessage = model.errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let statusMessage = model.statusMessage {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                Button("关闭") {
                    model.closeWindow?()
                }
                .keyboardShortcut(.cancelAction)
                Button("保存应用规则") {
                    model.saveRules()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.hasUnsavedRuleChanges)
            }
            .padding(12)
        }
    }

    private var rememberAppModeBinding: Binding<Bool> {
        Binding(
            get: { model.settings.rememberAppInputMode },
            set: { value in model.updateSettings { $0.rememberAppInputMode = value } }
        )
    }
}

private struct CurrentAppRuleButton: View {
    let title: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        if isActive {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
        } else {
            Button(title, action: action)
                .buttonStyle(.bordered)
        }
    }
}

private struct SyncPreferencesTab: View {
    @ObservedObject var model: FengYuPreferencesModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("多端同步目录（iCloud Drive / OneDrive / Syncthing）") {
                    LabeledContent("当前目录") {
                        Text(model.effectiveSyncDirectoryURL.path)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }

                    LabeledContent("本机分片 ID") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(model.deviceId)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                            Text("仅写入 user_frequency.\(model.deviceId).tsv")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $model.migrateOnSyncDirChange) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("切换目录时迁移现有数据")
                            Text("不覆盖已有词组，自动按最新时间合并")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    HStack(spacing: 8) {
                        Spacer()
                        Button("选择同步目录…") {
                            model.chooseSyncDirectory()
                        }
                        Button("恢复默认目录") {
                            model.resetSyncDirectory()
                        }
                        .disabled(!model.isUsingCustomSyncDirectory)
                        Button("在 Finder 中打开") {
                            model.revealSyncDirectory()
                        }
                        Button("立即重载") {
                            model.reloadSyncDataNow()
                        }
                    }
                }

                Section("同步说明") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• 词频按设备分片存储，并采用 30 天半衰期指数衰减，多端各自写入互不冲突。")
                        Text("• 自定义词组（custom_words.tsv）支持跨端删除与网盘冲突副本自动合并。")
                        Text("• 若使用 Syncthing，建议在忽略规则中排除 *.lock 与 *.tmp 临时文件。")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if let errorMessage = model.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let statusMessage = model.statusMessage {
                    Text(statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                Button("关闭") {
                    model.closeWindow?()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
    }
}

@MainActor
final class FengYuPreferencesWindowController: NSWindowController, NSWindowDelegate {
    private let model: FengYuPreferencesModel
    var onWindowClosed: (() -> Void)?

    init(
        initialTab: FengYuPreferencesTab = .input,
        settingsStore: FengYuSettingsStore = .shared,
        appModeCoordinator: AppInputModeCoordinator = .shared
    ) {
        let model = FengYuPreferencesModel(
            initialTab: initialTab,
            settingsStore: settingsStore,
            appModeCoordinator: appModeCoordinator
        )
        self.model = model

        let hostingController = NSHostingController(
            rootView: FengYuPreferencesView(model: model)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = "风语偏好设置"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 680, height: 580))
        window.contentMinSize = NSSize(width: 620, height: 500)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
        model.closeWindow = { [weak window] in
            window?.performClose(nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func selectTab(_ tab: FengYuPreferencesTab) {
        model.selectedTab = tab
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.hasUnsavedRuleChanges else {
            return true
        }
        let alert = NSAlert()
        alert.messageText = "放弃未保存的应用规则修改？"
        alert.informativeText = "关闭后，本次对应用切换规则的修改不会保留。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "放弃修改")
        alert.addButton(withTitle: "继续编辑")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        model.stopObserving()
        onWindowClosed?()
    }
}
