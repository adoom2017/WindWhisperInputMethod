import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum FengYuPreferencesTab: String, CaseIterable, Identifiable {
    case input
    case appearance
    case appRules
    case sync

    var id: String { rawValue }

    var title: String {
        switch self {
        case .input: "输入与标点"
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

    var activeAppBundleIdentifier: String? {
        appModeCoordinator.activeAppBundleIdentifier
    }

    var activeAppDisplayName: String? {
        appModeCoordinator.activeAppDisplayName
    }

    var activeAppEffectiveRule: AppInputMode? {
        guard let bundleID = activeAppBundleIdentifier else { return nil }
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
    @FocusState private var focusedRuleID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.selectedTab) {
                ForEach(FengYuPreferencesTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            switch model.selectedTab {
            case .input:
                inputTab
            case .appearance:
                appearanceTab
            case .appRules:
                appRulesTab
            case .sync:
                syncTab
            }
        }
        .frame(minWidth: 640, idealWidth: 700, minHeight: 500, idealHeight: 560)
    }

    private var inputTab: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox("输入方案") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("输入方案")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: schemaBinding) {
                                    ForEach(FengYuSchema.allCases, id: \.self) { schema in
                                        Text(schema.displayName).tag(schema)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 320)
                                Spacer()
                            }

                            HStack {
                                Text("中文简繁")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: simplifiedChineseBinding) {
                                    Text("简体中文").tag(true)
                                    Text("繁体中文").tag(false)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 220)
                                Spacer()
                            }

                            HStack {
                                Text("字符宽度")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: fullWidthBinding) {
                                    Text("半角").tag(false)
                                    Text("全角").tag(true)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 220)
                                Spacer()
                            }
                        }
                        .padding(10)
                    }

                    GroupBox("标点与符号") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("标点模式")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: asciiPunctuationBinding) {
                                    Text("中文标点").tag(false)
                                    Text("英文标点").tag(true)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 220)
                                Spacer()
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Toggle("成对符号自动补全", isOn: autoPairBinding)
                                Text("开启后，在中文模式下输入 \"、'、(、[、< 将自动成对输出“”、‘’、（）、【】、《》，并将光标移至符号中间。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.leading, 100)

                            Divider()

                            VStack(alignment: .leading, spacing: 8) {
                                Text("中文标点映射")
                                    .font(.subheadline.weight(.medium))

                                LazyVGrid(
                                    columns: [
                                        GridItem(.flexible(), alignment: .leading),
                                        GridItem(.flexible(), alignment: .leading),
                                    ],
                                    alignment: .leading,
                                    spacing: 8
                                ) {
                                    ForEach(PunctuationConversion.allCases, id: \.self) { conversion in
                                        Toggle(
                                            conversion.displayName,
                                            isOn: punctuationBinding(for: conversion)
                                        )
                                    }
                                }
                                .disabled(model.settings.usesASCIIPunctuation)

                                if model.settings.usesASCIIPunctuation {
                                    Text("切换为“中文标点”后可自定义各项中文标点映射。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.leading, 100)
                        }
                        .padding(10)
                    }
                }
                .padding(16)
            }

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

    private var appearanceTab: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("实时预览")
                            .font(.headline)
                        CandidatePreviewRepresentable(settings: model.settings)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: model.settings.candidateOrientation == .vertical ? 176 : 64)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                            )
                    }

                    GroupBox("候选窗布局") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("候选排列")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: orientationBinding) {
                                    ForEach(CandidateOrientation.allCases, id: \.self) { value in
                                        Text(value.displayName).tag(value)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 200)
                                Spacer()
                            }

                            HStack {
                                Text("候选主题")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: colorSchemeBinding) {
                                    ForEach(CandidateColorScheme.allCases, id: \.self) { value in
                                        Text(value.displayName).tag(value)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 260)
                                Spacer()
                            }

                            HStack {
                                Text("布局密度")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: densityBinding) {
                                    ForEach(CandidateLayoutDensity.allCases, id: \.self) { value in
                                        Text(value.displayName).tag(value)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 260)
                                Spacer()
                            }

                            HStack {
                                Text("窗口圆角")
                                    .frame(width: 92, alignment: .trailing)
                                Slider(
                                    value: cornerRadiusBinding,
                                    in: Double(FengYuSettingsSnapshot.cornerRadiusRange.lowerBound)...Double(FengYuSettingsSnapshot.cornerRadiusRange.upperBound),
                                    step: 1
                                )
                                .frame(maxWidth: 220)
                                Text("\(model.settings.candidateCornerRadius) pt")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .trailing)
                                Spacer()
                            }

                            HStack {
                                Text("窗口边距")
                                    .frame(width: 92, alignment: .trailing)
                                Slider(
                                    value: paddingBinding,
                                    in: Double(FengYuSettingsSnapshot.paddingRange.lowerBound)...Double(FengYuSettingsSnapshot.paddingRange.upperBound),
                                    step: 1
                                )
                                .frame(maxWidth: 220)
                                Text("\(model.settings.candidatePadding) pt")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .trailing)
                                Spacer()
                            }
                        }
                        .padding(10)
                    }

                    GroupBox("字体") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("中文字体")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: chineseFontBinding) {
                                    Text("跟随系统").tag("")
                                    Divider()
                                    ForEach(model.chineseFontChoices, id: \.self) { family in
                                        Text(family).tag(family)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 260)
                                Spacer()
                            }

                            HStack {
                                Text("英文字体")
                                    .frame(width: 92, alignment: .trailing)
                                Picker("", selection: englishFontBinding) {
                                    Text("跟随系统").tag("")
                                    Divider()
                                    ForEach(model.englishFontChoices, id: \.self) { family in
                                        Text(family).tag(family)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 260)
                                Spacer()
                            }

                            Text("候选词、注释与序号会自动按字符类型分别采用中文字体与英文字体，并保持排版与渲染一致。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 100)
                        }
                        .padding(10)
                    }
                }
                .padding(16)
            }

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

    private var appRulesTab: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("按应用记忆上次中英状态", isOn: rememberAppModeBinding)
                Text("开启时，切换回某个应用会自动恢复上次在该应用中使用的中/英状态（首次访问按下方规则）；关闭时，每次切换均按下方规则应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let activeBundleID = model.activeAppBundleIdentifier {
                    let activeRule = model.activeAppEffectiveRule
                    HStack(spacing: 8) {
                        Text("当前应用：\(model.activeAppDisplayName ?? activeBundleID)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        currentAppRuleButton(
                            title: "默认中文",
                            isActive: activeRule == .chinese
                        ) {
                            model.applyCurrentAppRule(.chinese)
                        }
                        currentAppRuleButton(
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
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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

    private var syncTab: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox("多端同步目录（iCloud Drive / OneDrive / Syncthing）") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(alignment: .top, spacing: 10) {
                                Text("当前目录")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 78, alignment: .leading)
                                Text(model.effectiveSyncDirectoryURL.path)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            HStack(spacing: 10) {
                                Text("本机分片 ID")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 78, alignment: .leading)
                                Text(model.deviceId)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                Text("（仅写入 user_frequency.\(model.deviceId).tsv）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Toggle("切换目录时迁移现有数据（不覆盖已有词组，自动按最新时间合并）", isOn: $model.migrateOnSyncDirChange)
                            HStack(spacing: 10) {
                                Button("选择同步目录...") {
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
                        .padding(10)
                    }

                    GroupBox("同步说明") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• 词频按设备分片存储，并采用 30 天半衰期指数衰减，多端各自写入互不冲突。")
                            Text("• 自定义词组（custom_words.tsv）支持跨端删除与网盘冲突副本自动合并。")
                            Text("• 若使用 Syncthing，建议在忽略规则中排除 *.lock 与 *.tmp 临时文件。")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    }
                }
                .padding(16)
            }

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

    @ViewBuilder
    private func currentAppRuleButton(
        title: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        if isActive {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
        } else {
            Button(title, action: action)
                .buttonStyle(.bordered)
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

    private var autoPairBinding: Binding<Bool> {
        Binding(
            get: { model.settings.autoPairPunctuation },
            set: { value in model.updateSettings { $0.autoPairPunctuation = value } }
        )
    }

    private var rememberAppModeBinding: Binding<Bool> {
        Binding(
            get: { model.settings.rememberAppInputMode },
            set: { value in model.updateSettings { $0.rememberAppInputMode = value } }
        )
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
        window.setContentSize(NSSize(width: 700, height: 560))
        window.contentMinSize = NSSize(width: 640, height: 500)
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
