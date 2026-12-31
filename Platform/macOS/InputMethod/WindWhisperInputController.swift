import AppKit
import InputMethodKit
import OSLog

final class WindWhisperInputController: IMKInputController, @unchecked Sendable {
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? InputSourceMetadata.bundleIdentifier,
        category: "InputController"
    )

    private weak var inputClient: IMKTextInput?
    private var session: InputSession?
    private var hasMarkedText = false
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private var didLogSessionError = false
    private var settingsObservers = [NSObjectProtocol]()
    private let candidateWindowUpdateGate = CandidateWindowUpdateGate()
    private let contextReader = ContextReader()
    private var activePredictions = [String]()
    private var predictionHighlightIndex = -1
    private var predictionGeneration: UInt64 = 0
    private var activeTranslationItems = [TranslationChoice]()
    private var isTranslationLoading = false
    private var translationSourceLabel = ""
    private var translationHighlightIndex = 0
    private var translationGeneration: UInt64 = 0
    private var cachedCompositionContext: ContextSnapshot?
    private var lastContextQueryGeneration: UInt64?
    @MainActor private lazy var candidateWindow = CandidateWindowCoordinator { [weak self] action in
        self?.handleCandidateWindowAction(action)
    }
    @MainActor private lazy var inputModeIndicator = InputModeIndicatorCoordinator()

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        self.inputClient = inputClient as? IMKTextInput
        super.init(server: server, delegate: delegate, client: inputClient)
        observeSettings()
        ensureSession()
    }

    deinit {
        removeSettingsObservers()
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(
            NSEvent.EventTypeMask.keyDown.rawValue
                | NSEvent.EventTypeMask.flagsChanged.rawValue
        )
    }

    override func menu() -> NSMenu! {
        nonisolated(unsafe) var result: NSMenu?
        MainActor.assumeIsolated {
            let controller = FengYuSettingsMenuController.shared
            controller.menuNeedsUpdate(controller.menu)
            bindMenuTargets(in: controller.menu)
            result = controller.menu
        }
        return result
    }

    @MainActor
    private func bindMenuTargets(in menu: NSMenu) {
        for item in menu.items {
            if let submenu = item.submenu {
                bindMenuTargets(in: submenu)
            } else if item.action != nil {
                // A nil target relies on TextInputMenuAgent's responder chain,
                // which does not include this out-of-process input controller
                // on current macOS releases. Bind every leaf command to the
                // active controller; doCommand remains the XPC fallback path.
                item.target = self
            }
        }
    }

    override func doCommand(
        by selector: Selector!,
        command infoDictionary: [AnyHashable: Any]!
    ) {
        guard let selector else {
            return
        }
        logger.notice("Received input menu command: \(NSStringFromSelector(selector), privacy: .public)")

        let handled = MainActor.assumeIsolated {
            switch selector {
            case #selector(fengYuOpenPreferencesCommand(_:)):
                FengYuSettingsMenuController.shared.openPreferences(tab: .input)
            case #selector(fengYuManageCustomWordsCommand(_:)):
                FengYuSettingsMenuController.shared.manageCustomWords()
            case #selector(fengYuOpenUserDirectoryCommand(_:)):
                FengYuSettingsMenuController.shared.openUserDirectory()
            case #selector(fengYuShowDiagnosticsCommand(_:)):
                FengYuSettingsMenuController.shared.showDiagnostics()
            case #selector(fengYuResetSettingsCommand(_:)):
                FengYuSettingsMenuController.shared.resetSettings()
            default:
                return false
            }
            return true
        }
        if !handled {
            super.doCommand(by: selector, command: infoDictionary)
        }
    }

    override func activateServer(_ sender: Any!) {
        inputClient = sender as? IMKTextInput
        lastModifierFlags = Self.currentCapsLockFlags()
        ensureSession()
        session?.noteHostText("")
        contextReader.resetFallbackContext()
        dismissPredictions()
        dismissTranslationPicker()
        applyAppInputModeOnActivation(client: inputClient)
        logger.debug("Input session activated")
    }

    override func deactivateServer(_ sender: Any!) {
        if let sender = sender as? IMKTextInput {
            inputClient = sender
        }
        finishComposition()
        session?.noteHostText("")
        contextReader.resetFallbackContext()
        ContextModelManager.shared.cancelComposition()
        dismissPredictions()
        dismissTranslationPicker()
        hideInputModeIndicator()
        inputClient = nil
        logger.debug("Input session deactivated")
    }

    override func inputControllerWillClose() {
        finishComposition()
        ContextModelManager.shared.cancelComposition()
        dismissPredictions()
        dismissTranslationPicker()
        hideCandidateWindow()
        hideInputModeIndicator()
        removeSettingsObservers()
        session = nil
        inputClient = nil
        super.inputControllerWillClose()
    }

    override func commitComposition(_ sender: Any!) {
        if let sender = sender as? IMKTextInput {
            inputClient = sender
        }
        finishComposition()
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event else {
            return false
        }
        if let senderClient = sender as? IMKTextInput {
            inputClient = senderClient
        }
        guard let client = inputClient else {
            logger.debug("Key passed through because no IMK text client is available")
            return false
        }
        ensureSession()

        if event.type == .flagsChanged {
            return handleModifierFlagsChanged(event, session: session, client: client)
        }
        guard let mappedKey = KeyMapper.map(event) else {
            dismissTranslationPicker()
            dismissPredictions()
            session?.noteHostText("")
            return false
        }
        guard let session else {
            logger.debug("Key passed through because no input session is available")
            return false
        }
        if isTranslationLoading, hasMarkedText {
            if mappedKey.keyCode == 0xFF1B || mappedKey.keyCode == 0xFF08 {
                dismissTranslationPicker()
                if let snapshot = try? session.readSnapshot() {
                    updateCandidateWindow(snapshot: snapshot, client: client)
                }
                return true
            }
            dismissTranslationPicker()
        }
        if !activeTranslationItems.isEmpty, hasMarkedText {
            if handleTranslationPickerKeyDown(mappedKey, event: event, session: session, client: client) {
                return true
            }
        }
        if hasMarkedText,
           FengYuSettingsStore.shared.snapshot.candidateTranslationEnabled,
           mappedKey.keyCode == 0xFF0D,
           (mappedKey.modifierMask & KeyMapper.ModifierMask.control) != 0,
           (mappedKey.modifierMask & KeyMapper.ModifierMask.option) == 0
        {
            if handleCandidateTranslationTrigger(session: session, client: client) {
                return true
            }
        }
        if !activePredictions.isEmpty, !hasMarkedText {
            if handlePredictionKeyDown(mappedKey, event: event, client: client) {
                return true
            }
        }
        let wasComposing = hasMarkedText
        let previousASCIIMode = session.option("ascii_mode")
        guard session.process(keyCode: mappedKey.keyCode, modifierMask: mappedKey.modifierMask) else {
            if !wasComposing {
                contextReader.resetFallbackContext()
            }
            Self.notePassThroughKey(mappedKey, in: session)
            return false
        }

        do {
            var snapshot = try session.readSnapshot()
            let shouldPredict = Self.isCandidateCommitKey(
                keyCode: mappedKey.keyCode,
                modifierMask: mappedKey.modifierMask,
                wasComposing: wasComposing,
                snapshot: snapshot
            )
            snapshot = applyContextModelsIfComposing(snapshot, session: session, client: client)
            apply(snapshot, to: client)
            if shouldPredict, let committed = snapshot.commitText, !committed.isEmpty {
                if !ContextReader.isRestrictedClient(bundleIdentifier: client.bundleIdentifier()) {
                    contextReader.recordCommittedText(committed)
                }
                if FengYuSettingsStore.shared.snapshot.contextNextWordPredictionEnabled {
                    triggerNextWordPrediction(client: client)
                }
            }
            if let previousASCIIMode,
                let indicatorState = InputModeIndicatorTransition.state(
                    before: previousASCIIMode,
                    after: snapshot.status.isASCIIMode
                )
            {
                dismissPredictions()
                AppInputModeCoordinator.shared.recordModeChange(
                    bundleIdentifier: client.bundleIdentifier(),
                    isASCIIMode: snapshot.status.isASCIIMode,
                    rememberLastMode: FengYuSettingsStore.shared.snapshot.rememberAppInputMode
                )
                presentInputModeIndicator(indicatorState, client: client)
            }
        } catch {
            logger.error("Unable to update composition: \(error.localizedDescription, privacy: .public)")
            session.clearComposition()
            ContextModelManager.shared.cancelComposition()
            dismissPredictions()
            hasMarkedText = ClientUpdater.clearMarkedText(in: client)
            hideCandidateWindow()
        }
        return true
    }

    static func notePassThroughKey(_ mappedKey: MappedKey, in session: InputSession) {
        let nonShiftModifiers = KeyMapper.ModifierMask.control | KeyMapper.ModifierMask.option
        if mappedKey.modifierMask & nonShiftModifiers == 0,
            mappedKey.keyCode >= 0x20,
            mappedKey.keyCode <= 0x7E,
            let scalar = UnicodeScalar(UInt32(mappedKey.keyCode))
        {
            session.noteHostText(String(scalar))
        } else {
            session.noteHostText("")
        }
    }

    private func handleModifierFlagsChanged(
        _ event: NSEvent,
        session: InputSession?,
        client: IMKTextInput
    ) -> Bool {
        let modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let changes = lastModifierFlags.symmetricDifference(modifierFlags)
        lastModifierFlags = modifierFlags
        guard changes.isEmpty == false else {
            return true
        }
        guard let mappedKey = KeyMapper.mapModifierChange(
            keyCode: event.keyCode,
            modifierFlags: modifierFlags,
            changedFlags: changes
        ), let session else {
            return false
        }

        let previousASCIIMode = session.option("ascii_mode")
        let handled = session.process(
            keyCode: mappedKey.keyCode,
            modifierMask: mappedKey.modifierMask
        )
        do {
            let snapshot = try session.readSnapshot()
            if snapshot.composition == nil {
                dismissTranslationPicker()
                ContextModelManager.shared.cancelRerank()
                ContextModelManager.shared.cancelComposition()
                cachedCompositionContext = nil
                lastContextQueryGeneration = nil
            }
            apply(snapshot, to: client)
            if let previousASCIIMode,
                let indicatorState = InputModeIndicatorTransition.state(
                    before: previousASCIIMode,
                    after: snapshot.status.isASCIIMode
                )
            {
                dismissTranslationPicker()
                dismissPredictions()
                AppInputModeCoordinator.shared.recordModeChange(
                    bundleIdentifier: client.bundleIdentifier(),
                    isASCIIMode: snapshot.status.isASCIIMode,
                    rememberLastMode: FengYuSettingsStore.shared.snapshot.rememberAppInputMode
                )
                presentInputModeIndicator(indicatorState, client: client)
            } else if snapshot.status.isASCIIMode {
                dismissPredictions()
            }
        } catch {
            logger.error("Unable to refresh modifier state: \(error.localizedDescription, privacy: .public)")
        }
        return handled
    }

    private static func currentCapsLockFlags() -> NSEvent.ModifierFlags {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
            ? .capsLock
            : []
    }

    private func ensureSession() {
        guard session == nil else {
            return
        }
        do {
            session = try NativeRuntime.shared.makeSession()
            didLogSessionError = false
        } catch {
            if !didLogSessionError {
                logger.error("Unable to create input session: \(error.localizedDescription, privacy: .public)")
                didLogSessionError = true
            }
        }
    }

    private func observeSettings() {
        let center = NotificationCenter.default
        settingsObservers = [
            center.addObserver(
                forName: .fengYuSettingsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.applyChangedSettings()
            },
            center.addObserver(
                forName: .fengYuWillRefreshConfiguration,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.prepareForConfigurationRefresh()
            },
            center.addObserver(
                forName: .fengYuDidRefreshConfiguration,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.ensureSession()
                self?.applyAppInputModeOnActivation(client: self?.inputClient)
            },
            center.addObserver(
                forName: .fengYuAppRulesDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.applyUpdatedAppRuleForActiveClient()
            },
        ]
    }

    private func applyAppInputModeOnActivation(client: IMKTextInput?) {
        guard let client, let session else {
            return
        }
        guard !hasMarkedText else {
            return
        }
        if let snapshot = try? session.readSnapshot(), snapshot.status.isComposing {
            return
        }
        let currentASCIIMode = session.option("ascii_mode") ?? false
        let rememberLastMode = FengYuSettingsStore.shared.snapshot.rememberAppInputMode
        let decision = AppInputModeCoordinator.shared.resolveActivation(
            bundleIdentifier: client.bundleIdentifier(),
            currentSessionASCIIMode: currentASCIIMode,
            rememberLastMode: rememberLastMode
        )
        if decision.shouldUpdateSession {
            _ = session.setOption("ascii_mode", enabled: decision.targetASCIIMode)
        }
        if let indicatorState = decision.indicatorState {
            presentInputModeIndicator(indicatorState, client: client)
        }
    }

    private func applyUpdatedAppRuleForActiveClient() {
        guard let client = inputClient, let session, !hasMarkedText else {
            return
        }
        if let snapshot = try? session.readSnapshot(), snapshot.status.isComposing {
            return
        }
        guard let bundleID = client.bundleIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines),
            !bundleID.isEmpty,
            let ruleMode = AppInputModeCoordinator.shared.effectiveRule(for: bundleID)
        else {
            return
        }
        let currentASCIIMode = session.option("ascii_mode") ?? false
        guard currentASCIIMode != ruleMode.isASCIIMode else {
            return
        }
        _ = session.setOption("ascii_mode", enabled: ruleMode.isASCIIMode)
        AppInputModeCoordinator.shared.recordModeChange(
            bundleIdentifier: bundleID,
            isASCIIMode: ruleMode.isASCIIMode,
            rememberLastMode: FengYuSettingsStore.shared.snapshot.rememberAppInputMode
        )
        presentInputModeIndicator(
            InputModeIndicatorState(isASCIIMode: ruleMode.isASCIIMode),
            client: client
        )
    }

    private func removeSettingsObservers() {
        let center = NotificationCenter.default
        settingsObservers.forEach(center.removeObserver)
        settingsObservers.removeAll()
    }

    private func applyChangedSettings() {
        finishComposition()
        let settings = FengYuSettingsStore.shared.snapshot
        ContextModelManager.shared.setEnabled(
            settings.contextRecommendationEnabled
                || settings.contextSentenceCompositionEnabled
                || settings.contextNextWordPredictionEnabled
        )
        NativeRuntime.shared.preloadTranslationGlossaryIfNeeded()
        guard let session else {
            ensureSession()
            return
        }
        do {
            try settings.apply(to: session)
            didLogSessionError = false
        } catch {
            logger.error("Unable to apply settings: \(error.localizedDescription, privacy: .public)")
            self.session = nil
        }
    }

    private func prepareForConfigurationRefresh() {
        finishComposition()
        hideCandidateWindow()
        hideInputModeIndicator()
        session = nil
    }

    private func finishComposition() {
        ContextModelManager.shared.cancelRerank()
        ContextModelManager.shared.cancelComposition()
        dismissTranslationPicker()
        dismissPredictions()
        cachedCompositionContext = nil
        lastContextQueryGeneration = nil
        hideCandidateWindow()
        guard let session, let client = inputClient else {
            hasMarkedText = false
            return
        }

        if session.commitComposition() {
            do {
                apply(try session.readSnapshot(), to: client)
                return
            } catch {
                logger.error("Unable to commit composition: \(error.localizedDescription, privacy: .public)")
            }
        }

        session.clearComposition()
        hasMarkedText = ClientUpdater.clearMarkedText(in: client)
    }

    private func apply(_ snapshot: InputSnapshot, to client: IMKTextInput) {
        hasMarkedText = ClientUpdater.apply(
            snapshot,
            to: client,
            hadMarkedText: hasMarkedText
        )
        updateCandidateWindow(snapshot: snapshot, client: client)
    }

    private func updateCandidateWindow(snapshot: InputSnapshot, client: IMKTextInput) {
        guard snapshot.composition != nil, !snapshot.menu.candidates.isEmpty else {
            hideCandidateWindow()
            return
        }

        guard let anchorRect = CandidateAnchorResolver.anchorRect(in: client) else {
            #if DEBUG
                logger.notice(
                    "Candidate panel suppressed: no usable anchor; candidates=\(snapshot.menu.candidates.count)"
                )
            #endif
            hideCandidateWindow()
            return
        }

        presentCandidateWindow(
            menu: snapshot.menu,
            anchorRect: anchorRect,
            clientWindowLevel: client.windowLevel()
        )
    }

    private func handleCandidateWindowAction(_ action: CandidateWindowAction) {
        guard let session, let client = inputClient else {
            hideCandidateWindow()
            return
        }

        let accepted: Bool
        if isTranslationLoading, hasMarkedText {
            dismissTranslationPicker()
            if let snapshot = try? session.readSnapshot() {
                updateCandidateWindow(snapshot: snapshot, client: client)
            }
            return
        }
        if !activeTranslationItems.isEmpty, hasMarkedText {
            switch action {
            case .selectCandidate(let index):
                commitTranslationChoice(at: index, session: session, client: client)
                return
            case .page:
                return
            }
        }
        if !activePredictions.isEmpty, !hasMarkedText {
            switch action {
            case .selectCandidate(let index):
                commitPrediction(at: index, client: client)
                return
            case .page:
                return
            }
        }
        switch action {
        case .selectCandidate(let index):
            accepted = session.selectCandidate(at: index)
        case .page(let up):
            accepted = session.process(keyCode: up ? 0xFF55 : 0xFF56)
        }
        guard accepted else {
            return
        }

        do {
            let snapshot = try session.readSnapshot()
            apply(snapshot, to: client)
            if case .selectCandidate = action,
               snapshot.composition == nil,
               !snapshot.status.isASCIIMode,
               let committed = snapshot.commitText,
               !committed.isEmpty
            {
                if !ContextReader.isRestrictedClient(bundleIdentifier: client.bundleIdentifier()) {
                    contextReader.recordCommittedText(committed)
                }
                if FengYuSettingsStore.shared.snapshot.contextNextWordPredictionEnabled {
                    triggerNextWordPrediction(client: client)
                }
            }
        } catch {
            logger.error("Unable to apply candidate selection: \(error.localizedDescription, privacy: .public)")
            session.clearComposition()
            hasMarkedText = ClientUpdater.clearMarkedText(in: client)
            hideCandidateWindow()
        }
    }

    private func presentCandidateWindow(
        menu: MenuSnapshot,
        anchorRect: NSRect,
        clientWindowLevel: CGWindowLevel,
        preedit: String? = nil
    ) {
        let updateToken = candidateWindowUpdateGate.beginUpdate()
        runOnMainActor { [weak self] in
            guard let self, self.candidateWindowUpdateGate.isCurrent(updateToken) else {
                return
            }
            self.candidateWindow.update(
                menu: menu,
                anchorRect: anchorRect,
                clientWindowLevel: clientWindowLevel,
                preedit: preedit
            )
        }
    }

    private func hideCandidateWindow() {
        let updateToken = candidateWindowUpdateGate.invalidate()
        runOnMainActor { [weak self] in
            guard let self, self.candidateWindowUpdateGate.isCurrent(updateToken) else {
                return
            }
            self.candidateWindow.hide()
        }
    }

    private func applyContextModelsIfComposing(
        _ snapshot: InputSnapshot,
        session: InputSession,
        client: IMKTextInput
    ) -> InputSnapshot {
        guard snapshot.composition != nil else {
            ContextModelManager.shared.cancelRerank()
            ContextModelManager.shared.cancelComposition()
            cachedCompositionContext = nil
            lastContextQueryGeneration = nil
            return snapshot
        }
        dismissPredictions(keepingWindowIfComposing: true)

        let settings = FengYuSettingsStore.shared.snapshot
        guard settings.contextRecommendationEnabled || settings.contextSentenceCompositionEnabled else {
            return snapshot
        }

        let info = session.compositionContextInfo()
        guard !info.isSpecialMode, !info.candidates.isEmpty else {
            ContextModelManager.shared.cancelRerank()
            ContextModelManager.shared.cancelComposition()
            return snapshot
        }
        // Navigation/paging keeps queryGeneration unchanged: do not re-infer or snap back to page 1.
        guard lastContextQueryGeneration != info.queryGeneration else {
            return snapshot
        }
        lastContextQueryGeneration = info.queryGeneration

        let contextSnap: ContextSnapshot
        if let cached = cachedCompositionContext {
            contextSnap = cached
        } else {
            contextSnap = contextReader.readContext(from: client, readRight: false)
            cachedCompositionContext = contextSnap
        }
        guard !contextSnap.isSecureOrRestricted else {
            ContextModelManager.shared.cancelRerank()
            ContextModelManager.shared.cancelComposition()
            return snapshot
        }

        let skipRerankForCustom = (info.schema == .flypy && info.firstCandidateIsCustom)
        let expectedGeneration = info.queryGeneration

        if settings.contextRecommendationEnabled, !skipRerankForCustom, info.candidates.count >= 2 {
            let syllables = info.pinyinUnits.map(\.syllable)
            ContextModelManager.shared.scheduleRerank(
                context: contextSnap.left,
                syllables: syllables,
                candidates: info.candidates,
                isTraditional: info.isTraditional
            ) { [weak self] result in
                guard let result else { return }
                DispatchQueue.main.async {
                    guard let self,
                          !self.isTranslationLoading,
                          self.activeTranslationItems.isEmpty,
                          self.hasMarkedText,
                          let activeSession = self.session,
                          let activeClient = self.inputClient
                    else {
                        return
                    }
                    let changed: Bool
                    if result.promoted {
                        changed = activeSession.applyContextualRecommendation(
                            text: result.topCandidate,
                            insertIfMissing: false,
                            expectedGeneration: expectedGeneration
                        )
                    } else if result.isRecommended {
                        changed = activeSession.markTopCandidateRecommended(
                            expectedGeneration: expectedGeneration
                        )
                    } else {
                        changed = false
                    }
                    guard changed,
                          let updatedSnapshot = try? activeSession.readSnapshot(),
                          updatedSnapshot.composition != nil
                    else {
                        return
                    }
                    self.updateCandidateWindow(snapshot: updatedSnapshot, client: activeClient)
                }
            }
        } else {
            ContextModelManager.shared.cancelRerank()
        }

        if settings.contextSentenceCompositionEnabled,
           (info.schema == .fullPinyin || info.schema == .flypyPhonetic),
           info.pinyinUnits.count >= 3
        {
            ContextModelManager.shared.scheduleComposition(
                context: contextSnap.left,
                units: info.pinyinUnits,
                isTraditional: info.isTraditional
            ) { [weak self] results in
                guard let best = results?.first, !best.text.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self,
                          !self.isTranslationLoading,
                          self.activeTranslationItems.isEmpty,
                          self.hasMarkedText,
                          let activeSession = self.session,
                          let activeClient = self.inputClient
                    else {
                        return
                    }
                    let changed = activeSession.applyContextualRecommendation(
                        text: best.text,
                        insertIfMissing: true,
                        expectedGeneration: expectedGeneration
                    )
                    guard changed,
                          let updatedSnapshot = try? activeSession.readSnapshot(),
                          updatedSnapshot.composition != nil
                    else {
                        return
                    }
                    self.updateCandidateWindow(snapshot: updatedSnapshot, client: activeClient)
                }
            }
        } else {
            ContextModelManager.shared.cancelComposition()
        }

        return snapshot
    }

    private static func isCandidateCommitKey(
        keyCode: Int32,
        modifierMask: Int32,
        wasComposing: Bool,
        snapshot: InputSnapshot
    ) -> Bool {
        guard wasComposing,
              snapshot.composition == nil,
              !snapshot.status.isASCIIMode,
              keyCode != 0xFF0D, // Return commits raw English code
              keyCode != 0xFFE1  // Shift switch commits literal code
        else {
            return false
        }
        guard modifierMask & (KeyMapper.ModifierMask.control | KeyMapper.ModifierMask.option) == 0,
              let text = snapshot.commitText,
              !text.isEmpty
        else {
            return false
        }
        return text.unicodeScalars.contains { scalar in
            (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF)
                || (scalar.value >= 0x3400 && scalar.value <= 0x4DBF)
        }
    }

    private func triggerNextWordPrediction(client: IMKTextInput, hideOnEmpty: Bool = false) {
        let contextSnap = contextReader.readContext(from: client, readRight: true)
        guard !contextSnap.isSecureOrRestricted,
              !contextSnap.left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            if hideOnEmpty { hideCandidateWindow() }
            return
        }
        predictionGeneration &+= 1
        let expectedGeneration = predictionGeneration
        let settings = FengYuSettingsStore.shared.snapshot
        ContextModelManager.shared.scheduleNextWords(
            left: contextSnap.left,
            right: contextSnap.right,
            isTraditional: !settings.usesSimplifiedChinese,
            usesASCIIPunctuation: settings.usesASCIIPunctuation
        ) { [weak self] words in
            DispatchQueue.main.async {
                guard let self,
                      self.predictionGeneration == expectedGeneration,
                      !self.hasMarkedText,
                      let activeClient = self.inputClient
                else {
                    return
                }
                guard !words.isEmpty else {
                    if hideOnEmpty {
                        self.hideCandidateWindow()
                    }
                    return
                }
                self.activePredictions = words
                self.predictionHighlightIndex = -1
                self.presentPredictionsWindow(client: activeClient)
            }
        }
    }

    private func handlePredictionKeyDown(
        _ mappedKey: MappedKey,
        event: NSEvent,
        client: IMKTextInput
    ) -> Bool {
        if mappedKey.keyCode == 0xFF1B { // Escape
            dismissPredictions()
            return true
        }
        if mappedKey.modifierMask == 0 {
            switch mappedKey.keyCode {
            case 0xFF51, 0xFF52: // Left / Up
                predictionHighlightIndex = predictionHighlightIndex < 0
                    ? 0
                    : max(0, predictionHighlightIndex - 1)
                presentPredictionsWindow(client: client)
                return true
            case 0xFF53, 0xFF54: // Right / Down
                predictionHighlightIndex = predictionHighlightIndex < 0
                    ? 0
                    : min(activePredictions.count - 1, predictionHighlightIndex + 1)
                presentPredictionsWindow(client: client)
                return true
            case 0x20: // Space
                if activePredictions.indices.contains(predictionHighlightIndex) {
                    commitPrediction(at: predictionHighlightIndex, client: client)
                    return true
                }
                dismissPredictions()
                return false
            case 0x31...0x35: // 1...5 (exclude numpad)
                let index = Int(mappedKey.keyCode - 0x31)
                if !event.modifierFlags.contains(.numericPad),
                   activePredictions.indices.contains(index)
                {
                    commitPrediction(at: index, client: client)
                    return true
                }
            default:
                break
            }
        }
        dismissPredictions()
        return false
    }

    private func commitPrediction(at index: Int, client: IMKTextInput) {
        guard activePredictions.indices.contains(index) else {
            dismissPredictions()
            return
        }
        let chosen = activePredictions[index]
        activePredictions = []
        predictionHighlightIndex = -1
        client.insertText(chosen, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        session?.noteHostText(chosen)
        if !ContextReader.isRestrictedClient(bundleIdentifier: client.bundleIdentifier()) {
            contextReader.recordCommittedText(chosen)
        }
        if FengYuSettingsStore.shared.snapshot.contextNextWordPredictionEnabled {
            triggerNextWordPrediction(client: client, hideOnEmpty: true)
        } else {
            hideCandidateWindow()
        }
    }

    private func presentPredictionsWindow(client: IMKTextInput) {
        guard !activePredictions.isEmpty,
              let anchorRect = CandidateAnchorResolver.anchorRect(in: client)
        else {
            hideCandidateWindow()
            return
        }
        let menu = MenuSnapshot(
            pageSize: activePredictions.count,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: predictionHighlightIndex,
            candidates: activePredictions.map {
                CandidateSnapshot(text: $0, comment: nil, isRecommended: false)
            },
            hasMoreCandidates: false,
            queryGeneration: predictionGeneration,
            isPredictionMode: true
        )
        presentCandidateWindow(
            menu: menu,
            anchorRect: anchorRect,
            clientWindowLevel: client.windowLevel()
        )
    }

    private func dismissPredictions(keepingWindowIfComposing: Bool = false) {
        ContextModelManager.shared.cancelNextWords()
        let wasActive = !activePredictions.isEmpty
        activePredictions = []
        predictionHighlightIndex = -1
        predictionGeneration &+= 1
        if wasActive && !keepingWindowIfComposing && !hasMarkedText {
            hideCandidateWindow()
        }
    }

    private func handleCandidateTranslationTrigger(
        session: InputSession,
        client: IMKTextInput
    ) -> Bool {
        guard let target = session.highlightedCandidateForTranslation() else {
            return false
        }
        ContextModelManager.shared.cancelRerank()
        ContextModelManager.shared.cancelComposition()
        let settings = FengYuSettingsStore.shared.snapshot
        if settings.translationTargetLanguage == .en, !settings.preferOnlineTranslation {
            let offlineItems = session.lookupOfflineTranslations(for: target.sourceText)
            if offlineItems.count == 1 {
                commitTranslationText(offlineItems[0].text, session: session, client: client)
                return true
            }
            if offlineItems.count >= 2 {
                presentTranslationPicker(
                    items: offlineItems.map { TranslationChoice(text: $0.text, phonetic: $0.phonetic) },
                    sourceLabel: target.displayText,
                    client: client
                )
                return true
            }
        }

        let isRestricted = ContextReader.isRestrictedClient(bundleIdentifier: client.bundleIdentifier())
        let allowOnline = !isRestricted && settings.onlineTranslationProvider != .none
        let provider = settings.onlineTranslationProvider
        let endpoint = settings.activeOnlineTranslationEndpoint
        let modelName = settings.onlineTranslationModel
        let targetLang = settings.translationTargetLanguage
        let apiKey = allowOnline ? TranslationCredentialStore.readAPIKey() : ""

        translationGeneration &+= 1
        isTranslationLoading = true
        activeTranslationItems = []
        let expectedTransGen = translationGeneration
        let expectedSessionGen = target.generation
        let expectedSourceText = target.sourceText
        presentTranslationStatus(label: "翻译中：\(target.displayText)", client: client)

        Task {
            let choices = await TranslationService.shared.translateAsync(
                text: expectedSourceText,
                targetLanguage: targetLang,
                provider: provider,
                endpoint: endpoint,
                model: modelName,
                apiKey: apiKey,
                allowOnline: allowOnline
            )
            await MainActor.run { [weak self] in
                guard let self,
                      self.isTranslationLoading,
                      self.translationGeneration == expectedTransGen,
                      self.hasMarkedText,
                      let activeSession = self.session,
                      let activeClient = self.inputClient,
                      let currentTarget = activeSession.highlightedCandidateForTranslation(),
                      currentTarget.generation == expectedSessionGen,
                      currentTarget.sourceText == expectedSourceText
                else {
                    return
                }
                self.isTranslationLoading = false
                if choices.count == 1 {
                    self.commitTranslationText(choices[0].text, session: activeSession, client: activeClient)
                } else if choices.count >= 2 {
                    self.presentTranslationPicker(
                        items: choices,
                        sourceLabel: target.displayText,
                        client: activeClient
                    )
                } else if let snapshot = try? activeSession.readSnapshot() {
                    self.updateCandidateWindow(snapshot: snapshot, client: activeClient)
                }
            }
        }
        return true
    }

    private func handleTranslationPickerKeyDown(
        _ mappedKey: MappedKey,
        event: NSEvent,
        session: InputSession,
        client: IMKTextInput
    ) -> Bool {
        if mappedKey.keyCode == 0xFF1B || mappedKey.keyCode == 0xFF08 { // Esc / Backspace
            dismissTranslationPicker()
            if let snapshot = try? session.readSnapshot() {
                updateCandidateWindow(snapshot: snapshot, client: client)
            }
            return true
        }
        if mappedKey.modifierMask == 0 {
            switch mappedKey.keyCode {
            case 0xFF51, 0xFF52: // Left / Up
                translationHighlightIndex = max(0, translationHighlightIndex - 1)
                presentTranslationPicker(
                    items: activeTranslationItems,
                    sourceLabel: translationSourceLabel,
                    client: client
                )
                return true
            case 0xFF53, 0xFF54: // Right / Down
                translationHighlightIndex = min(
                    activeTranslationItems.count - 1,
                    translationHighlightIndex + 1
                )
                presentTranslationPicker(
                    items: activeTranslationItems,
                    sourceLabel: translationSourceLabel,
                    client: client
                )
                return true
            case 0x20, 0xFF0D: // Space / Return
                commitTranslationChoice(at: translationHighlightIndex, session: session, client: client)
                return true
            case 0x31...0x39:
                let idx = Int(mappedKey.keyCode - 0x31)
                if !event.modifierFlags.contains(.numericPad),
                   activeTranslationItems.indices.contains(idx)
                {
                    commitTranslationChoice(at: idx, session: session, client: client)
                    return true
                }
            default:
                break
            }
        }
        dismissTranslationPicker()
        return false
    }

    private func presentTranslationPicker(
        items: [TranslationChoice],
        sourceLabel: String,
        client: IMKTextInput
    ) {
        activeTranslationItems = Array(items.prefix(9))
        translationSourceLabel = sourceLabel
        if !activeTranslationItems.indices.contains(translationHighlightIndex) {
            translationHighlightIndex = 0
        }
        guard !activeTranslationItems.isEmpty,
              let anchorRect = CandidateAnchorResolver.anchorRect(in: client)
        else {
            dismissTranslationPicker()
            return
        }
        let showPhonetic = FengYuSettingsStore.shared.snapshot.showPhonetic
        let menu = MenuSnapshot(
            pageSize: activeTranslationItems.count,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: translationHighlightIndex,
            candidates: activeTranslationItems.map { choice in
                let comment = (showPhonetic && choice.phonetic?.isEmpty == false)
                    ? choice.phonetic.map { "/\($0)/" }
                    : nil
                return CandidateSnapshot(text: choice.text, comment: comment)
            },
            hasMoreCandidates: false,
            queryGeneration: translationGeneration
        )
        presentCandidateWindow(
            menu: menu,
            anchorRect: anchorRect,
            clientWindowLevel: client.windowLevel(),
            preedit: "翻译：\(sourceLabel)"
        )
    }

    private func presentTranslationStatus(label: String, client: IMKTextInput) {
        guard let anchorRect = CandidateAnchorResolver.anchorRect(in: client) else { return }
        let menu = MenuSnapshot(
            pageSize: 1,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: 0,
            candidates: [CandidateSnapshot(text: "翻译中…", comment: nil)]
        )
        presentCandidateWindow(
            menu: menu,
            anchorRect: anchorRect,
            clientWindowLevel: client.windowLevel(),
            preedit: label
        )
    }

    private func commitTranslationChoice(
        at index: Int,
        session: InputSession,
        client: IMKTextInput
    ) {
        guard activeTranslationItems.indices.contains(index) else {
            dismissTranslationPicker()
            return
        }
        commitTranslationText(activeTranslationItems[index].text, session: session, client: client)
    }

    private func commitTranslationText(
        _ translatedText: String,
        session: InputSession,
        client: IMKTextInput
    ) {
        dismissTranslationPicker()
        dismissPredictions(keepingWindowIfComposing: false)
        ContextModelManager.shared.cancelComposition()
        session.clearComposition()
        client.insertText(translatedText, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        hasMarkedText = false
        hideCandidateWindow()
        session.noteHostText("")
    }

    private func dismissTranslationPicker() {
        isTranslationLoading = false
        activeTranslationItems = []
        translationSourceLabel = ""
        translationHighlightIndex = 0
        translationGeneration &+= 1
    }

    private func presentInputModeIndicator(
        _ state: InputModeIndicatorState,
        client: IMKTextInput
    ) {
        guard let anchorRect = CandidateAnchorResolver.anchorRect(in: client) else {
            hideInputModeIndicator()
            return
        }
        let clientWindowLevel = client.windowLevel()
        runOnMainActor { [weak self] in
            self?.inputModeIndicator.show(
                state: state,
                anchorRect: anchorRect,
                clientWindowLevel: clientWindowLevel
            )
        }
    }

    private func hideInputModeIndicator() {
        runOnMainActor { [weak self] in
            self?.inputModeIndicator.hide()
        }
    }

    private func runOnMainActor(_ operation: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                operation()
            }
        } else {
            DispatchQueue.main.async {
                operation()
            }
        }
    }
}

final class CandidateWindowUpdateGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func beginUpdate() -> UInt64 {
        lock.lock()
        generation &+= 1
        let token = generation
        lock.unlock()
        return token
    }

    func invalidate() -> UInt64 {
        lock.lock()
        generation &+= 1
        let token = generation
        lock.unlock()
        return token
    }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token == generation
    }
}

@MainActor
extension WindWhisperInputController {
    @objc func fengYuOpenPreferencesCommand(_ command: Any) {
        FengYuSettingsMenuController.shared.openPreferences(tab: .input)
    }

    @objc func fengYuManageCustomWordsCommand(_ command: Any) {
        FengYuSettingsMenuController.shared.manageCustomWords()
    }

    @objc func fengYuOpenUserDirectoryCommand(_ command: Any) {
        FengYuSettingsMenuController.shared.openUserDirectory()
    }

    @objc func fengYuShowDiagnosticsCommand(_ command: Any) {
        FengYuSettingsMenuController.shared.showDiagnostics()
    }

    @objc func fengYuResetSettingsCommand(_ command: Any) {
        FengYuSettingsMenuController.shared.resetSettings()
    }
}

enum CandidateAnchorResolver {
    static func anchorRect(in client: IMKTextInput) -> NSRect? {
        var lineRect = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineRect)
        if isUsable(lineRect) {
            return lineRect
        }

        var ranges = [NSRange(location: NSNotFound, length: 0)]
        let selectedRange = client.selectedRange()
        if selectedRange.location != NSNotFound {
            ranges.append(selectedRange)
        }
        let markedRange = client.markedRange()
        if markedRange.location != NSNotFound {
            ranges.append(NSRange(location: NSMaxRange(markedRange), length: 0))
        }

        for range in ranges {
            var actualRange = NSRange(location: NSNotFound, length: 0)
            let rect = client.firstRect(forCharacterRange: range, actualRange: &actualRange)
            if isUsable(rect) {
                return rect
            }
        }
        return nil
    }

    private static func isUsable(_ rect: NSRect) -> Bool {
        guard !rect.isNull, !rect.isInfinite, rect.height > 0 else {
            return false
        }
        return [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite)
    }
}

enum ClientUpdater {
    @discardableResult
    static func apply(
        _ snapshot: InputSnapshot,
        to client: IMKTextInput,
        hadMarkedText: Bool
    ) -> Bool {
        var hasMarkedText = hadMarkedText
        if let commitText = snapshot.commitText, !commitText.isEmpty {
            client.insertText(commitText, replacementRange: replacementRange)
            hasMarkedText = false
            if snapshot.commitCursorBack > 0, snapshot.composition == nil {
                _ = rewindCaret(
                    by: snapshot.commitCursorBack,
                    committedText: commitText,
                    in: client
                )
            }
        }

        guard let composition = snapshot.composition else {
            if hasMarkedText {
                return clearMarkedText(in: client)
            }
            return false
        }

        let markedText = NSAttributedString(string: composition.text)
        let cursor = min(max(composition.cursorPosition, 0), markedText.length)
        client.setMarkedText(
            markedText,
            selectionRange: NSRange(location: cursor, length: 0),
            replacementRange: replacementRange
        )
        return true
    }

    @discardableResult
    static func rewindCaret(
        by utf16CodeUnits: Int,
        committedText: String,
        in client: IMKTextInput
    ) -> Bool {
        guard utf16CodeUnits > 0, utf16CodeUnits <= committedText.utf16.count else {
            return false
        }
        let selected = client.selectedRange()
        guard selected.location != NSNotFound,
            selected.length == 0,
            selected.location >= utf16CodeUnits,
            selected.location < Int.max / 2
        else {
            return false
        }
        let documentLength = client.length()
        if documentLength > 0, selected.location > documentLength {
            return false
        }
        let targetLocation = selected.location - utf16CodeUnits
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: targetLocation, length: 0)
        )
        return true
    }

    @discardableResult
    static func clearMarkedText(in client: IMKTextInput) -> Bool {
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: replacementRange
        )
        return false
    }

    private static let replacementRange = NSRange(location: NSNotFound, length: NSNotFound)
}
