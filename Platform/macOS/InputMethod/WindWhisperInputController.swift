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
        hideInputModeIndicator()
        inputClient = nil
        logger.debug("Input session deactivated")
    }

    override func inputControllerWillClose() {
        finishComposition()
        ContextModelManager.shared.cancelComposition()
        dismissPredictions()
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
            dismissPredictions()
            session?.noteHostText("")
            return false
        }
        guard let session else {
            logger.debug("Key passed through because no input session is available")
            return false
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
                contextReader.recordCommittedText(committed)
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
            apply(snapshot, to: client)
            if let previousASCIIMode,
                let indicatorState = InputModeIndicatorTransition.state(
                    before: previousASCIIMode,
                    after: snapshot.status.isASCIIMode
                )
            {
                AppInputModeCoordinator.shared.recordModeChange(
                    bundleIdentifier: client.bundleIdentifier(),
                    isASCIIMode: snapshot.status.isASCIIMode,
                    rememberLastMode: FengYuSettingsStore.shared.snapshot.rememberAppInputMode
                )
                presentInputModeIndicator(indicatorState, client: client)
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
        guard let session else {
            ensureSession()
            return
        }
        do {
            try FengYuSettingsStore.shared.snapshot.apply(to: session)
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
                contextReader.recordCommittedText(committed)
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
        clientWindowLevel: CGWindowLevel
    ) {
        let updateToken = candidateWindowUpdateGate.beginUpdate()
        runOnMainActor { [weak self] in
            guard let self, self.candidateWindowUpdateGate.isCurrent(updateToken) else {
                return
            }
            self.candidateWindow.update(
                menu: menu,
                anchorRect: anchorRect,
                clientWindowLevel: clientWindowLevel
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
            ContextModelManager.shared.cancelComposition()
            return snapshot
        }
        dismissPredictions(keepingWindowIfComposing: true)

        let settings = FengYuSettingsStore.shared.snapshot
        guard settings.contextRecommendationEnabled || settings.contextSentenceCompositionEnabled else {
            return snapshot
        }

        let info = session.compositionContextInfo()
        guard !info.isSpecialMode, !info.candidates.isEmpty else {
            return snapshot
        }
        let skipRerankForCustom = (info.schema == .flypy && info.firstCandidateIsCustom)

        let contextSnap = contextReader.readContext(from: client, readRight: false)
        guard !contextSnap.isSecureOrRestricted else {
            return snapshot
        }

        var workingSnapshot = snapshot
        if settings.contextRecommendationEnabled, !skipRerankForCustom, info.candidates.count >= 2 {
            let syllables = info.pinyinUnits.map(\.syllable)
            if let result = ContextModelManager.shared.rerankIfLoaded(
                context: contextSnap.left,
                syllables: syllables,
                candidates: info.candidates,
                isTraditional: info.isTraditional
            ) {
                var changed = false
                if result.promoted {
                    changed = session.applyContextualRecommendation(
                        text: result.topCandidate,
                        insertIfMissing: false,
                        expectedGeneration: info.queryGeneration
                    )
                } else if result.isRecommended {
                    changed = session.markTopCandidateRecommended(
                        expectedGeneration: info.queryGeneration
                    )
                }
                if changed, let updated = try? session.readSnapshot() {
                    workingSnapshot = updated
                }
            }
        }

        if settings.contextSentenceCompositionEnabled,
           (info.schema == .fullPinyin || info.schema == .flypyPhonetic),
           info.pinyinUnits.count >= 3
        {
            let expectedGeneration = info.queryGeneration
            ContextModelManager.shared.scheduleComposition(
                context: contextSnap.left,
                units: info.pinyinUnits,
                isTraditional: info.isTraditional,
                generation: expectedGeneration
            ) { [weak self] results in
                guard let best = results?.first, !best.text.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self, let activeSession = self.session, let activeClient = self.inputClient else {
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
        }

        return workingSnapshot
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

    private func triggerNextWordPrediction(client: IMKTextInput) {
        let contextSnap = contextReader.readContext(from: client, readRight: true)
        guard !contextSnap.isSecureOrRestricted,
              !contextSnap.left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }
        predictionGeneration &+= 1
        let expectedGeneration = predictionGeneration
        let settings = FengYuSettingsStore.shared.snapshot
        ContextModelManager.shared.scheduleNextWords(
            left: contextSnap.left,
            right: contextSnap.right,
            isTraditional: !settings.usesSimplifiedChinese,
            usesASCIIPunctuation: settings.usesASCIIPunctuation,
            generation: expectedGeneration
        ) { [weak self] words in
            DispatchQueue.main.async {
                guard let self,
                      self.predictionGeneration == expectedGeneration,
                      !self.hasMarkedText,
                      let activeClient = self.inputClient,
                      !words.isEmpty
                else {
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
        contextReader.recordCommittedText(chosen)
        if FengYuSettingsStore.shared.snapshot.contextNextWordPredictionEnabled {
            triggerNextWordPrediction(client: client)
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
