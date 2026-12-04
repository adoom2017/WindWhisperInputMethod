@preconcurrency import AppKit

enum FengYuDiagnostics {
    static func render(
        settings: FengYuSettingsSnapshot,
        runtime: NativeRuntimeDiagnosticStatus,
        bundle: Bundle = .main
    ) -> String {
        let bundleIdentifier = bundle.bundleIdentifier ?? InputSourceMetadata.bundleIdentifier
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "unknown"
        return """
        风语脱敏诊断
        productVersion=\(version)
        bundleIdentifier=\(bundleIdentifier)
        executableArchitecture=\(executableArchitecture)
        macOS=\(ProcessInfo.processInfo.operatingSystemVersionString)
        engineReady=\(runtime.isReady)
        engineVersion=\(runtime.version)
        selectedSchema=\(settings.schema.rawValue)
        fullWidth=\(settings.usesFullWidth)
        asciiPunctuation=\(settings.usesASCIIPunctuation)
        autoPairPunctuation=\(settings.autoPairPunctuation)
        punctuationConversions=\(settings.punctuationConversions.map(\.rawValue).sorted().joined(separator: ","))
        simplifiedChinese=\(settings.usesSimplifiedChinese)
        rememberAppInputMode=\(settings.rememberAppInputMode)
        candidateOrientation=\(settings.candidateOrientation.rawValue)
        colorScheme=\(settings.colorScheme.rawValue)
        candidateLayoutDensity=\(settings.candidateLayoutDensity.rawValue)
        candidateCornerRadius=\(settings.candidateCornerRadius)
        candidatePadding=\(settings.candidatePadding)
        customChineseFontConfigured=\(!settings.chineseFontName.isEmpty)
        customEnglishFontConfigured=\(!settings.englishFontName.isEmpty)
        userDataDirectory=\(runtime.userDataDirectoryExists ? "present" : "missing")
        logDirectory=\(runtime.logDirectoryExists ? "present" : "missing")
        startupErrorPresent=\(runtime.lastError != nil)
        inputContentIncluded=false
        """
    }

    private static var executableArchitecture: String {
        #if arch(arm64)
            "arm64"
        #elseif arch(x86_64)
            "x86_64"
        #else
            "unknown"
        #endif
    }
}

@MainActor
final class FengYuSettingsMenuController: NSObject, NSMenuDelegate {
    static let shared = FengYuSettingsMenuController()

    let menu = NSMenu(title: "风语")
    private let store: FengYuSettingsStore
    private let appModeCoordinator: AppInputModeCoordinator
    private var isApplyingCustomWords = false
    private var customWordsEditor: CustomWordsEditorWindowController?
    private var preferencesWindow: FengYuPreferencesWindowController?

    init(
        store: FengYuSettingsStore = .shared,
        appModeCoordinator: AppInputModeCoordinator = .shared
    ) {
        self.store = store
        self.appModeCoordinator = appModeCoordinator
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        rebuildMenu()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        let settings = store.snapshot
        menu.removeAllItems()

        let status = NSMenuItem(title: "当前：\(settings.schema.displayName)", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        addSelectionGroup(
            title: "输入方案",
            values: FengYuSchema.allCases,
            selected: settings.schema,
            title: \.displayName,
            action: schemaAction(for:)
        )

        menu.addItem(.separator())

        let fullWidth = actionItem(
            title: "全角字符",
            action: #selector(WindWhisperInputController.fengYuToggleFullWidthCommand(_:)),
            state: settings.usesFullWidth
        )
        menu.addItem(fullWidth)

        menu.addItem(actionItem(
            title: "英文标点",
            action: #selector(WindWhisperInputController.fengYuToggleASCIIPunctuationCommand(_:)),
            state: settings.usesASCIIPunctuation
        ))

        menu.addItem(actionItem(
            title: "成对符号自动补全",
            action: #selector(WindWhisperInputController.fengYuToggleAutoPairPunctuationCommand(_:)),
            state: settings.autoPairPunctuation
        ))

        let punctuationHeading = NSMenuItem(title: "中文标点", action: nil, keyEquivalent: "")
        punctuationHeading.isEnabled = false
        menu.addItem(punctuationHeading)
        for conversion in PunctuationConversion.allCases {
            let item = actionItem(
                title: conversion.displayName,
                action: punctuationAction(for: conversion),
                state: settings.punctuationConversions.contains(conversion)
            )
            item.indentationLevel = 1
            menu.addItem(item)
        }

        let simplified = actionItem(
            title: "简体中文",
            action: #selector(WindWhisperInputController.fengYuToggleSimplifiedChineseCommand(_:)),
            state: settings.usesSimplifiedChinese
        )
        menu.addItem(simplified)

        menu.addItem(.separator())
        menu.addItem(actionItem(
            title: "按应用记忆上次中英状态",
            action: #selector(WindWhisperInputController.fengYuToggleRememberAppInputModeCommand(_:)),
            state: settings.rememberAppInputMode
        ))
        if let activeBundleID = appModeCoordinator.activeAppBundleIdentifier {
            let appLabel = appModeCoordinator.activeAppDisplayName ?? activeBundleID
            let activeRule = appModeCoordinator.effectiveRule(for: activeBundleID)
            let appHeading = NSMenuItem(title: "当前应用：\(appLabel)", action: nil, keyEquivalent: "")
            appHeading.isEnabled = false
            menu.addItem(appHeading)

            let chineseRuleItem = actionItem(
                title: "当前应用默认中文",
                action: #selector(WindWhisperInputController.fengYuSetCurrentAppChineseRuleCommand(_:)),
                state: activeRule == .chinese
            )
            chineseRuleItem.indentationLevel = 1
            menu.addItem(chineseRuleItem)

            let englishRuleItem = actionItem(
                title: "当前应用默认英文",
                action: #selector(WindWhisperInputController.fengYuSetCurrentAppEnglishRuleCommand(_:)),
                state: activeRule == .english
            )
            englishRuleItem.indentationLevel = 1
            menu.addItem(englishRuleItem)

            let clearRuleItem = actionItem(
                title: "清除当前应用规则",
                action: #selector(WindWhisperInputController.fengYuClearCurrentAppRuleCommand(_:))
            )
            clearRuleItem.indentationLevel = 1
            menu.addItem(clearRuleItem)
        }

        menu.addItem(.separator())
        addSelectionGroup(
            title: "候选排列",
            values: CandidateOrientation.allCases,
            selected: settings.candidateOrientation,
            title: \.displayName,
            action: orientationAction(for:)
        )

        menu.addItem(.separator())
        addSelectionGroup(
            title: "候选主题",
            values: CandidateColorScheme.allCases,
            selected: settings.colorScheme,
            title: \.displayName,
            action: colorSchemeAction(for:)
        )

        menu.addItem(.separator())
        menu.addItem(actionItem(
            title: "外观与排版设置…",
            action: #selector(WindWhisperInputController.fengYuOpenAppearancePreferencesCommand(_:))
        ))
        menu.addItem(actionItem(
            title: "管理应用切换规则…",
            action: #selector(WindWhisperInputController.fengYuOpenAppRulesPreferencesCommand(_:))
        ))
        menu.addItem(actionItem(
            title: "管理自定义词组…",
            action: #selector(WindWhisperInputController.fengYuManageCustomWordsCommand(_:))
        ))
        menu.addItem(actionItem(
            title: "打开用户目录",
            action: #selector(WindWhisperInputController.fengYuOpenUserDirectoryCommand(_:))
        ))
        menu.addItem(actionItem(
            title: "查看脱敏诊断…",
            action: #selector(WindWhisperInputController.fengYuShowDiagnosticsCommand(_:))
        ))
        menu.addItem(.separator())
        menu.addItem(actionItem(
            title: "恢复默认设置…",
            action: #selector(WindWhisperInputController.fengYuResetSettingsCommand(_:))
        ))
    }

    private func actionItem(
        title: String,
        action: Selector,
        state: Bool = false
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        // InputMethodKit routes command menu selectors through the active
        // IMKInputController and passes a command dictionary as the sender.
        item.target = nil
        item.state = state ? .on : .off
        return item
    }

    private func addSelectionGroup<Value: Equatable>(
        title: String,
        values: [Value],
        selected: Value,
        title titleKeyPath: KeyPath<Value, String>,
        action: (Value) -> Selector
    ) {
        let heading = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)

        for value in values {
            let item = actionItem(title: value[keyPath: titleKeyPath], action: action(value))
            item.indentationLevel = 1
            item.state = value == selected ? .on : .off
            menu.addItem(item)
        }
    }

    private func schemaAction(for schema: FengYuSchema) -> Selector {
        switch schema {
        case .flypy: #selector(WindWhisperInputController.fengYuSelectFlypySchemaCommand(_:))
        case .flypyPhonetic: #selector(WindWhisperInputController.fengYuSelectFlypyPhoneticSchemaCommand(_:))
        case .fullPinyin: #selector(WindWhisperInputController.fengYuSelectFullPinyinSchemaCommand(_:))
        }
    }

    private func punctuationAction(for conversion: PunctuationConversion) -> Selector {
        switch conversion {
        case .bracket: #selector(WindWhisperInputController.fengYuToggleBracketPunctuationCommand(_:))
        case .angle: #selector(WindWhisperInputController.fengYuToggleAnglePunctuationCommand(_:))
        case .backslash: #selector(WindWhisperInputController.fengYuToggleBackslashPunctuationCommand(_:))
        case .caret: #selector(WindWhisperInputController.fengYuToggleCaretPunctuationCommand(_:))
        case .underscore: #selector(WindWhisperInputController.fengYuToggleUnderscorePunctuationCommand(_:))
        case .yuan: #selector(WindWhisperInputController.fengYuToggleYuanPunctuationCommand(_:))
        }
    }

    private func orientationAction(for orientation: CandidateOrientation) -> Selector {
        switch orientation {
        case .horizontal: #selector(WindWhisperInputController.fengYuSelectHorizontalOrientationCommand(_:))
        case .vertical: #selector(WindWhisperInputController.fengYuSelectVerticalOrientationCommand(_:))
        }
    }

    private func colorSchemeAction(for colorScheme: CandidateColorScheme) -> Selector {
        switch colorScheme {
        case .system: #selector(WindWhisperInputController.fengYuSelectSystemColorSchemeCommand(_:))
        case .light: #selector(WindWhisperInputController.fengYuSelectLightColorSchemeCommand(_:))
        case .dark: #selector(WindWhisperInputController.fengYuSelectDarkColorSchemeCommand(_:))
        }
    }

    func selectSchema(_ schema: FengYuSchema) {
        store.update { $0.schema = schema }
        rebuildMenu()
    }

    func toggleFullWidth() {
        store.update { $0.usesFullWidth.toggle() }
        rebuildMenu()
    }

    func toggleASCIIPunctuation() {
        store.update { $0.usesASCIIPunctuation.toggle() }
        rebuildMenu()
    }

    func toggleAutoPairPunctuation() {
        store.update { $0.autoPairPunctuation.toggle() }
        rebuildMenu()
    }

    func toggleRememberAppInputMode() {
        store.update { $0.rememberAppInputMode.toggle() }
        rebuildMenu()
    }

    func setCurrentAppRule(
        _ action: AppInputModeRuleAction,
        fallbackBundleIdentifier: String? = nil
    ) {
        let candidateBundleID = fallbackBundleIdentifier ?? appModeCoordinator.activeAppBundleIdentifier
        guard let bundleID = candidateBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !bundleID.isEmpty
        else {
            return
        }
        do {
            try appModeCoordinator.setRule(action, for: bundleID)
            rebuildMenu()
        } catch {
            showMessage(
                title: "无法保存应用切换规则",
                message: "请确认用户目录可写后重试。\n\n\(error.localizedDescription)",
                style: .warning
            )
        }
    }

    func openPreferences(tab: FengYuPreferencesTab) {
        DispatchQueue.main.async { [weak self] in
            self?.presentPreferencesWindow(tab: tab)
        }
    }

    @MainActor
    private func presentPreferencesWindow(tab: FengYuPreferencesTab) {
        if let preferencesWindow, preferencesWindow.window?.isVisible == true {
            preferencesWindow.selectTab(tab)
            NSApp.activate(ignoringOtherApps: true)
            preferencesWindow.window?.makeKeyAndOrderFront(nil)
            return
        }

        let controller = FengYuPreferencesWindowController(
            initialTab: tab,
            settingsStore: store,
            appModeCoordinator: appModeCoordinator
        )
        controller.onWindowClosed = { [weak self, weak controller] in
            guard self?.preferencesWindow === controller else { return }
            self?.preferencesWindow = nil
        }
        preferencesWindow = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func togglePunctuationConversion(_ conversion: PunctuationConversion) {
        store.update {
            if $0.punctuationConversions.remove(conversion) == nil {
                $0.punctuationConversions.insert(conversion)
            }
        }
        rebuildMenu()
    }

    func toggleSimplifiedChinese() {
        store.update { $0.usesSimplifiedChinese.toggle() }
        rebuildMenu()
    }

    func selectOrientation(_ orientation: CandidateOrientation) {
        store.update { $0.candidateOrientation = orientation }
        rebuildMenu()
    }

    func selectColorScheme(_ colorScheme: CandidateColorScheme) {
        store.update { $0.colorScheme = colorScheme }
        rebuildMenu()
    }

    private func applyCustomWords() {
        guard !isApplyingCustomWords else {
            return
        }
        isApplyingCustomWords = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let errorMessage: String?
            do {
                try NativeRuntime.shared.refreshConfiguration()
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishApplyingCustomWords(errorMessage: errorMessage)
                }
            }
        }
    }

    func manageCustomWords() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.presentCustomWordsEditor()
            }
        }
    }

    private func presentCustomWordsEditor() {
        if let customWordsEditor, customWordsEditor.window?.isVisible == true {
            NSApp.activate(ignoringOtherApps: true)
            customWordsEditor.window?.makeKeyAndOrderFront(nil)
            return
        }

        do {
            let store = try CustomWordsStore.applicationDefaults()
            let document = try store.load()
            let editor = CustomWordsEditorWindowController(
                document: document,
                store: store
            ) { [weak self] in
                self?.applyCustomWords()
            }
            editor.onWindowClosed = { [weak self, weak editor] in
                guard self?.customWordsEditor === editor else { return }
                self?.customWordsEditor = nil
            }
            customWordsEditor = editor
            NSApp.activate(ignoringOtherApps: true)
            editor.showWindow(nil)
            editor.window?.makeKeyAndOrderFront(nil)
        } catch {
            showMessage(
                title: "无法读取自定义词组",
                message: "请检查 custom_words.tsv 的格式后重试。\n\n\(error.localizedDescription)",
                style: .warning
            )
        }
    }

    private func finishApplyingCustomWords(errorMessage: String?) {
        isApplyingCustomWords = false
        if let errorMessage {
            showMessage(
                title: "自定义词组已保存，但未能应用",
                message: "请检查自定义词组内容后重新保存。\n\n\(errorMessage)",
                style: .warning
            )
        } else {
            NotificationCenter.default.post(name: .fengYuWillRefreshConfiguration, object: self)
            NotificationCenter.default.post(name: .fengYuDidRefreshConfiguration, object: self)
            showMessage(title: "保存完成", message: "自定义词组已经生效。")
        }
    }

    func openUserDirectory() {
        do {
            let url = try InputServicePaths.applicationDefaults().userData
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            guard NSWorkspace.shared.open(url) else {
                showMessage(
                    title: "无法打开用户目录",
                    message: "Finder 没有接受打开目录的请求。请稍后重试。",
                    style: .warning
                )
                return
            }
        } catch {
            showMessage(
                title: "无法打开用户目录",
                message: "请确认当前用户目录可写。\n\n\(error.localizedDescription)",
                style: .warning
            )
        }
    }

    func showDiagnostics() {
        let text = FengYuDiagnostics.render(
            settings: store.snapshot,
            runtime: NativeRuntime.shared.diagnosticStatus()
        )
        let alert = NSAlert()
        alert.messageText = "风语脱敏诊断"
        alert.informativeText = "诊断不包含已输入文字、候选内容或完整用户路径。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "完成")
        alert.addButton(withTitle: "复制")

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 240))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        let textView = NSTextView(frame: scrollView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = text
        scrollView.documentView = textView
        alert.accessoryView = scrollView

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    func resetSettings() {
        let alert = NSAlert()
        alert.messageText = "恢复风语默认设置？"
        alert.informativeText = "将恢复小鹤双拼、半角、简体、横排和跟随系统主题。用户词典与 .custom.yaml 文件不会被删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }
        store.reset()
        rebuildMenu()
    }

    private func showMessage(
        title: String,
        message: String,
        style: NSAlert.Style = .informational
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
