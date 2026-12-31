import UIKit
import OSLog

private enum KeyboardPreferences {
    static var hapticIntensity: CGFloat {
        guard let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier),
              defaults.object(forKey: KeyboardSharedPreferences.hapticIntensityKey) != nil else {
            return CGFloat(KeyboardSharedPreferences.defaultHapticIntensity)
        }
        return CGFloat(KeyboardSharedPreferences.normalizedHapticIntensity(
            defaults.double(forKey: KeyboardSharedPreferences.hapticIntensityKey)
        ))
    }

    static var keySoundEnabled: Bool {
        KeyboardSharedPreferences.keySoundEnabled(
            in: UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)
        )
    }

    static var inlineComposition: Bool {
        guard let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier),
              defaults.object(forKey: KeyboardSharedPreferences.inlineCompositionKey) != nil else {
            return KeyboardSharedPreferences.defaultInlineComposition
        }
        return defaults.bool(forKey: KeyboardSharedPreferences.inlineCompositionKey)
    }

    static var inputPrediction: Bool {
        guard let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier),
              defaults.object(forKey: KeyboardSharedPreferences.inputPredictionKey) != nil else {
            return KeyboardSharedPreferences.defaultInputPrediction
        }
        return defaults.bool(forKey: KeyboardSharedPreferences.inputPredictionKey)
    }

    static var showDoublePinyinHints: Bool {
        guard let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier),
              defaults.object(forKey: KeyboardSharedPreferences.showDoublePinyinHintsKey) != nil else {
            return KeyboardSharedPreferences.defaultShowDoublePinyinHints
        }
        return defaults.bool(forKey: KeyboardSharedPreferences.showDoublePinyinHintsKey)
    }

    static var clipboardCapsuleEnabled: Bool {
        guard let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier),
              defaults.object(forKey: KeyboardSharedPreferences.clipboardCapsuleEnabledKey) != nil else {
            return KeyboardSharedPreferences.defaultClipboardCapsuleEnabled
        }
        return defaults.bool(forKey: KeyboardSharedPreferences.clipboardCapsuleEnabledKey)
    }

    static var autoPairPunctuation: Bool {
        guard let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier),
              defaults.object(forKey: KeyboardSharedPreferences.autoPairPunctuationKey) != nil else {
            return KeyboardSharedPreferences.defaultAutoPairPunctuation
        }
        return defaults.bool(forKey: KeyboardSharedPreferences.autoPairPunctuationKey)
    }

    static var selectedSchemaIdentifier: String {
        UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier)?
            .string(forKey: KeyboardSharedPreferences.schemaKey)
            ?? "flypyShape"
    }
}

private actor KeyboardInputRuntime {
    static let shared = KeyboardInputRuntime()

    private var service: InputService?
    private var loadedSchema: FengYuSchema?
    private var loadedUserData: URL?
    private var loadedCustomWords: URL?
    private var customWordsData: Data?
    private var predictions: InputPredictions?

    func loadPredictions() -> InputPredictions? {
        if let predictions { return predictions }
        guard let url = Bundle.main.url(forResource: "predict", withExtension: "txt") else { return nil }
        predictions = try? InputPredictions(contentsOf: url)
        return predictions
    }

    func makeSession(
        paths: InputServicePaths,
        schema: FengYuSchema
    ) throws -> (service: InputService, session: InputSession, reusedService: Bool) {
        let service: InputService
        let reusedService: Bool
        if let cachedService = self.service, loadedSchema == schema,
           loadedUserData == paths.userData,
           loadedCustomWords == paths.customWords {
            cachedService.reloadUserFrequency()
            service = cachedService
            reusedService = true
        } else {
            let loadedService = try InputService(
                paths: paths,
                enabledSchemas: [schema],
                candidateLimit: nil
            )
            self.service = loadedService
            loadedSchema = schema
            loadedUserData = paths.userData
            loadedCustomWords = paths.customWords
            customWordsData = nil
            service = loadedService
            reusedService = false
        }
        return (service, try service.makeSession(), reusedService)
    }

    func reloadCustomWordsIfChanged(for expectedService: InputService) throws -> Bool {
        guard loadedSchema == .flypy, let service, service === expectedService else { return false }
        guard let url = service.paths.customWords else { return false }
        let data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : Data()
        guard data != customWordsData else { return false }
        try service.reloadCustomWords()
        customWordsData = data
        return true
    }
}

final class KeyboardViewController: UIInputViewController, UICollectionViewDataSource,
    UICollectionViewDelegate, UICollectionViewDelegateFlowLayout {
    private enum LayoutMode {
        case letters
        case numbers
        case symbols
    }

    private enum SuggestionItem {
        case punctuation(String)
        case candidate(CandidateSnapshot)
        /// A likely next word after the last commit.
        case prediction(String)
        case status(String)
    }

    /// Brand colors from docs/DESIGN_SYSTEM.md. Keys keep the system keyboard
    /// look; the brand marks selected candidates, accents, and subtle hints.
    private enum KeyboardPalette {
        static func surface(dark: Bool) -> UIColor {
            dark ? rgb(0x252629) : rgb(0xFAFAF8)
        }

        static func border(dark: Bool) -> UIColor {
            dark ? rgb(0x3A3C40) : rgb(0xDEDED9)
        }

        static func primaryText(dark: Bool) -> UIColor {
            dark ? rgb(0xECEDEF) : rgb(0x1F2023)
        }

        static func highlightFill(dark: Bool) -> UIColor {
            dark ? rgb(0x33434D) : rgb(0xE4EDF1)
        }

        static func highlightText(dark: Bool) -> UIColor {
            dark ? rgb(0xE3EEF4) : rgb(0x163F55)
        }

        static func secondaryText(dark: Bool) -> UIColor {
            dark ? rgb(0x9A9DA3) : rgb(0x6E7076)
        }

        static func tertiaryText(dark: Bool) -> UIColor {
            dark ? rgb(0x7E8187) : rgb(0x85878D)
        }

        static func accent(dark: Bool) -> UIColor {
            dark ? rgb(0x86B6CF) : rgb(0x2F6B8A)
        }

        /// Low-contrast muted label color tuned for keycap backgrounds.
        static func keycapHintText(dark: Bool) -> UIColor {
            dark ? rgb(0xC2C5CB) : rgb(0x85878D)
        }

        private static func rgb(_ hex: UInt32) -> UIColor {
            UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }

    private final class SuggestionCell: UICollectionViewCell {
        static let reuseIdentifier = "SuggestionCell"
        #if CANDIDATE_UI_TEST
        static var creationCount = 0
        #endif
        let label = UILabel()

        override init(frame: CGRect) {
            super.init(frame: frame)
            #if CANDIDATE_UI_TEST
            Self.creationCount += 1
            #endif
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
                label.topAnchor.constraint(equalTo: contentView.topAnchor),
                label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    @MainActor
    private enum Metrics {
        static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
        static var horizontalInset: CGFloat { isPad ? 14 : 6 }
        static var suggestionToKeysSpacing: CGFloat { isPad ? 8 : 7 }
        static var keyRowSpacing: CGFloat { isPad ? 11 : 10.5 }
        static var keySpacing: CGFloat { isPad ? 10 : 6 }
        static var keyHeight: CGFloat { isPad ? 70 : 43 }
        static var utilityKeyHeight: CGFloat { isPad ? 70 : 43 }
        static var suggestionHeight: CGFloat { isPad ? 28 : 32 }
        static var clipboardCapsuleHeight: CGFloat { isPad ? 34 : 32 }
        static var clipboardCapsuleExtraHeight: CGFloat { clipboardCapsuleHeight + suggestionToKeysSpacing }
        static var keyCornerRadius: CGFloat { isPad ? 10 : 8 }
        static var contentHeight: CGFloat {
            guard isPad else { return 247 }
            return suggestionHeight + suggestionToKeysSpacing
                + keyHeight * 3 + utilityKeyHeight + keyRowSpacing * 3
        }
        static var inputViewHeight: CGFloat { contentHeight + (isPad ? 12 : 9) }
    }

    /// Gives the keyboard host a stable size before it lays out the extension's content.
    private final class SelfSizingInputView: UIInputView, UIInputViewAudioFeedback {
        var enableInputClicksWhenVisible: Bool { true }
        weak var keyboardRows: KeyboardRowsStack?
        var preferredHeight: CGFloat = Metrics.inputViewHeight

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
                  bounds.contains(point) else { return nil }
            if let rows = keyboardRows,
               let key = rows.hitTest(rows.convert(point, from: self), with: event) {
                return key
            }
            return super.hitTest(point, with: event)
        }


        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: preferredHeight)
        }

        override func sizeThatFits(_ size: CGSize) -> CGSize {
            let fittingWidth = size.width > 0 ? size.width : frame.width
            return CGSize(width: fittingWidth, height: preferredHeight)
        }

        override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
            let fittedSize = super.systemLayoutSizeFitting(targetSize)
            return CGSize(width: fittedSize.width, height: preferredHeight)
        }

        override func systemLayoutSizeFitting(
            _ targetSize: CGSize,
            withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
            verticalFittingPriority: UILayoutPriority
        ) -> CGSize {
            let fittedSize = super.systemLayoutSizeFitting(
                targetSize,
                withHorizontalFittingPriority: horizontalFittingPriority,
                verticalFittingPriority: verticalFittingPriority
            )
            return CGSize(width: fittedSize.width, height: preferredHeight)
        }

        init() {
            super.init(
                frame: CGRect(x: 0, y: 0, width: 0, height: Metrics.inputViewHeight),
                // The keyboard style asks UIKit to add the system keyboard
                // backdrop. That backdrop is hosted in a remote window and
                // can be snapshotted at its temporary full-screen height
                // during input-mode changes. The extension draws its own
                // content, so use the plain input-view path instead.
                inputViewStyle: .default
            )
            configureSelfSizing()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configureSelfSizing()
        }

        private func configureSelfSizing() {
            allowsSelfSizing = true
            setContentHuggingPriority(.required, for: .vertical)
            setContentCompressionResistancePriority(.required, for: .vertical)
        }
    }

    /// Routes gaps between keys to the nearest visible key, across nested rows.
    private final class KeyboardRowsStack: UIStackView {
        weak var touchSurface: UIView?

        private var touchBounds: CGRect {
            guard let touchSurface else { return bounds }
            let surfaceBounds = convert(touchSurface.bounds, from: touchSurface)
            let top = max(surfaceBounds.minY, -Metrics.suggestionToKeysSpacing)
            return CGRect(x: surfaceBounds.minX, y: top,
                          width: surfaceBounds.width, height: max(0, surfaceBounds.maxY - top))
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
                  touchBounds.contains(point) else { return nil }
            // Staggered-row padding belongs to that row, even when a key in
            // another row is closer diagonally. Ties go to the earlier row.
            let row = arrangedSubviews.filter { !$0.isHidden && $0.isUserInteractionEnabled }.min {
                let lhs = max($0.frame.minY - point.y, 0, point.y - $0.frame.maxY)
                let rhs = max($1.frame.minY - point.y, 0, point.y - $1.frame.maxY)
                return lhs < rhs
            }
            guard let row else { return nil }
            var buttons = [KeyboardButton]()
            func collect(_ view: UIView) {
                for child in view.subviews where !child.isHidden && child.alpha > 0.01 && child.isUserInteractionEnabled {
                    if let button = child as? KeyboardButton, button.isEnabled { buttons.append(button) }
                    collect(child)
                }
            }
            collect(row)

            func layoutFrame(_ button: KeyboardButton) -> CGRect {
                // Ignore the button's pressed transform when assigning regions.
                let rect = button.bounds.offsetBy(dx: button.center.x - button.bounds.midX,
                                                 dy: button.center.y - button.bounds.midY)
                return convert(rect, from: button.superview)
            }

            // Prefer actual bounds (including the language button inside Space).
            if let direct = buttons.reversed().first(where: { layoutFrame($0).contains(point) }) {
                return direct
            }
            var nearest: KeyboardButton?
            var nearestDistance = CGFloat.greatestFiniteMagnitude
            for button in buttons {
                guard !(button.superview is KeyboardButton) else { continue }
                let frame = layoutFrame(button)
                let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
                let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
                let distance = dx * dx + dy * dy
                if distance < nearestDistance {
                    nearest = button
                    nearestDistance = distance
                }
            }
            return nearest
        }
    }

    /// Provides native-style immediate pressed appearance while the controller
    /// handles haptics through the button's `.touchDown` control event, plus
    /// optional touch callbacks (spacebar trackpad / backspace swipe) and a
    /// corner hint label for Xiaohe double-pinyin keys.
    private final class KeyboardButton: UIButton {
        private var restingTransform = CGAffineTransform.identity
        private var hintLabel: UILabel?
        var keyIdentifier: String?
        var keySound: KeyboardKeySound = .input
        var alignsTitleForCornerHints = false {
            didSet {
                if alignsTitleForCornerHints != oldValue {
                    setNeedsLayout()
                }
            }
        }
        var onTouchesBegan: ((UITouch) -> Void)?
        var onTouchesMoved: ((UITouch) -> Void)?
        var onTouchesEnded: ((UITouch) -> Void)?
        var onTouchesCancelled: ((UITouch) -> Void)?

        var showsCornerHint: Bool {
            guard let hintLabel else { return false }
            return !hintLabel.isHidden && !(hintLabel.text?.isEmpty ?? true)
        }

        var cornerHintText: String? {
            showsCornerHint ? hintLabel?.text : nil
        }

        func setCornerHint(_ text: String?, color: UIColor, isPad: Bool) {
            guard let text, !text.isEmpty else {
                if hintLabel?.isHidden == false {
                    hintLabel?.isHidden = true
                    setNeedsLayout()
                }
                return
            }
            let label: UILabel
            if let existing = hintLabel {
                label = existing
            } else {
                let created = UILabel()
                created.isUserInteractionEnabled = false
                created.isAccessibilityElement = false
                created.textAlignment = .right
                created.numberOfLines = 1
                created.lineBreakMode = .byClipping
                created.adjustsFontSizeToFitWidth = true
                created.minimumScaleFactor = 0.62
                created.translatesAutoresizingMaskIntoConstraints = false
                addSubview(created)
                let topInset: CGFloat = isPad ? 4 : 2
                let sideInset: CGFloat = isPad ? 4 : 2
                let trailingInset: CGFloat = isPad ? -5 : -2.5
                NSLayoutConstraint.activate([
                    created.topAnchor.constraint(equalTo: topAnchor, constant: topInset),
                    created.leadingAnchor.constraint(equalTo: leadingAnchor, constant: sideInset),
                    created.trailingAnchor.constraint(equalTo: trailingAnchor, constant: trailingInset)
                ])
                hintLabel = created
                label = created
            }
            label.font = .systemFont(ofSize: isPad ? 11 : 8.5, weight: .regular)
            label.text = text
            label.textColor = color
            let wasHidden = label.isHidden
            label.isHidden = false
            if wasHidden { setNeedsLayout() }
        }

        func updateCornerHintColor(_ color: UIColor) {
            hintLabel?.textColor = color
        }

        func resetPressedAppearance() {
            setPressedAppearance(false)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if (showsCornerHint || alignsTitleForCornerHints), let titleLabel {
                let offset: CGFloat = bounds.height >= 60 ? 4.5 : 3.5
                titleLabel.frame.origin.y += offset
            }
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            var ancestor = superview
            while let view = ancestor {
                if let rows = view as? KeyboardRowsStack {
                    return rows.hitTest(rows.convert(point, from: self), with: event) === self
                }
                ancestor = view.superview
            }
            return bounds.insetBy(dx: -8, dy: -8).contains(point)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesBegan(touches, with: event)
            restingTransform = transform
            setPressedAppearance(true)
            if let touch = touches.first {
                onTouchesBegan?(touch)
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesMoved(touches, with: event)
            if let touch = touches.first {
                onTouchesMoved?(touch)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            // Deliver touch end before super triggers `.touchUpInside` so gesture
            // handlers can suppress normal tap actions cleanly.
            if let touch = touches.first {
                onTouchesEnded?(touch)
            }
            super.touchesEnded(touches, with: event)
            setPressedAppearance(false)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = touches.first {
                onTouchesCancelled?(touch)
            }
            super.touchesCancelled(touches, with: event)
            setPressedAppearance(false)
        }

        private func setPressedAppearance(_ pressed: Bool) {
            let changes = {
                self.transform = pressed ? self.restingTransform.scaledBy(x: 1.08, y: 1.08) : self.restingTransform
                self.layer.zPosition = pressed ? 10 : 0
            }
            if UIAccessibility.isReduceMotionEnabled {
                changes()
            } else {
                UIView.animate(
                    withDuration: pressed ? 0.06 : 0.1,
                    delay: 0,
                    options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut],
                    animations: changes
                )
            }
        }
    }

    private let logger = Logger(
        subsystem: "com.shendongchun.inputmethod.windwhisper.ios.keyboard",
        category: "Keyboard"
    )

    private var session: InputSession?
    private var service: InputService?
    private var startupErrorDescription: String?
    private var requestedSchemaIdentifier: String?
    private var requestedUserData: URL?
    private var requestedCustomWords: URL?
    private var layoutMode = LayoutMode.letters
    private var isShifted = false
    private var isCapsLocked = false
    private var lastShiftTapUptime: TimeInterval?
    private static let shiftDoubleTapInterval: TimeInterval = 0.8
    private var startupTask: Task<Void, Never>?
    private var hostPresentationVisible = false
    private var keyFeedbackGenerator: UIImpactFeedbackGenerator?
    private var selectionFeedbackGenerator: UISelectionFeedbackGenerator?
    private var backspaceRepeatTimer: Timer?
    private var backspaceHandledOnTouchDown = false
    private var spaceTrackpadState = SpacebarTrackpadStateMachine()
    private var spaceTrackpadConsumedTouch = false
    private var backspaceSwipeState = BackspaceSwipeStateMachine()
    private var backspaceSwipeConsumedTouch = false
    private var showDoublePinyinHintsPreference = KeyboardSharedPreferences.defaultShowDoublePinyinHints
    private var clipboardCapsuleEnabledPreference = KeyboardSharedPreferences.defaultClipboardCapsuleEnabled
    private var autoPairPunctuationPreference = KeyboardSharedPreferences.defaultAutoPairPunctuation
    private var activeSchema: FengYuSchema = .flypy
    /// In-memory only: tracks the last seen `UIPasteboard.general.changeCount`
    /// for this extension process so unchanged pasteboard content is never re-read.
    private static var processObservedPasteboardChangeCount: Int?
    private var clipboardStateMachine = ClipboardCapsuleStateMachine(
        autoDismissDuration: 14.0,
        initialObservedChangeCount: KeyboardViewController.processObservedPasteboardChangeCount
    )
    private var clipboardAutoDismissTimer: Timer?
    private var isClipboardCapsuleVisible = false
    private var rootStackHeightConstraint: NSLayoutConstraint?
    private var appliedDarkAppearance: Bool?
    private var customWordsRefreshTimer: Timer?
    private var isObservingDarwinSync = false
    private var hasActiveEngineComposition = false
    private var activeCompositionText = ""
    /// True while this keyboard edits the host, so the host's synchronous
    /// change callbacks are not mistaken for the user moving the caret.
    private var isEditingHost = false
    private var usesInlineComposition = KeyboardSharedPreferences.defaultInlineComposition
    /// The code currently shown as marked text in the host field.
    private var markedComposition = ""
    /// iOS merges a keyboard's proxy calls until the host has applied them,
    /// applying inserts first, then the last setMarkedText, then unmarkText.
    /// After a commit over marked code the keyboard therefore holds further
    /// writes until the host has settled (its echo, or a short timeout).
    private var isHostSettling = false
    private var hostSettleTimer: Timer?
    private var pendingCommit = ""
    private var pendingPreCommitCursorBack = 0
    private var pendingCommitCursorBack = 0
    /// Whether the host reports a commit back through textDidChange (UIKit) or
    /// not (Flutter, 闲鱼). Learned from a commit: an echo before the deadline
    /// (merged calls can delay it past settling) means it does.
    private var hostEchoesCommits: Bool?
    private var hostEchoDeadline: TimeInterval?
    private var pendingMarkedComposition: String?
    /// Native text fields echo our own commit ~50-70 ms later; that echo must
    /// not end the code typed after the commit. Hosts without the echo (Flutter)
    /// leave the window open, so a caret move within it is ignored once.
    private var ignoresHostEchoUntil: TimeInterval = 0

    private let rootStack = UIStackView()
    private let keyboardBackdrop = UIView()
    private let clipboardCapsuleContainer = UIView()
    private let clipboardCapsulePill = UIView()
    private let clipboardPasteButton = UIButton(type: .custom)
    private let clipboardIconView = UIImageView()
    private let clipboardBadgeLabel = UILabel()
    private let clipboardPreviewLabel = UILabel()
    private let clipboardDividerView = UIView()
    private let clipboardDismissButton = UIButton(type: .system)
    private let keyboardRowsStack = KeyboardRowsStack()
    private let suggestionBar = UIStackView()
    private let compositionLabel = UILabel()
    private let spaceTrackpadLabel = UILabel()
    private weak var spaceButton: KeyboardButton?
    private var letterKeyButtons = [KeyboardButton]()
    private let suggestionCollectionView: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 5
        layout.minimumInteritemSpacing = 5
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()
    private var suggestionItems = [SuggestionItem]()
    private var predictions: InputPredictions?
    private var learnedPredictions: LearnedPredictions?
    /// The committed text the shown predictions follow; selecting one extends it.
    private var predictionContext = ""
    /// The last commit, while nothing else has been typed after it.
    private var lastCommittedWord: String?
    private var candidateQueryGeneration: UInt64 = 0
    private var hasMoreCandidateItems = false
    private var highlightedCandidateIndex = 0
    private var candidateLoadScheduled = false
    private var cachedKeySoundEnabled = KeyboardSharedPreferences.defaultKeySoundEnabled
    private var cachedHapticIntensity = CGFloat(KeyboardSharedPreferences.defaultHapticIntensity)
    private let shiftButton = KeyboardButton(type: .system)
    private let modeButton = KeyboardButton(type: .system)
    private let asciiButton = KeyboardButton(type: .system)
    private static let functionKeyTag = 1

    private struct EngineConfiguration {
        let paths: InputServicePaths
        let schema: FengYuSchema
        let usesSharedStorage: Bool
    }

#if CANDIDATE_UI_TEST
    var testDocumentProxy: (any UITextDocumentProxy)?
    override var textDocumentProxy: any UITextDocumentProxy {
        testDocumentProxy ?? super.textDocumentProxy
    }
#endif

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        preferredContentSize = CGSize(width: 0, height: Metrics.inputViewHeight)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        preferredContentSize = CGSize(width: 0, height: Metrics.inputViewHeight)
    }

    override func loadView() {
        let inputView = SelfSizingInputView()
        view = inputView
        self.inputView = inputView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureKeyFeedback()
        inputView?.allowsSelfSizing = true
        inputView?.invalidateIntrinsicContentSize()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: KeyboardViewController, _) in
            controller.applyColors()
        }
        buildView()
        startEngine()
    }

    private var extraCapsuleHeight: CGFloat {
        isClipboardCapsuleVisible ? Metrics.clipboardCapsuleExtraHeight : 0
    }

    private var currentContentHeight: CGFloat {
        Metrics.contentHeight + extraCapsuleHeight
    }

    private var currentInputViewHeight: CGFloat {
        Metrics.inputViewHeight + extraCapsuleHeight
    }

    override func viewWillLayoutSubviews() {
        let width = view.bounds.width
        if width > 0 {
            preferredContentSize = CGSize(width: width, height: currentInputViewHeight)
        }
        super.viewWillLayoutSubviews()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        keyboardBackdrop.frame = CGRect(x: 0, y: rootStack.frame.minY,
                                        width: view.bounds.width,
                                        height: max(0, view.bounds.maxY - rootStack.frame.minY))
        updateHostPresentationVisibility()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // A reused controller can still carry the previous presentation's
        // compact bounds. Wait for this presentation's layout before revealing it.
        setHostPresentationVisible(false)
        view.setNeedsLayout()
        #if !CANDIDATE_UI_TEST
        usesInlineComposition = KeyboardPreferences.inlineComposition
        showDoublePinyinHintsPreference = KeyboardPreferences.showDoublePinyinHints
        clipboardCapsuleEnabledPreference = KeyboardPreferences.clipboardCapsuleEnabled
        autoPairPunctuationPreference = KeyboardPreferences.autoPairPunctuation
        cachedKeySoundEnabled = KeyboardPreferences.keySoundEnabled
        cachedHapticIntensity = KeyboardPreferences.hapticIntensity
        _ = session?.setOption("auto_pair_punct", enabled: autoPairPunctuationPreference)
        activeSchema = FengYuSchema(rawValue: KeyboardPreferences.selectedSchemaIdentifier) ?? .flypy
        #endif
        updateDoublePinyinHintsVisibility()
        checkPasteboardForCapsule()
        registerDarwinSyncObserverIfNeeded()
        startEngine()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startEngine()
        customWordsRefreshTimer?.invalidate()
        customWordsRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard self != nil else { timer.invalidate(); return }
            Task { @MainActor [weak self] in
                guard let self, let service = self.service, let session = self.session else { return }
                do {
                    if try await KeyboardInputRuntime.shared.reloadCustomWordsIfChanged(for: service) {
                        await MainActor.run {
                            guard self.session === session else { return }
                            self.session?.refreshCandidates()
                            self.refresh()
                        }
                    }
                } catch {
                    self.logger.error("Custom words reload failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        keyFeedbackGenerator?.prepare()
        selectionFeedbackGenerator?.prepare()
    }

    override func viewWillDisappear(_ animated: Bool) {
        customWordsRefreshTimer?.invalidate()
        customWordsRefreshTimer = nil
        stopRepeatingBackspace()
        spaceTrackpadState.cancel()
        spaceTrackpadConsumedTouch = false
        setSpaceTrackpadVisualActive(false)
        backspaceSwipeState.cancel()
        backspaceSwipeConsumedTouch = false
        dismissClipboardCapsule()
        cancelLocalComposition()
        lastCommittedWord = nil
        learnedPredictions?.flush()
        super.viewWillDisappear(animated)
    }


    deinit {
        startupTask?.cancel()
        if isObservingDarwinSync {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                nil,
                nil
            )
        }
    }

    private func registerDarwinSyncObserverIfNeeded() {
        guard !isObservingDarwinSync else { return }
        isObservingDarwinSync = true
        let name = CFNotificationName(KeyboardSharedPreferences.userFrequencyDidSyncNotification as CFString)
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let controller = Unmanaged<KeyboardViewController>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor [weak controller] in
                    guard let controller, let service = controller.service else { return }
                    service.reloadUserFrequency()
                    if let changed = try? await KeyboardInputRuntime.shared.reloadCustomWordsIfChanged(for: service),
                       changed {
                        controller.session?.refreshCandidates()
                        controller.refresh()
                    }
                }
            },
            name.rawValue,
            nil,
            .deliverImmediately
        )
    }

    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        // With inline composition, end it in textDidChange once the host settles.
        guard !isEditingHost, !isHostSettling, markedComposition.isEmpty,
              pendingMarkedComposition == nil,
              ProcessInfo.processInfo.systemUptime >= ignoresHostEchoUntil
        else { return }
        cancelLocalComposition()
    }

    private func cancelLocalComposition() {
        guard hasActiveEngineComposition else { return }
        session?.clearComposition()
        hasActiveEngineComposition = false
        activeCompositionText = ""
        updateCompositionDisplay("")
        if session != nil { showQuickPunctuation() }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        applyColors()
        // A change this keyboard did not make (for example the user moving the
        // caret) ends the composition. Hosts keep or drop the marked code
        // themselves; clearing it never leaves an orphaned marked range behind.
        // The document context excludes marked text, so it cannot tell us more.
        guard !isEditingHost else { return }
        if let deadline = hostEchoDeadline {
            hostEchoDeadline = nil
            if ProcessInfo.processInfo.systemUptime < deadline { hostEchoesCommits = true }
        }
        if isHostSettling {
            // The host applied our commit; queued writes can follow now.
            ignoresHostEchoUntil = 0
            finishHostSettling()
            return
        }
        if !markedComposition.isEmpty {
            if ProcessInfo.processInfo.systemUptime < ignoresHostEchoUntil {
                ignoresHostEchoUntil = 0
                return
            }
            cancelLocalComposition()
        }
        if !hasActiveEngineComposition {
            checkPasteboardForCapsule()
        }
    }

    private func startEngine() {
        #if CANDIDATE_UI_TEST
        return
        #else
        let configuration: EngineConfiguration
        do {
            let defaults = try InputServicePaths.applicationDefaults(bundle: .main)
            if let sharedContainer = try? KeyboardSharedStorage.sharedContainerURL() {
                let sharedUserData = sharedContainer.appendingPathComponent("User", isDirectory: true)
                let writableUserData: URL
                if hasFullAccess,
                   (try? FileManager.default.createDirectory(at: sharedUserData, withIntermediateDirectories: true)) != nil,
                   FileManager.default.isWritableFile(atPath: sharedUserData.path) {
                    migrateSandboxFrequencyShardsIfNeeded(from: defaults.userData, to: sharedUserData)
                    writableUserData = sharedUserData
                } else {
                    writableUserData = defaults.userData
                }
                migrateLegacyFrequencyIfNeeded(
                    sharedContainer: sharedContainer,
                    runtimeData: writableUserData
                )
                let schema = FengYuSchema(
                    rawValue: KeyboardPreferences.selectedSchemaIdentifier
                ) ?? .flypy
                configuration = EngineConfiguration(
                    paths: InputServicePaths(
                        sharedData: defaults.sharedData,
                        userData: writableUserData,
                        customWords: sharedUserData.appendingPathComponent("custom_words.tsv"),
                        logs: defaults.logs
                    ),
                    schema: schema,
                    usesSharedStorage: true
                )
            } else {
                // This is only a defensive fallback for a missing/mismatched
                // App Group entitlement. With Apple's keyboard sandbox,
                // full access is not required for read-only shared-container
                // access, so a normal no-full-access keyboard should take the
                // shared branch above and keep the host configuration.
                configuration = EngineConfiguration(
                    paths: InputServicePaths(
                        sharedData: defaults.sharedData,
                        userData: defaults.userData,
                        customWords: nil,
                        logs: defaults.logs
                    ),
                    schema: .flypy,
                    usesSharedStorage: false
                )
            }
        } catch {
            requestedSchemaIdentifier = nil
            showStartupError(error.localizedDescription)
            return
        }
        let schemaIdentifier = configuration.schema.rawValue
        let paths = configuration.paths
        let schema = configuration.schema
        activeSchema = schema
        updateDoublePinyinHintsVisibility()
        guard requestedSchemaIdentifier != schemaIdentifier
            || requestedUserData != paths.userData
            || requestedCustomWords != paths.customWords else { return }
        if requestedSchemaIdentifier == schemaIdentifier, requestedUserData == paths.userData,
           requestedCustomWords == paths.customWords,
           session != nil {
            return
        }
        requestedSchemaIdentifier = schemaIdentifier
        requestedUserData = paths.userData
        requestedCustomWords = paths.customWords
        logger.notice(
            "Loading dictionary schema=\(schema.rawValue, privacy: .public) storage=\(configuration.usesSharedStorage ? "appGroup" : "private", privacy: .public) fullAccess=\(self.hasFullAccess, privacy: .public)"
        )
        updateCompositionDisplay("")
        session?.clearComposition()
        session = nil
        hasActiveEngineComposition = false
        activeCompositionText = ""
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            let startedAt = ProcessInfo.processInfo.systemUptime
            do {
                let result = try await KeyboardInputRuntime.shared.makeSession(
                    paths: paths, schema: schema
                )
                try Task.checkCancellation()
                guard let self else { return }
                _ = result.session.selectSchema(identifier: schema.rawValue)
                predictions = await KeyboardInputRuntime.shared.loadPredictions()
                try Task.checkCancellation()
                if learnedPredictions == nil {
                    learnedPredictions = LearnedPredictions(
                        url: paths.userData.appendingPathComponent("user_predictions.tsv")
                    )
                }
                service = result.service
                session = result.session
                _ = session?.setOption("auto_pair_punct", enabled: autoPairPunctuationPreference)
                startupErrorDescription = nil
                let elapsedMilliseconds = Int(
                    (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
                )
                logger.notice(
                    "Input engine ready in \(elapsedMilliseconds, privacy: .public) ms; reused=\(result.reusedService, privacy: .public)"
                )
                refresh()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.requestedSchemaIdentifier = nil
                self?.logger.error(
                    "Input engine startup failed: \(error.localizedDescription, privacy: .public) paths.sharedData=\(paths.sharedData.path, privacy: .private) paths.userData=\(paths.userData.path, privacy: .private) paths.logs=\(paths.logs.path, privacy: .private)"
                )
                self?.showStartupError(error.localizedDescription)
            }
        }
        #endif
    }

    private func migrateSandboxFrequencyShardsIfNeeded(from sandboxData: URL, to sharedData: URL) {
        let fileManager = FileManager.default
        guard sandboxData.standardizedFileURL != sharedData.standardizedFileURL,
              let items = try? fileManager.contentsOfDirectory(
                at: sandboxData,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else { return }
        for item in items {
            let name = item.lastPathComponent
            let isShard = name == "user_frequency.tsv"
                || (name.hasPrefix("user_frequency.") && name.hasSuffix(".tsv")
                    && name.count > "user_frequency..tsv".count)
            guard isShard else { continue }
            let destination = sharedData.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: destination.path) {
                try? fileManager.copyItem(at: item, to: destination)
            }
        }
    }

    private func migrateLegacyFrequencyIfNeeded(sharedContainer: URL, runtimeData: URL) {
        let source = sharedContainer
            .appendingPathComponent("User", isDirectory: true)
            .appendingPathComponent("user_frequency.tsv")
        let destination = runtimeData.appendingPathComponent("user_frequency.tsv")
        guard source.standardizedFileURL != destination.standardizedFileURL else { return }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: source.path),
              !fileManager.fileExists(atPath: destination.path) else { return }
        do {
            try fileManager.createDirectory(at: runtimeData, withIntermediateDirectories: true)
            let data = try Data(contentsOf: source)
            try data.write(to: destination, options: .atomic)
        } catch {
            logger.error("Legacy frequency migration skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    #if CANDIDATE_UI_TEST
    private var testLastCommit: String?
    private var testFeedbackCount = 0
    private var testKeySoundEnabled = KeyboardSharedPreferences.defaultKeySoundEnabled
    private var testPlayedSounds = [KeyboardKeySound]()

    func verifyCandidateCollection(dictionary: URL) async throws -> String {
        usesInlineComposition = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try InputService(paths: .temporary(root: root, sharedData: dictionary.deletingLastPathComponent()), enabledSchemas: [.flypy], candidateLimit: nil)
        service = engine
        session = try engine.makeSession()
        session?.simulate(sequence: "z")
        refresh()
        view.layoutIfNeeded()
        let baseline = SuggestionCell.creationCount
        var rounds = 0
        while hasMoreCandidateItems {
            guard rounds < 200 else { throw InputEngineError.smokeAssertion("collection did not finish loading") }
            let last = IndexPath(item: suggestionItems.count - 1, section: 0)
            suggestionCollectionView.scrollToItem(at: last, at: .right, animated: false)
            view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            rounds += 1
        }
        let count = suggestionItems.count
        precondition(count > 1000)
        let created = SuggestionCell.creationCount - baseline
        precondition(created < 50, "collection accumulated \(created) cells")
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { context in
            UIColor.systemGray5.setFill()
            context.fill(view.bounds)
            view.layer.render(in: context.cgContext)
        }
        try image.pngData()?.write(to: root.deletingLastPathComponent().appendingPathComponent("candidate-stress.png"))
        for selected in [5, 32, count - 1] {
            session?.clearComposition()
            session?.simulate(sequence: "z")
            while try session!.readSnapshot().menu.candidates.count <= selected {
                precondition(session!.loadMoreCandidates())
            }
            refresh()
            guard case .candidate(let expected) = suggestionItems[selected] else {
                throw InputEngineError.smokeAssertion("missing candidate")
            }
            let feedbackBeforeSelection = testFeedbackCount
            collectionView(suggestionCollectionView, didSelectItemAt: IndexPath(item: selected, section: 0))
            precondition(testLastCommit == expected.text, "wrong collection selection at \(selected)")
            precondition(testFeedbackCount == feedbackBeforeSelection + 1, "selection must trigger feedback once")
        }
        session?.simulate(sequence: "z")
        refresh()
        collectionView(suggestionCollectionView, willDisplay: SuggestionCell(frame: .zero),
                       forItemAt: IndexPath(item: suggestionItems.count - 1, section: 0))
        session?.process(keyCode: 0xFF08)
        session?.simulate(sequence: "ni")
        refresh()
        view.layoutIfNeeded()
        let newGeneration = candidateQueryGeneration
        let newCount = suggestionItems.count
        try await Task.sleep(for: .milliseconds(20))
        precondition(candidateQueryGeneration == newGeneration && suggestionItems.count == newCount)
        precondition(suggestionCollectionView.contentOffset.x == 0)
        session?.clearComposition()
        session?.simulate(sequence: "qzxvqq")
        refresh()
        guard suggestionItems.isEmpty && hasActiveEngineComposition else {
            throw InputEngineError.smokeAssertion("unmatched code: composition=\(compositionLabel.text ?? "nil"), candidates=\(suggestionItems.count)")
        }
        insertNewline()
        precondition(testLastCommit == "qzxvqq" && !hasActiveEngineComposition && compositionLabel.isHidden)
        try verifyLocalComposition()
        try verifyInlineComposition()
        try verifyPredictions()
        try verifyLearnedPredictions()
        try verifySpacebarTrackpadAndBackspaceSwipe()
        try verifyXiaoheKeycapHints()
        try verifyClipboardCapsule()
        try verifySmartInputAndDynamicCommands()
        try verifyKeySoundFeedback()
        return "PASS collection: \(count) items, \(created) additional cells, \(rounds) scroll batches, selection 6/33/last, stale batch rejected, query reset, local and inline composition, predictions, learned predictions, trackpad/swipe, keycap hints, clipboard capsule, smart input & dynamic commands, key sounds"
    }

    private func typeTestCode(_ text: String) {
        for character in text {
            let button = UIButton()
            button.setTitle(String(character), for: .normal)
            keyPressed(button)
            settleHost()
        }
    }

    private func typeTestCodeWithoutSettling(_ text: String) {
        for character in text {
            let button = UIButton()
            button.setTitle(String(character), for: .normal)
            keyPressed(button)
        }
    }

    /// Lets deferred host writes (ours and a merging host's) finish, as between
    /// two real key presses.
    private func settleHost() {
        let deadline = Date().addingTimeInterval(1)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let proxyBusy = (testDocumentProxy as? TouchTestDocumentProxy)?.hasQueuedCalls == true
            if !isHostSettling, pendingMarkedComposition == nil, pendingCommit.isEmpty,
               pendingPreCommitCursorBack == 0, pendingCommitCursorBack == 0, !proxyBusy { return }
        } while Date() < deadline
    }

    private func verifyLocalComposition() throws {
        usesInlineComposition = false
        let proxy = TouchTestDocumentProxy(text: "前后", cursor: 1)
        testDocumentProxy = proxy
        defer { testDocumentProxy = nil }
        session?.clearComposition()

        typeTestCode("ni")
        precondition(compositionLabel.text == "ni" && !compositionLabel.isHidden)
        precondition(proxy.text == "前后" && proxy.documentContextBeforeInput == "前")
        deleteBackwardOnce()
        precondition(compositionLabel.text == "n" && proxy.text == "前后")
        deleteBackwardOnce()
        precondition(compositionLabel.isHidden && proxy.text == "前后")
        typeTestCode("ni")
        guard case .candidate(let expected) = suggestionItems[0] else {
            throw InputEngineError.smokeAssertion("missing local candidate")
        }
        space()
        precondition(proxy.text == "前" + expected.text + "后")
        precondition(proxy.documentContextBeforeInput == "前" + expected.text)
        precondition(proxy.documentContextAfterInput == "后" && compositionLabel.isHidden)
        typeTestCode("qzxvqq")
        precondition(compositionLabel.text == "qzxvqq" && suggestionItems.isEmpty)
        insertNewline()
        precondition(proxy.documentContextBeforeInput == "前" + expected.text + "qzxvqq")
        precondition(compositionLabel.isHidden)
        typeTestCode("ni")
        toggleASCII()
        precondition(proxy.documentContextBeforeInput?.hasSuffix("qzxvqqni") == true)
        precondition(compositionLabel.isHidden && session?.option("ascii_mode") == true)
        typeTestCode("a")
        precondition(proxy.documentContextBeforeInput?.hasSuffix("nia") == true)
        toggleASCII()

        // A search field may notify its delegate during insertion. A commit
        // with a new syllable must retain that syllable through the callback.
        proxy.onChange = { [weak self] _ in self?.textWillChange(nil) }
        typeTestCode("birun")
        precondition(proxy.documentContextBeforeInput?.hasSuffix("比如") == true)
        precondition(compositionLabel.text == "n" && hasActiveEngineComposition)
        let continued = try session!.readSnapshot()
        precondition(continued.composition?.text == "n")
        proxy.onChange = nil
        let committed = proxy.text
        textWillChange(nil)
        precondition(compositionLabel.isHidden && !hasActiveEngineComposition)
        precondition(proxy.text == committed)
        typeTestCode("ni")
        viewWillDisappear(false)
        precondition(compositionLabel.isHidden && !hasActiveEngineComposition && proxy.text == committed)
        precondition(proxy.markedTextCalls == 0 && proxy.cursorAdjustmentCalls == 0)
    }

    private func verifyPredictions() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("predictions \(step)") }
        }
        guard let url = Bundle.main.url(forResource: "predict", withExtension: "txt") else {
            throw InputEngineError.smokeAssertion("predict.txt is not bundled")
        }
        let data = try InputPredictions(contentsOf: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
        // The binary search reaches both ends of the file.
        for line in [lines.first!, lines.last!] {
            let fields = line.split(separator: "\t").map(String.init)
            try check(data.predictions(after: fields[0]) == Array(fields.dropFirst()), "edge \(fields[0])")
        }
        let afterWe = data.predictions(after: "我们")
        try check(afterWe.first == "的" && afterWe.contains("可以"), "我们: \(afterWe)")
        try check(data.predictions(after: "今天天气很好") == data.predictions(after: "很好")
            && !data.predictions(after: "很好").isEmpty, "longest tail")
        try check(data.predictions(after: "qzxvqq").isEmpty && data.predictions(after: "").isEmpty, "miss")

        usesInlineComposition = false
        let proxy = TouchTestDocumentProxy()
        testDocumentProxy = proxy
        predictions = data
        defer {
            testDocumentProxy = nil
            predictions = nil
        }
        session?.clearComposition()
        typeTestCode("ni")
        guard case .candidate(let word) = suggestionItems[0] else {
            throw InputEngineError.smokeAssertion("missing candidate")
        }
        space()
        settleHost()
        let expected = data.predictions(after: word.text)
        try check(!expected.isEmpty, "no data after \(word.text)")
        guard case .prediction(let first) = suggestionItems.first else {
            throw InputEngineError.smokeAssertion("predictions not shown after \(word.text)")
        }
        try check(first == expected[0] && suggestionItems.count == expected.count, "shown")
        collectionView(suggestionCollectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        settleHost()
        try check(proxy.text == word.text + first, "select: \(proxy.text)")
        // The next predictions follow the selected word.
        let next = data.predictions(after: word.text + first)
        if case .prediction(let shown)? = suggestionItems.first {
            try check(shown == next.first, "chain")
        } else {
            try check(next.isEmpty, "chain missing")
        }
        deleteBackwardOnce()
        guard case .punctuation? = suggestionItems.first else {
            throw InputEngineError.smokeAssertion("predictions stay after Backspace")
        }
        // A commit without predictions (a raw code) shows punctuation.
        typeTestCode("qzxvqq")
        insertNewline()
        settleHost()
        guard case .punctuation? = suggestionItems.first else {
            throw InputEngineError.smokeAssertion("predictions after a raw code")
        }
    }

    private func verifyLearnedPredictions() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("learned predictions \(step)") }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("user_predictions.tsv")
        var day = 20_000
        let learned = LearnedPredictions(url: url, today: { day })
        try check(!LearnedPredictions.isLearnable("qzxvqq") && !LearnedPredictions.isLearnable("，")
            && !LearnedPredictions.isLearnable("") && LearnedPredictions.isLearnable("可以"), "learnable")

        // A pair used once joins after the two best bundled words; twice, it leads.
        let bundledURL = Bundle.main.url(forResource: "predict", withExtension: "txt")!
        predictions = try InputPredictions(contentsOf: bundledURL)
        learnedPredictions = learned
        defer {
            predictions = nil
            learnedPredictions = nil
        }
        let bundled = predictions!.predictions(after: "我们")
        learned.record(after: "我们", next: "风语")
        try check(predictedWords(after: "我们") == Array((bundled.prefix(2) + ["风语"] + bundled.dropFirst(2)).prefix(10)),
                  "new word once: \(predictedWords(after: "我们"))")
        learned.record(after: "我们", next: "风语")
        learned.record(after: "我们", next: "可以")
        learned.record(after: "我们", next: "可以")
        learned.record(after: "我们", next: "可以")
        let ranked = predictedWords(after: "我们")
        try check(ranked.prefix(2) == ["可以", "风语"] && ranked.filter { $0 == "可以" }.count == 1, "ranked: \(ranked)")
        // Learned heads use the longest tail too.
        try check(learned.predictions(after: "所以我们").first?.text == "可以", "tail")

        learned.flush()
        let reloaded = LearnedPredictions(url: url, today: { day })
        try check(reloaded.entries == learned.entries && reloaded.pairCount == 2, "reload")

        // Past capacity the weakest pairs go: old single uses before recent or frequent ones.
        day -= 365
        learned.record(after: "去年", next: "旧词")
        day += 365
        for index in 0..<LearnedPredictions.capacity {
            let scalar = UnicodeScalar(0x4E00 + index)!
            learned.record(after: "测试", next: "词" + String(Character(scalar)))
        }
        // 3 + 5,000 pairs: pruned to 4,000 when passing capacity, then 2 more.
        try check(learned.pairCount == LearnedPredictions.retainedAfterPruning + 2
            && learned.pairCount == learned.entries.values.map(\.count).reduce(0, +), "pruned to \(learned.pairCount)")
        try check(learned.entries["我们"]?["可以"]?.count == 3 && learned.entries["去年"] == nil, "pruned the weakest")

        // Consecutive commits are learned; a typed space ends the run.
        let fresh = LearnedPredictions(url: root.appendingPathComponent("chain.tsv"))
        learnedPredictions = fresh
        usesInlineComposition = false
        testDocumentProxy = TouchTestDocumentProxy()
        defer { testDocumentProxy = nil }
        session?.clearComposition()
        typeTestCode("ni")
        guard case .candidate(let first) = suggestionItems[0] else { throw InputEngineError.smokeAssertion("missing candidate") }
        space()
        typeTestCode("ni")
        space()
        try check(fresh.entries[String(first.text.suffix(4))]?[first.text]?.count == 1, "chain: \(fresh.entries)")
        space()
        typeTestCode("ni")
        space()
        try check(fresh.entries[String(first.text.suffix(4))]?[first.text]?.count == 1, "space ends the run")
        if case .prediction? = suggestionItems.first {
            collectionView(suggestionCollectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
            try check(fresh.pairCount == 2, "selected prediction is learned")
        }
    }

    private func verifyInlineComposition() throws {
        usesInlineComposition = true
        defer {
            testDocumentProxy = nil
            usesInlineComposition = false
        }
        let hosts: [(TouchTestDocumentProxy.Host, Bool)] = [
            (.uikit, false), (.uikit, true), (.legacyFlutter, true), (.xianyu, true),
        ]
        for (host, merges) in hosts {
            try verifyInlineComposition(
                TouchTestDocumentProxy(text: "前后", cursor: 1, host: host, mergesCallsPerTurn: merges),
                label: "\(host) merges=\(merges)"
            )
        }

        // The user moves the caret: the host keeps the code as plain text and
        // the keyboard drops its composition without deleting anything.
        // (Wait out the echo window a host without echoes leaves open.)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let proxy = TouchTestDocumentProxy(text: "前后", cursor: 1)
        testDocumentProxy = proxy
        typeTestCode("ni")
        let beforeMove = proxy.text
        proxy.userMovesCaret(to: 1)
        textDidChange(nil)
        precondition(!hasActiveEngineComposition && proxy.text == beforeMove)
        typeTestCode("a")
        precondition(proxy.markedText == "a" && proxy.textBeforeCaret == "前a")

        // Dismissing the keyboard removes the uncommitted code.
        viewWillDisappear(false)
        settleHost()
        precondition(proxy.text == beforeMove && proxy.markedText == nil && !hasActiveEngineComposition)
        precondition(proxy.cursorAdjustmentCalls == 0)
    }

    private func verifyInlineComposition(_ proxy: TouchTestDocumentProxy, label: String) throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else {
                throw InputEngineError.smokeAssertion(
                    "inline \(label) \(step): text=\(proxy.text) marked=\(proxy.markedText ?? "nil")"
                )
            }
        }
        testDocumentProxy = proxy
        proxy.onHostEcho = { [weak self] in self?.textDidChange(nil) }
        session?.clearComposition()
        hostEchoesCommits = nil

        // Return before any commit told the host apart: remove, then insert.
        typeTestCode("qzxvqq")
        insertNewline()
        settleHost()
        try check(proxy.text == "前qzxvqq后" && proxy.markedText == nil && hostEchoesCommits == nil,
                  "first return")
        for _ in 0..<6 { deleteBackwardOnce() }

        typeTestCode("ni")
        try check(proxy.text == "前ni后" && proxy.markedText == "ni" && compositionLabel.isHidden, "type")
        deleteBackwardOnce()
        settleHost()
        try check(proxy.text == "前n后" && proxy.markedText == "n", "backspace")
        deleteBackwardOnce()
        settleHost()
        try check(proxy.text == "前后" && proxy.markedText == nil && !hasActiveEngineComposition, "clear")

        typeTestCode("ni")
        guard case .candidate(let expected) = suggestionItems[0] else {
            throw InputEngineError.smokeAssertion("missing inline candidate")
        }
        space()
        settleHost()
        try check(proxy.text == "前" + expected.text + "后" && proxy.markedText == nil, "space")

        // The space commit taught the keyboard whether the host echoes.
        typeTestCode("qzxvqq")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        insertNewline()
        try check(hostEchoesCommits == (proxy.host == .uikit), "learned host")
        settleHost()
        try check(proxy.textBeforeCaret == "前" + expected.text + "qzxvqq"
            && proxy.markedText == nil, "return")

        typeTestCode("ni")
        toggleASCII()
        settleHost()
        try check(proxy.textBeforeCaret.hasSuffix("qzxvqqni")
            && proxy.markedText == nil, "ascii")
        toggleASCII()

        // An automatic commit that continues with a new syllable: the commit
        // lands before the next code, even if the host calls back mid-edit.
        proxy.onChange = { [weak self] _ in self?.textWillChange(nil) }
        typeTestCode("birun")
        proxy.onChange = nil
        try check(proxy.textBeforeCaret.hasSuffix("比如n") == true
            && proxy.markedText == "n" && hasActiveEngineComposition, "auto commit")

        try check(proxy.markedText == "n" && hasActiveEngineComposition, "echo")
        deleteBackwardOnce()
        settleHost()
        try check(proxy.textBeforeCaret.hasSuffix("比如") == true
            && proxy.markedText == nil, "delete after commit")

        // Typing on while the host is still applying a commit keeps the order.
        typeTestCodeWithoutSettling("birun")
        guard case .candidate(let next) = suggestionItems.first else {
            throw InputEngineError.smokeAssertion("missing candidate after fast typing")
        }
        space()
        settleHost()
        try check(proxy.textBeforeCaret.hasSuffix("比如比如" + next.text) == true
            && proxy.markedText == nil, "fast typing")
    }

    private func verifySpacebarTrackpadAndBackspaceSwipe() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("gesture \(step)") }
        }
        usesInlineComposition = true
        let proxy = TouchTestDocumentProxy(text: "abcdef", cursor: 6)
        testDocumentProxy = proxy
        defer {
            testDocumentProxy = nil
            usesInlineComposition = false
        }
        session?.clearComposition()
        hasActiveEngineComposition = false
        activeCompositionText = ""
        updateCompositionDisplay("")

        // Spacebar cursor trackpad moves caret cleanly and suppresses space insertion.
        spaceTrackpadConsumedTouch = false
        spaceTrackpadState.begin(x: 150, y: 20, canActivate: !hasActiveEngineComposition && !isHostSettling)
        let firstMove = spaceTrackpadState.move(x: 135, y: 20)
        try check(firstMove.didActivate && firstMove.characterSteps == -1, "trackpad activate left")
        stepCursor(by: firstMove.characterSteps)
        let secondMove = spaceTrackpadState.move(x: 124, y: 20)
        try check(secondMove.characterSteps == -1, "trackpad step left")
        stepCursor(by: secondMove.characterSteps)
        spaceTrackpadConsumedTouch = spaceTrackpadState.end()
        try check(spaceTrackpadConsumedTouch, "trackpad consumed touch")
        space()
        try check(proxy.text == "abcdef" && proxy.textBeforeCaret == "abcd", "trackpad suppressed space & moved caret")

        // Backspace swipe-left clears inline composing buffer in one shot.
        typeTestCode("nih")
        try check(hasActiveEngineComposition && proxy.markedText == "nih", "composing active before swipe")
        backspaceSwipeState.begin(x: 340, y: 120, isComposing: hasActiveEngineComposition)
        let action = backspaceSwipeState.move(x: 310, y: 122, isComposing: hasActiveEngineComposition)
        try check(action == .clearComposing, "swipe left detected while composing")
        handleBackspaceSwipeLeftClear()
        backspaceSwipeConsumedTouch = backspaceSwipeState.end()
        finishBackspace(UIButton())
        settleHost()
        try check(!hasActiveEngineComposition && proxy.markedText == nil && proxy.text == "abcdef",
                  "swipe left cleared composing without deleting host text")

        // Backspace swipe-left while NOT composing must not clear host text.
        backspaceSwipeState.begin(x: 340, y: 120, isComposing: hasActiveEngineComposition)
        let idleAction = backspaceSwipeState.move(x: 300, y: 120, isComposing: hasActiveEngineComposition)
        try check(idleAction == .none && proxy.text == "abcdef", "no swipe clear when idle")
        backspaceSwipeState.cancel()
    }

    private func verifyXiaoheKeycapHints() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("hints \(step)") }
        }
        let savedSchema = activeSchema
        let savedEnabled = showDoublePinyinHintsPreference
        defer {
            activeSchema = savedSchema
            showDoublePinyinHintsPreference = savedEnabled
            if session?.option("ascii_mode") == true {
                _ = session?.setOption("ascii_mode", enabled: false)
            }
            layoutMode = .letters
            isShifted = false
            rebuildCharacterRows()
        }
        activeSchema = .flypy
        showDoublePinyinHintsPreference = true
        layoutMode = .letters
        isShifted = false
        _ = session?.setOption("ascii_mode", enabled: false)
        rebuildCharacterRows()
        let keyMap = Dictionary(uniqueKeysWithValues: letterKeyButtons.compactMap { button in
            button.keyIdentifier.map { ($0, button) }
        })
        try check(keyMap["q"]?.cornerHintText == "iu", "q hint")
        try check(keyMap["v"]?.cornerHintText == "zh·ui", "v hint")
        try check(keyMap["u"]?.cornerHintText == "sh", "u hint")
        try check(keyMap["i"]?.cornerHintText == "ch", "i hint")
        try check(keyMap["l"]?.cornerHintText == "iang·uang", "l hint")
        try check(keyMap["a"]?.cornerHintText == nil && keyMap["e"]?.cornerHintText == nil, "a/e empty")

        // Switching to Full Pinyin hides hints immediately.
        activeSchema = .fullPinyin
        updateDoublePinyinHintsVisibility()
        try check(letterKeyButtons.allSatisfy { !$0.showsCornerHint }, "hidden in fullPinyin")

        // Switching back to Xiaohe Phonetic restores hints, then ASCII hides them immediately.
        activeSchema = .flypyPhonetic
        updateDoublePinyinHintsVisibility()
        try check(keyMap["q"]?.showsCornerHint == true, "shown in flypyPhonetic")
        _ = session?.setOption("ascii_mode", enabled: true)
        updateDoublePinyinHintsVisibility()
        try check(letterKeyButtons.allSatisfy { !$0.showsCornerHint }, "hidden in ASCII mode")

        // Turning off preference hides hints.
        _ = session?.setOption("ascii_mode", enabled: false)
        showDoublePinyinHintsPreference = false
        updateDoublePinyinHintsVisibility()
        try check(letterKeyButtons.allSatisfy { !$0.showsCornerHint }, "hidden when toggle OFF")
    }

    private func verifyClipboardCapsule() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("clipboard \(step)") }
        }
        let proxy = TouchTestDocumentProxy()
        testDocumentProxy = proxy
        defer {
            dismissClipboardCapsule()
            testDocumentProxy = nil
        }

        presentClipboardCapsule(rawText: "【风语】您的验证码为 839201，5分钟内有效")
        try check(isClipboardCapsuleVisible && !clipboardCapsuleContainer.isHidden, "capsule visible")
        try check(clipboardBadgeLabel.text == "验证码" && clipboardPreviewLabel.text == "839201", "otp badge & preview")
        pasteClipboardCapsule()
        try check(proxy.text == "839201", "pasted otp")
        try check(!isClipboardCapsuleVisible && clipboardStateMachine.activeItem == nil, "wiped immediately after paste")
        try check(clipboardPreviewLabel.text == nil && clipboardBadgeLabel.text == nil
                  && clipboardPasteButton.accessibilityLabel == nil, "wiped UI labels after paste")

        // Typing dismisses capsule and wipes memory.
        presentClipboardCapsule(rawText: "https://example.com/docs/windwhisper")
        try check(isClipboardCapsuleVisible && clipboardBadgeLabel.text == "链接", "url capsule visible")
        insertPunctuation("，")
        try check(!isClipboardCapsuleVisible && clipboardStateMachine.activeItem == nil, "wiped when user types")
        try check(clipboardPreviewLabel.text == nil && clipboardBadgeLabel.text == nil
                  && clipboardPasteButton.accessibilityLabel == nil, "wiped UI labels when user types")
    }

    private func verifySmartInputAndDynamicCommands() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("smart-input \(step)") }
        }
        func makeProxy(text: String = "", cursor: Int = 0) -> TouchTestDocumentProxy {
            let p = TouchTestDocumentProxy(text: text, cursor: cursor)
            testDocumentProxy = p
            return p
        }
        var proxy = makeProxy()
        let savedAutoPair = autoPairPunctuationPreference
        let savedLayout = layoutMode
        defer {
            testDocumentProxy = nil
            autoPairPunctuationPreference = savedAutoPair
            _ = session?.setOption("auto_pair_punct", enabled: false)
            _ = session?.setOption("ascii_mode", enabled: false)
            layoutMode = savedLayout
            rebuildCharacterRows()
            session?.clearComposition()
            hasActiveEngineComposition = false
            activeCompositionText = ""
            updateCompositionDisplay("")
        }

        _ = session?.setOption("ascii_mode", enabled: false)
        _ = session?.setOption("auto_pair_punct", enabled: false)
        autoPairPunctuationPreference = false
        usesInlineComposition = true

        // 1. Chinese 123 keyboard "；" triggers ; command mode and switches to letters.
        layoutMode = .numbers
        rebuildCharacterRows()
        typeTestCode("；")
        try check(layoutMode == .letters, "semicolon switched to letters")
        try check(activeCompositionText == ";", "semicolon entered command mode")
        if case .candidate(let first)? = suggestionItems.first {
            try check(first.text == "；", "semicolon candidate #1")
        } else {
            try check(false, "missing semicolon candidate")
        }
        typeTestCode("ts")
        if case .candidate(let ts)? = suggestionItems.first {
            try check(ts.text.allSatisfy(\.isNumber) && ts.text.count >= 10, "ts candidate")
        } else {
            try check(false, "missing ts candidate")
        }
        space()
        settleHost()
        try check(proxy.text.allSatisfy(\.isNumber) && proxy.text.count >= 10, "committed timestamp")

        // 2. Chinese #+= keyboard "=" triggers calculator, switches to numbers, and maps 。 -> .
        proxy = makeProxy()
        layoutMode = .symbols
        rebuildCharacterRows()
        typeTestCode("=")
        try check(layoutMode == .numbers, "equals switched to numbers")
        typeTestCode("3。14")
        layoutMode = .symbols
        rebuildCharacterRows()
        typeTestCode("*")
        layoutMode = .numbers
        rebuildCharacterRows()
        typeTestCode("2")
        if case .candidate(let calc)? = suggestionItems.first {
            try check(calc.text == "6.28", "calculator result 6.28 (got \(calc.text))")
        } else {
            try check(false, "missing calculator candidate")
        }
        space()
        settleHost()
        try check(proxy.text == "6.28", "committed calculator result")

        // 3. Smart half-width punctuation after digits.
        proxy = makeProxy()
        layoutMode = .numbers
        rebuildCharacterRows()
        typeTestCode("3。14")
        try check(proxy.text == "3.14", "smart decimal dot (got \(proxy.text))")

        proxy = makeProxy()
        typeTestCode("12：30")
        try check(proxy.text == "12:30", "smart time colon (got \(proxy.text))")

        proxy = makeProxy(text: "你好", cursor: 2)
        typeTestCode("。")
        try check(proxy.text == "你好。", "full-width dot after Chinese")

        proxy = makeProxy(text: "9", cursor: 1)
        insertPunctuation("。")
        try check(proxy.text == "9.", "quick punctuation bar smart dot")

        // 4. Auto-pair punctuation OFF vs ON.
        proxy = makeProxy()
        autoPairPunctuationPreference = false
        typeTestCode("（")
        try check(proxy.text == "（" && proxy.textBeforeCaret == "（", "auto-pair OFF")

        proxy = makeProxy()
        autoPairPunctuationPreference = true
        typeTestCode("（")
        try check(proxy.text == "（）" && proxy.textBeforeCaret == "（", "auto-pair ON paren")

        proxy = makeProxy()
        let quotesButton = UIButton()
        quotesButton.setTitle("“”", for: .normal)
        keyPressed(quotesButton)
        settleHost()
        try check(proxy.text == "“”" && proxy.textBeforeCaret == "“", "auto-pair ON quotes")

        // Active composition + auto-pair commit via engine.
        proxy = makeProxy()
        _ = session?.setOption("auto_pair_punct", enabled: true)
        layoutMode = .letters
        rebuildCharacterRows()
        typeTestCode("ni")
        layoutMode = .numbers
        rebuildCharacterRows()
        typeTestCode("（")
        settleHost()
        try check(proxy.text == "你（）" && proxy.textBeforeCaret == "你（", "engine auto-pair commit cursor back (text=\(proxy.text), before=\(proxy.textBeforeCaret))")
    }

    private func verifyKeySoundFeedback() throws {
        func check(_ condition: Bool, _ step: String) throws {
            guard condition else { throw InputEngineError.smokeAssertion("key-sound \(step)") }
        }
        let savedEnabled = testKeySoundEnabled
        let savedLayout = layoutMode
        let proxy = TouchTestDocumentProxy()
        testDocumentProxy = proxy
        defer {
            testKeySoundEnabled = savedEnabled
            testPlayedSounds.removeAll()
            testDocumentProxy = nil
            layoutMode = savedLayout
            rebuildCharacterRows()
            session?.clearComposition()
            hasActiveEngineComposition = false
            activeCompositionText = ""
            updateCompositionDisplay("")
        }

        layoutMode = .letters
        rebuildCharacterRows()
        testKeySoundEnabled = true
        testPlayedSounds.removeAll()

        let letterButton = letterKeyButtons.first { $0.keyIdentifier == "a" }!
        keyTouchDown(letterButton)
        try check(testPlayedSounds == [.input], "letter key plays input sound")

        keyTouchDown(shiftButton)
        try check(testPlayedSounds.last == .modifier, "shift key plays modifier sound")

        keyTouchDown(modeButton)
        try check(testPlayedSounds.last == .modifier, "mode key plays modifier sound")

        keyTouchDown(asciiButton)
        try check(testPlayedSounds.last == .modifier, "ascii toggle plays modifier sound")

        let deleteButton = findButtons(in: keyboardRowsStack)
            .compactMap { $0 as? KeyboardButton }
            .first { $0.keySound == .delete }
        try check(deleteButton != nil, "delete key exists with .delete sound")
        keyTouchDown(deleteButton!)
        try check(testPlayedSounds.last == .delete, "delete key plays delete sound")

        typeTestCode("ni")
        testPlayedSounds.removeAll()
        handleBackspaceSwipeLeftClear()
        try check(testPlayedSounds == [.delete], "backspace swipe-left clear plays delete sound")

        testPlayedSounds.removeAll()
        typeTestCode("ni")
        testPlayedSounds.removeAll()
        collectionView(suggestionCollectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        try check(testPlayedSounds == [.input], "candidate selection plays input sound")

        testKeySoundEnabled = false
        testPlayedSounds.removeAll()
        let feedbackBefore = testFeedbackCount
        keyTouchDown(letterButton)
        try check(testPlayedSounds.isEmpty, "sound toggle off suppresses sound")
        try check(testFeedbackCount == feedbackBefore + 1, "haptic path remains active when sound is off")
    }
    #endif

    private func showStartupError(_ description: String) {
        startupErrorDescription = description
        showStatus("词库加载失败，请检查完全访问后重开键盘")
        logger.error("Input engine startup failed: \(description, privacy: .public)")
    }

    private func buildView() {
        view.backgroundColor = .clear
        view.clipsToBounds = true
        // Keep the input view itself in the host compositor during height
        // negotiation. Only the keyboard content is hidden for transient
        // expanded frames, which avoids changing the host layer's alpha.
        rootStack.layer.opacity = 0
        // Keep nonzero pixel coverage for remote hit testing without covering
        // UIKit's keyboard material with a second opaque panel.
        keyboardBackdrop.backgroundColor = UIColor(white: 0.5, alpha: 0.01)
        keyboardBackdrop.isUserInteractionEnabled = false
        keyboardBackdrop.layer.opacity = 0
        view.addSubview(keyboardBackdrop)

        rootStack.axis = .vertical
        rootStack.spacing = Metrics.suggestionToKeysSpacing
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        configureClipboardCapsule()
        configureSuggestionBar()
        configureKeyboardRows()
        rootStack.addArrangedSubview(clipboardCapsuleContainer)
        rootStack.addArrangedSubview(suggestionBar)
        rootStack.addArrangedSubview(keyboardRowsStack)

        view.addSubview(rootStack)
        keyboardRowsStack.touchSurface = view
        (view as? SelfSizingInputView)?.keyboardRows = keyboardRowsStack
        let heightConstraint = rootStack.heightAnchor.constraint(equalToConstant: currentContentHeight)
        rootStackHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Metrics.horizontalInset),
            rootStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Metrics.horizontalInset),
            rootStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            heightConstraint
        ])

        applyColors()
    }

    private func updateHostPresentationVisibility() {
        let hostHeight = view.bounds.height

        // Heights substantially larger than the requested keyboard height are
        // transient frames produced by _UIRemoteKeyboardWindow during a mode
        // change. Keep the extension hidden until UIKit reaches the compact
        // keyboard frame, while allowing legitimate nearby heights (for
        // example iPad keyboard variants) to remain visible.
        let isTransientExpandedFrame = hostHeight > currentInputViewHeight + 100
        let shouldBeVisible = view.window != nil
            && view.bounds.width > 0
            && hostHeight >= Metrics.contentHeight
            && !isTransientExpandedFrame
        setHostPresentationVisible(shouldBeVisible)
    }

    private func setHostPresentationVisible(_ shouldBeVisible: Bool) {
        guard shouldBeVisible != hostPresentationVisible else { return }

        hostPresentationVisible = shouldBeVisible
        keyboardRowsStack.isUserInteractionEnabled = shouldBeVisible
        // Change only the content layer, leaving the host view's alpha and
        // hit-testing intact. Do not animate or capture the temporary frame.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootStack.layer.opacity = shouldBeVisible ? 1 : 0
        keyboardBackdrop.layer.opacity = shouldBeVisible ? 1 : 0
        CATransaction.commit()
    }

    private func configureClipboardCapsule() {
        clipboardCapsuleContainer.isHidden = true
        clipboardCapsuleContainer.translatesAutoresizingMaskIntoConstraints = false
        clipboardCapsuleContainer.heightAnchor.constraint(
            equalToConstant: Metrics.clipboardCapsuleHeight
        ).isActive = true

        clipboardCapsulePill.translatesAutoresizingMaskIntoConstraints = false
        clipboardCapsulePill.layer.cornerRadius = Metrics.clipboardCapsuleHeight / 2
        clipboardCapsulePill.layer.cornerCurve = .continuous
        clipboardCapsulePill.clipsToBounds = true
        clipboardCapsuleContainer.addSubview(clipboardCapsulePill)

        clipboardPasteButton.translatesAutoresizingMaskIntoConstraints = false
        clipboardPasteButton.accessibilityIdentifier = "clipboardCapsulePaste"
        clipboardPasteButton.addTarget(self, action: #selector(pasteClipboardCapsule), for: .touchUpInside)

        let pasteContent = UIStackView()
        pasteContent.axis = .horizontal
        pasteContent.alignment = .center
        pasteContent.spacing = 5
        pasteContent.isUserInteractionEnabled = false
        pasteContent.translatesAutoresizingMaskIntoConstraints = false

        clipboardIconView.contentMode = .scaleAspectFit
        clipboardIconView.isUserInteractionEnabled = false
        clipboardIconView.setContentHuggingPriority(.required, for: .horizontal)
        clipboardIconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        clipboardBadgeLabel.font = .systemFont(ofSize: 12, weight: .medium)
        clipboardBadgeLabel.isUserInteractionEnabled = false
        clipboardBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        clipboardBadgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        clipboardPreviewLabel.font = .systemFont(ofSize: 14, weight: .regular)
        clipboardPreviewLabel.lineBreakMode = .byTruncatingTail
        clipboardPreviewLabel.isUserInteractionEnabled = false
        clipboardPreviewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pasteContent.addArrangedSubview(clipboardIconView)
        pasteContent.addArrangedSubview(clipboardBadgeLabel)
        pasteContent.addArrangedSubview(clipboardPreviewLabel)
        clipboardPasteButton.addSubview(pasteContent)

        clipboardDividerView.translatesAutoresizingMaskIntoConstraints = false
        clipboardDividerView.isUserInteractionEnabled = false

        let dismissConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        clipboardDismissButton.setImage(UIImage(systemName: "xmark", withConfiguration: dismissConfig), for: .normal)
        clipboardDismissButton.accessibilityLabel = "关闭剪贴板提示"
        clipboardDismissButton.accessibilityIdentifier = "clipboardCapsuleDismiss"
        clipboardDismissButton.translatesAutoresizingMaskIntoConstraints = false
        clipboardDismissButton.addTarget(self, action: #selector(dismissClipboardCapsule), for: .touchUpInside)

        clipboardCapsulePill.addSubview(clipboardPasteButton)
        clipboardCapsulePill.addSubview(clipboardDividerView)
        clipboardCapsulePill.addSubview(clipboardDismissButton)

        NSLayoutConstraint.activate([
            clipboardCapsulePill.centerXAnchor.constraint(equalTo: clipboardCapsuleContainer.centerXAnchor),
            clipboardCapsulePill.topAnchor.constraint(equalTo: clipboardCapsuleContainer.topAnchor),
            clipboardCapsulePill.bottomAnchor.constraint(equalTo: clipboardCapsuleContainer.bottomAnchor),
            clipboardCapsulePill.leadingAnchor.constraint(greaterThanOrEqualTo: clipboardCapsuleContainer.leadingAnchor, constant: 4),
            clipboardCapsulePill.trailingAnchor.constraint(lessThanOrEqualTo: clipboardCapsuleContainer.trailingAnchor, constant: -4),

            clipboardPasteButton.leadingAnchor.constraint(equalTo: clipboardCapsulePill.leadingAnchor),
            clipboardPasteButton.topAnchor.constraint(equalTo: clipboardCapsulePill.topAnchor),
            clipboardPasteButton.bottomAnchor.constraint(equalTo: clipboardCapsulePill.bottomAnchor),

            pasteContent.leadingAnchor.constraint(equalTo: clipboardPasteButton.leadingAnchor, constant: 11),
            pasteContent.trailingAnchor.constraint(equalTo: clipboardPasteButton.trailingAnchor, constant: -9),
            pasteContent.centerYAnchor.constraint(equalTo: clipboardPasteButton.centerYAnchor),

            clipboardDividerView.leadingAnchor.constraint(equalTo: clipboardPasteButton.trailingAnchor),
            clipboardDividerView.centerYAnchor.constraint(equalTo: clipboardCapsulePill.centerYAnchor),
            clipboardDividerView.widthAnchor.constraint(equalToConstant: 0.5),
            clipboardDividerView.heightAnchor.constraint(equalToConstant: 14),

            clipboardDismissButton.leadingAnchor.constraint(equalTo: clipboardDividerView.trailingAnchor),
            clipboardDismissButton.trailingAnchor.constraint(equalTo: clipboardCapsulePill.trailingAnchor),
            clipboardDismissButton.topAnchor.constraint(equalTo: clipboardCapsulePill.topAnchor),
            clipboardDismissButton.bottomAnchor.constraint(equalTo: clipboardCapsulePill.bottomAnchor),
            clipboardDismissButton.widthAnchor.constraint(equalToConstant: 32)
        ])

        applyClipboardCapsuleColors(dark: usesDarkAppearance)
    }

    private func applyClipboardCapsuleColors(dark: Bool) {
        clipboardCapsulePill.backgroundColor = KeyboardPalette.surface(dark: dark)
        let highContrast = UIAccessibility.isDarkerSystemColorsEnabled
        clipboardCapsulePill.layer.borderColor = (highContrast ? UIColor.separator : KeyboardPalette.border(dark: dark)).cgColor
        clipboardCapsulePill.layer.borderWidth = highContrast ? 1.5 : 0.5
        let accent = KeyboardPalette.accent(dark: dark)
        clipboardIconView.tintColor = accent
        clipboardBadgeLabel.textColor = accent
        clipboardPreviewLabel.textColor = KeyboardPalette.primaryText(dark: dark)
        clipboardDividerView.backgroundColor = KeyboardPalette.border(dark: dark)
        clipboardDismissButton.tintColor = KeyboardPalette.tertiaryText(dark: dark)
    }

    private func checkPasteboardForCapsule() {
        #if CANDIDATE_UI_TEST
        return
        #else
        guard clipboardCapsuleEnabledPreference, hasFullAccess else {
            dismissClipboardCapsule()
            return
        }
        let pasteboard = UIPasteboard.general
        let shouldRead = clipboardStateMachine.shouldReadPasteboard(
            changeCount: pasteboard.changeCount,
            hasFullAccess: hasFullAccess,
            hasStrings: pasteboard.hasStrings,
            isEnabled: clipboardCapsuleEnabledPreference
        )
        Self.processObservedPasteboardChangeCount = clipboardStateMachine.lastObservedChangeCount
        guard shouldRead else { return }
        // Read UIPasteboard.general.string at most once per advanced changeCount.
        presentClipboardCapsule(rawText: pasteboard.string)
        #endif
    }

    private func presentClipboardCapsule(rawText: String?) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let item = clipboardStateMachine.present(rawClipboardText: rawText, now: now) else {
            dismissClipboardCapsule()
            return
        }
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        clipboardIconView.image = UIImage(systemName: item.kind.symbolName, withConfiguration: iconConfig)
        clipboardBadgeLabel.text = item.kind.badgeTitle
        clipboardPreviewLabel.font = item.kind == .verificationCode
            ? .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            : .systemFont(ofSize: 14, weight: .regular)
        clipboardPreviewLabel.text = item.previewText
        clipboardPasteButton.accessibilityLabel = "粘贴\(item.kind.badgeTitle) \(item.previewText)"
        applyClipboardCapsuleColors(dark: usesDarkAppearance)
        setClipboardCapsuleVisible(true)
        scheduleClipboardAutoDismiss()
    }

    private func setClipboardCapsuleVisible(_ visible: Bool) {
        guard visible != isClipboardCapsuleVisible else { return }
        isClipboardCapsuleVisible = visible
        clipboardCapsuleContainer.isHidden = !visible
        rootStackHeightConstraint?.constant = currentContentHeight
        (inputView as? SelfSizingInputView)?.preferredHeight = currentInputViewHeight
        if view.bounds.width > 0 {
            preferredContentSize = CGSize(width: view.bounds.width, height: currentInputViewHeight)
        }
        inputView?.invalidateIntrinsicContentSize()
        view.setNeedsLayout()
    }

    private func scheduleClipboardAutoDismiss() {
        clipboardAutoDismissTimer?.invalidate()
        let duration = clipboardStateMachine.autoDismissDuration
        clipboardAutoDismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismissClipboardCapsule()
            }
        }
    }

    @objc private func pasteClipboardCapsule() {
        // Strict privacy invariant: wipe in-memory clipboard state immediately on tap.
        guard let text = clipboardStateMachine.consumeForPaste() else {
            dismissClipboardCapsule()
            return
        }
        dismissClipboardCapsule()
        playKeyFeedback()
        if hasActiveEngineComposition {
            clearComposingBuffer()
        }
        textDocumentProxy.insertText(text)
        endPredictions()
    }

    @objc private func dismissClipboardCapsule() {
        clipboardAutoDismissTimer?.invalidate()
        clipboardAutoDismissTimer = nil
        clipboardStateMachine.dismiss()
        clipboardPreviewLabel.text = nil
        clipboardBadgeLabel.text = nil
        clipboardIconView.image = nil
        clipboardPasteButton.accessibilityLabel = nil
        setClipboardCapsuleVisible(false)
    }

    private func configureSuggestionBar() {
        suggestionBar.axis = .horizontal
        suggestionBar.spacing = 8
        compositionLabel.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        compositionLabel.lineBreakMode = .byTruncatingHead
        compositionLabel.isAccessibilityElement = true
        compositionLabel.accessibilityLabel = "输入编码"
        compositionLabel.accessibilityIdentifier = "compositionCode"
        compositionLabel.setContentHuggingPriority(.required, for: .horizontal)
        compositionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        compositionLabel.isHidden = true
        suggestionBar.addArrangedSubview(compositionLabel)
        suggestionBar.addArrangedSubview(suggestionCollectionView)
        compositionLabel.widthAnchor.constraint(
            lessThanOrEqualTo: suggestionBar.widthAnchor, multiplier: 0.3
        ).isActive = true
        suggestionCollectionView.showsHorizontalScrollIndicator = false
        suggestionCollectionView.alwaysBounceHorizontal = true
        suggestionCollectionView.backgroundColor = .clear
        if #available(iOS 26.0, *) {
            // The keyboard host can apply scroll-edge blur over this short strip.
            // Keep candidates readable across its full height and at both ends.
            suggestionCollectionView.topEdgeEffect.isHidden = true
            suggestionCollectionView.bottomEdgeEffect.isHidden = true
            suggestionCollectionView.leftEdgeEffect.isHidden = true
            suggestionCollectionView.rightEdgeEffect.isHidden = true
        }
        suggestionCollectionView.dataSource = self
        suggestionCollectionView.delegate = self
        suggestionCollectionView.register(
            SuggestionCell.self,
            forCellWithReuseIdentifier: SuggestionCell.reuseIdentifier
        )
        suggestionCollectionView.heightAnchor.constraint(
            equalToConstant: Metrics.suggestionHeight
        ).isActive = true

        showQuickPunctuation()
    }

    private func configureKeyboardRows() {
        keyboardRowsStack.axis = .vertical
        keyboardRowsStack.spacing = Metrics.keyRowSpacing
        rebuildCharacterRows()
    }

    private func rebuildCharacterRows() {
        keyboardRowsStack.arrangedSubviews.forEach {
            keyboardRowsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        letterKeyButtons.removeAll(keepingCapacity: true)
        spaceButton = nil

        let rows: [[String]]
        switch layoutMode {
        case .letters:
            rows = [
                Array("qwertyuiop").map(String.init),
                Array("asdfghjkl").map(String.init),
                Array("zxcvbnm").map(String.init)
            ]
        case .numbers:
            // Chinese mode: writing punctuation is Chinese, functional symbols
            // stay half-width like the hardware-keyboard engine (ADR-008).
            rows = usesChineseSymbols ? [
                Array("1234567890").map(String.init),
                ["-", "/", "：", "；", "（", "）", "￥", "&", "@"],
                ["。", "，", "？", "！", "‘’", "“”"]
            ] : [
                Array("1234567890").map(String.init),
                ["-", "/", ":", ";", "(", ")", "$", "&", "@"],
                [".", ",", "?", "!", "'", "\""]
            ]
        case .symbols:
            rows = usesChineseSymbols ? [
                ["【", "】", "{", "}", "#", "%", "^", "*", "+", "="],
                ["_", "\\", "|", "~", "《", "》", "€", "£", "$"],
                ["·", "……", "，", "。", "？", "！"]
            ] : [
                ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
                ["_", "\\", "|", "~", "<", ">", "€", "£", "¥"],
                ["·", "…", ",", ".", "?", "!"]
            ]
        }

        if Metrics.isPad {
            keyboardRowsStack.addArrangedSubview(makePadFirstRow(rows[0]))
            keyboardRowsStack.addArrangedSubview(makePadSecondRow(rows[1]))
            keyboardRowsStack.addArrangedSubview(makePadThirdRow(rows[2]))
            keyboardRowsStack.addArrangedSubview(makePadUtilityRow())
        } else {
            keyboardRowsStack.addArrangedSubview(makeCharacterRow(rows[0]))
            keyboardRowsStack.addArrangedSubview(makeCharacterRow(rows[1], horizontalInset: 20))
            keyboardRowsStack.addArrangedSubview(makeThirdRow(rows[2]))
            keyboardRowsStack.addArrangedSubview(makeUtilityRow())
        }
        applyColors()
    }

    private func makeCharacterRow(_ titles: [String], horizontalInset: CGFloat = 0) -> UIView {
        let container = UIView()
        container.heightAnchor.constraint(equalToConstant: Metrics.keyHeight).isActive = true
        let row = equalWidthStack()
        titles.forEach { row.addArrangedSubview(makeCharacterKey($0)) }
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: horizontalInset),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -horizontalInset),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func makeThirdRow(_ titles: [String]) -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = Metrics.keySpacing
        row.heightAnchor.constraint(equalToConstant: Metrics.keyHeight).isActive = true

        if layoutMode == .letters {
            configureIconButton(shiftButton, symbol: isCapsLocked ? "capslock.fill" : (isShifted ? "shift.fill" : "shift"), accessibilityLabel: "大写", sound: .modifier)
            shiftButton.addTarget(self, action: #selector(toggleShift), for: .touchUpInside)
            row.addArrangedSubview(shiftButton)
        } else {
            let title = layoutMode == .numbers ? "#+=" : "123"
            row.addArrangedSubview(makeActionKey(title, accessibilityLabel: "切换符号", sound: .modifier, action: #selector(toggleSymbolPage)))
        }

        let characterStack = equalWidthStack()
        titles.forEach { characterStack.addArrangedSubview(makeCharacterKey($0)) }
        row.addArrangedSubview(characterStack)

        let backspace = makeIconKey(
            "delete.left",
            accessibilityLabel: "删除",
            sound: .delete,
            action: #selector(finishBackspace(_:))
        )
        configureBackspaceGestures(for: backspace)
        row.addArrangedSubview(backspace)
        NSLayoutConstraint.activate([
            row.arrangedSubviews[0].widthAnchor.constraint(equalToConstant: 46),
            backspace.widthAnchor.constraint(equalToConstant: 46)
        ])
        return row
    }

    private func makePadFirstRow(_ titles: [String]) -> UIView {
        makePadCharacterRow(
            titles,
            trailingButton: makeBackspaceKey(),
            trailingWidthMultiplier: 0.12
        )
    }

    private func makePadSecondRow(_ titles: [String]) -> UIView {
        makePadCharacterRow(
            titles,
            leadingWidthMultiplier: 0.05,
            trailingButton: makePadIconKey(
                "return",
                accessibilityLabel: "换行",
                action: #selector(insertNewline)
            ),
            trailingWidthMultiplier: 0.15
        )
    }

    private func makePadThirdRow(_ titles: [String]) -> UIView {
        let leftButton: UIButton
        let rightButton: UIButton
        if layoutMode == .letters {
            let symbol = isCapsLocked ? "capslock.fill" : (isShifted ? "shift.fill" : "shift")
            leftButton = makePadIconKey(symbol, accessibilityLabel: "大写", action: #selector(toggleShift))
            rightButton = makePadIconKey(symbol, accessibilityLabel: "大写", action: #selector(toggleShift))
        } else {
            let title = layoutMode == .numbers ? "#+=" : "123"
            leftButton = makePadTextKey(title, accessibilityLabel: "切换符号", action: #selector(toggleSymbolPage))
            rightButton = makePadTextKey(title, accessibilityLabel: "切换符号", action: #selector(toggleSymbolPage))
        }

        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = Metrics.keySpacing
        row.heightAnchor.constraint(equalToConstant: Metrics.keyHeight).isActive = true
        row.translatesAutoresizingMaskIntoConstraints = false

        let characterStack = equalWidthStack()
        titles.forEach { characterStack.addArrangedSubview(makeCharacterKey($0)) }
        if layoutMode == .letters {
            let punctuation = usesChineseSymbols ? ["，", "。"] : [",", "."]
            punctuation.forEach { characterStack.addArrangedSubview(makePunctuationKey($0)) }
        }

        row.addArrangedSubview(leftButton)
        row.addArrangedSubview(characterStack)
        row.addArrangedSubview(rightButton)
        NSLayoutConstraint.activate([
            leftButton.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.08),
            rightButton.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.08)
        ])
        return row
    }

    private func makePadCharacterRow(
        _ titles: [String],
        leadingWidthMultiplier: CGFloat = 0,
        trailingButton: UIButton? = nil,
        trailingWidthMultiplier: CGFloat = 0
    ) -> UIView {
        let container = UIView()
        container.heightAnchor.constraint(equalToConstant: Metrics.keyHeight).isActive = true

        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = Metrics.keySpacing
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        if leadingWidthMultiplier > 0 {
            let spacer = UIView()
            row.addArrangedSubview(spacer)
            spacer.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: leadingWidthMultiplier).isActive = true
        }

        let characters = equalWidthStack()
        titles.forEach { characters.addArrangedSubview(makeCharacterKey($0)) }
        row.addArrangedSubview(characters)

        if let trailingButton {
            row.addArrangedSubview(trailingButton)
            trailingButton.widthAnchor.constraint(
                equalTo: row.widthAnchor,
                multiplier: trailingWidthMultiplier
            ).isActive = true
        }
        return container
    }

    private func makeBackspaceKey() -> UIButton {
        let backspace = makePadIconKey(
            "delete.left",
            accessibilityLabel: "删除",
            sound: .delete,
            action: #selector(finishBackspace(_:))
        )
        configureBackspaceGestures(for: backspace)
        return backspace
    }

    private func configureBackspaceGestures(for button: UIButton) {
        button.addTarget(self, action: #selector(beginBackspace(_:)), for: .touchDown)
        for event: UIControl.Event in [.touchUpOutside, .touchCancel, .touchDragExit] {
            button.addTarget(self, action: #selector(stopRepeatingBackspace), for: event)
        }
        guard let backspace = button as? KeyboardButton else { return }
        backspace.onTouchesBegan = { [weak self] touch in
            guard let self else { return }
            let point = touch.location(in: self.view)
            self.backspaceSwipeConsumedTouch = false
            self.backspaceSwipeState.begin(
                x: Double(point.x),
                y: Double(point.y),
                isComposing: self.hasActiveEngineComposition
            )
        }
        backspace.onTouchesMoved = { [weak self] touch in
            guard let self else { return }
            let point = touch.location(in: self.view)
            let action = self.backspaceSwipeState.move(
                x: Double(point.x),
                y: Double(point.y),
                isComposing: self.hasActiveEngineComposition
            )
            if action == .clearComposing {
                self.handleBackspaceSwipeLeftClear()
            }
        }
        backspace.onTouchesEnded = { [weak self] _ in
            guard let self else { return }
            self.backspaceSwipeConsumedTouch = self.backspaceSwipeState.end()
        }
        backspace.onTouchesCancelled = { [weak self] _ in
            guard let self else { return }
            self.backspaceSwipeState.cancel()
            self.backspaceSwipeConsumedTouch = false
            self.stopRepeatingBackspace()
        }
    }

    private func makeUtilityRow() -> UIStackView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = Metrics.keySpacing
        row.heightAnchor.constraint(equalToConstant: Metrics.utilityKeyHeight).isActive = true

        let modeTitle = layoutMode == .letters ? "123" : "ABC"
        configureTextButton(modeButton, title: modeTitle, accessibilityLabel: layoutMode == .letters ? "数字键盘" : "字母键盘", sound: .modifier)
        modeButton.addTarget(self, action: #selector(toggleLayoutMode), for: .touchUpInside)
        let space = makeSpaceKey()
        let returnButton = makeIconKey("return", accessibilityLabel: "换行", sound: .modifier, action: #selector(insertNewline))

        row.addArrangedSubview(modeButton)
        row.addArrangedSubview(space)
        row.addArrangedSubview(returnButton)
        NSLayoutConstraint.activate([
            modeButton.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.24, constant: -4),
            returnButton.widthAnchor.constraint(equalTo: modeButton.widthAnchor)
        ])
        return row
    }

    private func makePadUtilityRow() -> UIStackView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = Metrics.keySpacing
        row.heightAnchor.constraint(equalToConstant: Metrics.utilityKeyHeight).isActive = true

        let modeTitle = layoutMode == .letters ? "123" : "ABC"
        configureTextButton(modeButton, title: modeTitle, accessibilityLabel: layoutMode == .letters ? "数字键盘" : "字母键盘", sound: .modifier)
        modeButton.addTarget(self, action: #selector(toggleLayoutMode), for: .touchUpInside)
        styleFunctionKey(modeButton)

        let inputModeButton = KeyboardButton(type: .system)
        configureIconButton(inputModeButton, symbol: "globe", accessibilityLabel: "切换输入法", sound: .modifier)
        styleFunctionKey(inputModeButton)
        inputModeButton.addTarget(
            self,
            action: #selector(handleInputModeList(from:with:)),
            for: .allTouchEvents
        )

        let space = makeSpaceKey()
        let modeShortcut = makePadTextKey(
            modeTitle,
            accessibilityLabel: layoutMode == .letters ? "数字键盘" : "字母键盘",
            action: #selector(toggleLayoutMode)
        )
        let dismissButton = makePadIconKey(
            "keyboard.chevron.compact.down",
            accessibilityLabel: "收起键盘",
            action: #selector(dismissKeyboard)
        )

        row.addArrangedSubview(inputModeButton)
        row.addArrangedSubview(modeButton)
        row.addArrangedSubview(space)
        row.addArrangedSubview(modeShortcut)
        row.addArrangedSubview(dismissButton)
        NSLayoutConstraint.activate([
            inputModeButton.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.09),
            modeButton.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.09),
            modeShortcut.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.13),
            dismissButton.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.13)
        ])
        return row
    }

    private func makeSpaceKey() -> UIButton {
        let space = makeActionKey("", accessibilityLabel: "空格", sound: .input, action: #selector(space))
        if let spaceKey = space as? KeyboardButton {
            spaceButton = spaceKey
            spaceTrackpadLabel.text = "‹  移动光标  ›"
            spaceTrackpadLabel.font = .systemFont(ofSize: 12, weight: .medium)
            spaceTrackpadLabel.textAlignment = .center
            spaceTrackpadLabel.alpha = 0
            spaceTrackpadLabel.isUserInteractionEnabled = false
            spaceTrackpadLabel.isAccessibilityElement = false
            spaceTrackpadLabel.translatesAutoresizingMaskIntoConstraints = false
            spaceTrackpadLabel.removeFromSuperview()
            spaceKey.addSubview(spaceTrackpadLabel)
            NSLayoutConstraint.activate([
                spaceTrackpadLabel.centerXAnchor.constraint(equalTo: spaceKey.centerXAnchor),
                spaceTrackpadLabel.centerYAnchor.constraint(equalTo: spaceKey.centerYAnchor)
            ])
            spaceKey.onTouchesBegan = { [weak self] touch in
                guard let self else { return }
                let point = touch.location(in: self.view)
                self.spaceTrackpadConsumedTouch = false
                // Only activate cursor trackpad when not actively composing so
                // marked text in host apps is never corrupted.
                let canActivate = !self.hasActiveEngineComposition && !self.isHostSettling
                self.spaceTrackpadState.begin(
                    x: Double(point.x),
                    y: Double(point.y),
                    canActivate: canActivate
                )
            }
            spaceKey.onTouchesMoved = { [weak self] touch in
                guard let self else { return }
                let point = touch.location(in: self.view)
                let update = self.spaceTrackpadState.move(
                    x: Double(point.x),
                    y: Double(point.y)
                )
                if update.didActivate {
                    self.setSpaceTrackpadVisualActive(true)
                    self.dismissClipboardCapsule()
                    self.endPredictions()
                    self.selectionFeedbackGenerator?.prepare()
                }
                if update.characterSteps != 0 {
                    self.stepCursor(by: update.characterSteps)
                }
            }
            spaceKey.onTouchesEnded = { [weak self] _ in
                guard let self else { return }
                let consumed = self.spaceTrackpadState.end()
                self.spaceTrackpadConsumedTouch = consumed
                if consumed {
                    self.setSpaceTrackpadVisualActive(false)
                }
            }
            spaceKey.onTouchesCancelled = { [weak self] _ in
                guard let self else { return }
                self.spaceTrackpadState.cancel()
                self.spaceTrackpadConsumedTouch = false
                self.setSpaceTrackpadVisualActive(false)
            }
        }
        asciiButton.removeTarget(nil, action: nil, for: .allEvents)
        asciiButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .regular)
        asciiButton.accessibilityLabel = "切换中英文"
        asciiButton.keySound = .modifier
        configureTouchFeedback(for: asciiButton)
        asciiButton.addTarget(self, action: #selector(toggleASCII), for: .touchUpInside)
        asciiButton.translatesAutoresizingMaskIntoConstraints = false
        space.addSubview(asciiButton)
        NSLayoutConstraint.activate([
            asciiButton.trailingAnchor.constraint(equalTo: space.trailingAnchor, constant: -4),
            asciiButton.bottomAnchor.constraint(equalTo: space.bottomAnchor, constant: -2),
            asciiButton.widthAnchor.constraint(equalToConstant: 42),
            asciiButton.heightAnchor.constraint(equalToConstant: 32)
        ])
        return space
    }

    private func setSpaceTrackpadVisualActive(_ active: Bool) {
        guard let space = spaceButton else { return }
        if active {
            space.resetPressedAppearance()
        }
        let dark = usesDarkAppearance
        let apply = {
            space.backgroundColor = active
                ? KeyboardPalette.highlightFill(dark: dark)
                : self.keyBackgroundColor
            self.spaceTrackpadLabel.textColor = KeyboardPalette.highlightText(dark: dark)
            self.spaceTrackpadLabel.alpha = active ? 1 : 0
            self.asciiButton.alpha = active ? 0.25 : 1
        }
        if UIAccessibility.isReduceMotionEnabled {
            apply()
        } else {
            UIView.animate(
                withDuration: 0.12,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction],
                animations: apply
            )
        }
    }

    private func stepCursor(by steps: Int) {
        guard steps != 0 else { return }
        let direction = steps > 0 ? 1 : -1
        for _ in 0..<abs(steps) {
            writeHost {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: direction)
            }
            playSelectionFeedback()
        }
    }

    private var shouldDisplayDoublePinyinHints: Bool {
        XiaoheKeycapHints.shouldShowHints(
            schema: activeSchema,
            isASCIIMode: !usesChineseSymbols,
            isLettersLayout: layoutMode == .letters,
            isShifted: isShifted,
            isEnabled: showDoublePinyinHintsPreference
        )
    }

    private func updateDoublePinyinHintsVisibility() {
        let show = shouldDisplayDoublePinyinHints
        let color = KeyboardPalette.keycapHintText(dark: usesDarkAppearance)
        for button in letterKeyButtons {
            button.alignsTitleForCornerHints = show
            if show, let key = button.keyIdentifier, let hint = XiaoheKeycapHints.hint(for: key) {
                button.setCornerHint(hint, color: color, isPad: Metrics.isPad)
            } else {
                button.setCornerHint(nil, color: color, isPad: Metrics.isPad)
            }
        }
    }

    private func equalWidthStack() -> UIStackView {
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = Metrics.keySpacing
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func makeCharacterKey(_ title: String) -> UIButton {
        let visibleTitle = isShifted && layoutMode == .letters ? title.uppercased() : title
        let button = makeActionKey(visibleTitle, accessibilityLabel: visibleTitle, action: #selector(keyPressed(_:)))
        if layoutMode == .letters, let keyButton = button as? KeyboardButton {
            keyButton.keyIdentifier = title.lowercased()
            letterKeyButtons.append(keyButton)
            keyButton.alignsTitleForCornerHints = shouldDisplayDoublePinyinHints
            if shouldDisplayDoublePinyinHints, let hint = XiaoheKeycapHints.hint(for: title) {
                keyButton.setCornerHint(
                    hint,
                    color: KeyboardPalette.keycapHintText(dark: usesDarkAppearance),
                    isPad: Metrics.isPad
                )
            }
        }
        return button
    }

    private func makeActionKey(
        _ title: String,
        accessibilityLabel: String,
        sound: KeyboardKeySound = .input,
        action: Selector
    ) -> UIButton {
        let button = KeyboardButton(type: .system)
        configureTextButton(button, title: title, accessibilityLabel: accessibilityLabel, sound: sound)
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    private func makeIconKey(
        _ symbol: String,
        accessibilityLabel: String,
        sound: KeyboardKeySound = .input,
        action: Selector
    ) -> UIButton {
        let button = KeyboardButton(type: .system)
        configureIconButton(button, symbol: symbol, accessibilityLabel: accessibilityLabel, sound: sound)
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    private func makePadTextKey(
        _ title: String,
        accessibilityLabel: String,
        sound: KeyboardKeySound = .modifier,
        action: Selector
    ) -> UIButton {
        let button = makeActionKey(title, accessibilityLabel: accessibilityLabel, sound: sound, action: action)
        styleFunctionKey(button)
        return button
    }

    private func makePadIconKey(
        _ symbol: String,
        accessibilityLabel: String,
        sound: KeyboardKeySound = .modifier,
        action: Selector
    ) -> UIButton {
        let button = makeIconKey(symbol, accessibilityLabel: accessibilityLabel, sound: sound, action: action)
        styleFunctionKey(button)
        return button
    }

    private func makePunctuationKey(_ punctuation: String) -> UIButton {
        makeActionKey(punctuation, accessibilityLabel: punctuation, action: #selector(insertPunctuationKey(_:)))
    }

    private func configureTextButton(
        _ button: UIButton,
        title: String,
        accessibilityLabel: String,
        sound: KeyboardKeySound = .input
    ) {
        button.removeTarget(nil, action: nil, for: .allEvents)
        button.setTitle(title, for: .normal)
        button.setImage(nil, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: title.count > 2 ? 18 : 23, weight: .regular)
        (button as? KeyboardButton)?.keySound = sound
        styleKey(button)
        configureTouchFeedback(for: button)
        button.accessibilityLabel = accessibilityLabel
    }

    private func configureIconButton(
        _ button: UIButton,
        symbol: String,
        accessibilityLabel: String,
        sound: KeyboardKeySound = .input
    ) {
        button.removeTarget(nil, action: nil, for: .allEvents)
        let configuration = UIImage.SymbolConfiguration(pointSize: 21, weight: .regular)
        button.setTitle(nil, for: .normal)
        button.setImage(UIImage(systemName: symbol, withConfiguration: configuration), for: .normal)
        (button as? KeyboardButton)?.keySound = sound
        styleKey(button)
        configureTouchFeedback(for: button)
        button.accessibilityLabel = accessibilityLabel
    }

    private func styleKey(_ button: UIButton) {
        button.tintColor = keyForegroundColor
        button.setTitleColor(keyForegroundColor, for: .normal)
        button.backgroundColor = keyBackgroundColor
        button.layer.cornerRadius = Metrics.keyCornerRadius
        button.layer.cornerCurve = .continuous
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = usesDarkAppearance ? 0 : 0.16
        button.layer.shadowRadius = 0
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    private func styleFunctionKey(_ button: UIButton) {
        button.tag = Self.functionKeyTag
        styleKey(button)
        button.backgroundColor = functionKeyBackgroundColor
    }

    private func applyColors() {
        let isDark = usesDarkAppearance
        guard isDark != appliedDarkAppearance else { return }
        appliedDarkAppearance = isDark
        view.backgroundColor = .clear
        compositionLabel.textColor = keyForegroundColor.withAlphaComponent(0.7)
        suggestionCollectionView.backgroundColor = .clear
        suggestionCollectionView.reloadData()
        applyClipboardCapsuleColors(dark: isDark)
        let hintColor = KeyboardPalette.keycapHintText(dark: isDark)
        findButtons(in: keyboardRowsStack).forEach { button in
            if button === asciiButton {
                button.tintColor = keyForegroundColor
                button.setTitleColor(keyForegroundColor, for: .normal)
                button.backgroundColor = .clear
                button.layer.shadowOpacity = 0
            } else if button.tag == Self.functionKeyTag {
                styleFunctionKey(button)
            } else {
                styleKey(button)
            }
            if let keyButton = button as? KeyboardButton {
                keyButton.updateCornerHintColor(hintColor)
            }
        }
        if spaceTrackpadState.isActive {
            setSpaceTrackpadVisualActive(true)
        }
    }

    private func findButtons(in view: UIView) -> [UIButton] {
        view.subviews.flatMap { child -> [UIButton] in
            let current = child as? UIButton
            return (current.map { [$0] } ?? []) + findButtons(in: child)
        }
    }

    /// Many hosts report `.default`; the system then draws the keyboard to
    /// match the trait collection, so follow it instead of assuming light.
    private var usesDarkAppearance: Bool {
        switch textDocumentProxy.keyboardAppearance {
        case .dark: true
        case .light: false
        default: traitCollection.userInterfaceStyle == .dark
        }
    }

    private var keyBackgroundColor: UIColor {
        usesDarkAppearance
            ? UIColor(red: 0.38, green: 0.39, blue: 0.42, alpha: 1)
            : .white
    }

    private var keyForegroundColor: UIColor {
        usesDarkAppearance ? .white : .black
    }

    private var functionKeyBackgroundColor: UIColor {
        usesDarkAppearance
            ? UIColor(red: 0.28, green: 0.29, blue: 0.32, alpha: 1)
            : UIColor(red: 0.91, green: 0.92, blue: 0.94, alpha: 1)
    }

    private var usesChineseSymbols: Bool {
        session?.option("ascii_mode") != true
    }

    private func showQuickPunctuation() {
        let punctuationKeys: [String] = usesChineseSymbols
            ? ["，", "。", "？", "！", "、", "……"]
            : [",", ".", "?", "!", "\\", "…"]
        suggestionItems = punctuationKeys.map(SuggestionItem.punctuation)
        hasMoreCandidateItems = false
        reloadSuggestions(resetPosition: true)
    }

    /// Likely next words after `text`, or the quick punctuation when there are
    /// none (for example after English or a raw code).
    private func showPredictions(after text: String) {
        let next = KeyboardPreferences.inputPrediction ? predictedWords(after: text) : []
        guard !next.isEmpty else { return showQuickPunctuation() }
        predictionContext = String(text.suffix(4))
        suggestionItems = next.map(SuggestionItem.prediction)
        hasMoreCandidateItems = false
        reloadSuggestions(resetPosition: true)
    }

    /// The user's own pairs lead: words used twice or more come first, a word
    /// used once joins after the two best bundled ones, so one stray pair
    /// does not take over.
    private func predictedWords(after text: String) -> [String] {
        let learned = learnedPredictions?.predictions(after: text) ?? []
        var words = learned.filter { $0.count >= 2 }.map(\.text)
        var rest = predictions?.predictions(after: text) ?? []
        rest.insert(contentsOf: learned.filter { $0.count < 2 }.map(\.text), at: min(2, rest.count))
        for word in rest where !words.contains(word) { words.append(word) }
        return Array(words.prefix(10))
    }

    /// Learns `commit` as following the previous commit, unless something
    /// else was typed in between.
    private func learnCommit(_ commit: String) {
        if KeyboardPreferences.inputPrediction, let previous = lastCommittedWord {
            learnedPredictions?.record(after: previous, next: commit)
        }
        lastCommittedWord = commit
    }

    /// Text typed past the bar (a space, a symbol, Backspace) ends the run of
    /// commits and makes the predictions stale.
    private func endPredictions() {
        lastCommittedWord = nil
        guard case .prediction? = suggestionItems.first else { return }
        showQuickPunctuation()
    }

    private func showCandidates(
        _ candidates: [CandidateSnapshot],
        resetPosition: Bool
    ) {
        let oldCount = suggestionItems.count
        suggestionItems = candidates.map(SuggestionItem.candidate)
        if !resetPosition, candidates.count > oldCount {
            suggestionCollectionView.insertItems(at: (oldCount..<candidates.count).map { IndexPath(item: $0, section: 0) })
        } else {
            reloadSuggestions(resetPosition: resetPosition)
        }
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        _ = collectionView
        _ = section
        return suggestionItems.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: SuggestionCell.reuseIdentifier,
            for: indexPath
        ) as! SuggestionCell
        let item = suggestionItems[indexPath.item]
        let selected: Bool
        if case .candidate = item { selected = indexPath.item == highlightedCandidateIndex }
        else { selected = false }
        switch item {
        case .punctuation(let text):
            cell.label.attributedText = nil
            cell.label.text = text
            cell.label.font = .systemFont(ofSize: 21)
            cell.accessibilityLabel = text
        case .candidate(let candidate):
            cell.label.attributedText = candidateTitle(candidate, selected: selected)
            cell.accessibilityLabel = "候选词 \(candidate.text)"
        case .prediction(let text):
            cell.label.attributedText = nil
            cell.label.text = text
            cell.label.font = .systemFont(ofSize: 19)
            cell.accessibilityLabel = "联想词 \(text)"
        case .status(let text):
            cell.label.attributedText = nil
            cell.label.text = text
            cell.label.font = .systemFont(ofSize: 15, weight: .medium)
            cell.accessibilityLabel = text
        }
        if case .candidate = item {} else { cell.label.textColor = keyForegroundColor }
        cell.contentView.backgroundColor = selected ? selectedCandidateBackgroundColor : .clear
        cell.contentView.layer.cornerRadius = selected ? 6 : 0
        cell.contentView.layer.cornerCurve = .continuous
        cell.accessibilityTraits = selected ? [.button, .selected] : .button
        cell.isAccessibilityElement = true
        if case .status = item { cell.accessibilityTraits = .staticText }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        dismissClipboardCapsule()
        switch suggestionItems[indexPath.item] {
        case .punctuation(let punctuation):
            playKeyFeedback()
            insertPunctuation(punctuation)
        case .candidate:
            let selected = session?.selectCandidate(
                atAbsoluteIndex: indexPath.item,
                generation: candidateQueryGeneration
            ) ?? false
            if selected { playKeyFeedback() }
            refresh()
        case .prediction(let text):
            playKeyFeedback()
            commitToHost(text)
            learnCommit(text)
            showPredictions(after: predictionContext + text)
        case .status:
            break
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        _ = collectionViewLayout
        let textWidth: CGFloat
        switch suggestionItems[indexPath.item] {
        case .punctuation(let value):
            textWidth = (value as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 21)]).width
        case .status(let value):
            textWidth = (value as NSString).size(withAttributes: [
                .font: UIFont.systemFont(ofSize: 15, weight: .medium)
            ]).width
        case .candidate(let value):
            textWidth = candidateTitle(value, selected: false).size().width
        case .prediction(let value):
            textWidth = (value as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 19)]).width
        }
        return CGSize(width: max(44, ceil(textWidth) + 20), height: Metrics.suggestionHeight)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        _ = cell
        guard hasMoreCandidateItems, !candidateLoadScheduled,
              indexPath.item >= max(0, suggestionItems.count - 8)
        else { return }
        candidateLoadScheduled = true
        let generation = candidateQueryGeneration
        let currentSession = session
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.candidateLoadScheduled = false
            guard self.session === currentSession, self.candidateQueryGeneration == generation else { return }
            _ = self.session?.loadMoreCandidates(generation: generation)
            self.refresh()
        }
    }

    private func showStatus(_ message: String) {
        suggestionItems = [.status(message)]
        hasMoreCandidateItems = false
        reloadSuggestions(resetPosition: true)
    }

    private func reloadSuggestions(resetPosition: Bool) {
        suggestionCollectionView.reloadData()
        if resetPosition, !suggestionItems.isEmpty {
            suggestionCollectionView.setContentOffset(.zero, animated: false)
        }
    }

    private var effectiveContextBeforeInput: String {
        (textDocumentProxy.documentContextBeforeInput ?? "") + pendingCommit
    }

    private func applyTargetLayoutIfNeeded(_ target: KeyboardSmartInput.TargetLayout?) {
        guard let target else { return }
        let desired: LayoutMode = (target == .letters) ? .letters : .numbers
        guard layoutMode != desired else { return }
        layoutMode = desired
        rebuildCharacterRows()
    }

    private func insertDirectResult(_ result: KeyboardSmartInput.DirectInputResult) {
        commitToHost(result.text, cursorBack: result.cursorBack)
        if result.cursorBack == 0 {
            session?.noteHostText(result.text)
        } else {
            session?.noteHostText("")
        }
    }

    private func insertPunctuation(_ punctuation: String) {
        dismissClipboardCapsule()
        let route = KeyboardSmartInput.routeToEngine(
            keyTitle: punctuation,
            usesChineseSymbols: usesChineseSymbols,
            hasActiveComposition: hasActiveEngineComposition,
            activeComposition: activeCompositionText,
            isSymbolsLayout: layoutMode == .symbols
        )
        if case .keyCode(let keyCode, let targetLayout) = route,
           session?.process(keyCode: keyCode) == true {
            applyTargetLayoutIfNeeded(targetLayout)
            refresh()
            return
        }
        let transformed = KeyboardSmartInput.transformDirectInput(
            rawText: punctuation,
            contextBeforeInput: effectiveContextBeforeInput,
            usesChineseSymbols: usesChineseSymbols,
            autoPairPunctuation: autoPairPunctuationPreference
        )
        insertDirectResult(transformed)
        endPredictions()
    }

    @objc private func insertPunctuationKey(_ sender: UIButton) {
        guard let punctuation = sender.currentTitle else { return }
        insertPunctuation(punctuation)
    }

    /// Candidate text with its comment set smaller and dimmer, so the code hint
    /// never competes with the word itself.
    private func candidateTitle(_ candidate: CandidateSnapshot, selected: Bool) -> NSAttributedString {
        let title = NSMutableAttributedString(string: candidate.text, attributes: [
            .font: UIFont.systemFont(ofSize: 19),
            .foregroundColor: selected ? KeyboardPalette.highlightText(dark: usesDarkAppearance) : keyForegroundColor
        ])
        if let comment = candidate.comment, !comment.isEmpty {
            title.append(NSAttributedString(string: " " + comment, attributes: [
                .font: UIFont.systemFont(ofSize: 13),
                .foregroundColor: KeyboardPalette.secondaryText(dark: usesDarkAppearance),
                .baselineOffset: 1
            ]))
        }
        return title
    }

    private var selectedCandidateBackgroundColor: UIColor {
        KeyboardPalette.highlightFill(dark: usesDarkAppearance)
    }

    @objc private func keyPressed(_ sender: UIButton) {
#if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            logger.notice("KeyboardPerf key totalMs=\((ProcessInfo.processInfo.systemUptime - started) * 1000, privacy: .public) engineReady=\(self.session != nil, privacy: .public)")
        }
#endif
        guard let title = sender.currentTitle else { return }
        dismissClipboardCapsule()
        guard layoutMode == .letters else {
            let route = KeyboardSmartInput.routeToEngine(
                keyTitle: title,
                usesChineseSymbols: usesChineseSymbols,
                hasActiveComposition: hasActiveEngineComposition,
                activeComposition: activeCompositionText,
                isSymbolsLayout: layoutMode == .symbols
            )
            if case .keyCode(let keyCode, let targetLayout) = route,
               session?.process(keyCode: keyCode) == true {
                applyTargetLayoutIfNeeded(targetLayout)
                refresh()
                return
            }
            let transformed = KeyboardSmartInput.transformDirectInput(
                rawText: title,
                contextBeforeInput: effectiveContextBeforeInput,
                usesChineseSymbols: usesChineseSymbols,
                autoPairPunctuation: autoPairPunctuationPreference
            )
            insertDirectResult(transformed)
            endPredictions()
            return
        }
        guard let value = title.lowercased().first else { return }
        let output = isShifted ? String(value).uppercased() : String(value)
        if isShifted {
            if hasActiveEngineComposition,
               activeCompositionText.hasPrefix("="),
               let scalar = output.unicodeScalars.first,
               session?.process(keyCode: Int32(bitPattern: scalar.value),
                                modifierMask: InputEngineModifierMask.shift) == true {
                if !isCapsLocked {
                    isShifted = false
                    lastShiftTapUptime = nil
                    rebuildCharacterRows()
                }
                refresh()
                return
            }
            // Shifted letters are literal English input even while the Chinese
            // engine has an active composition; do not feed them as pinyin.
            if hasActiveEngineComposition, session?.process(keyCode: 0xFF0D) == true {
                refresh()
            }
            textDocumentProxy.insertText(output)
            session?.noteHostText(output)
            endPredictions()
            if !isCapsLocked {
                isShifted = false
                lastShiftTapUptime = nil
                rebuildCharacterRows()
            }
            return
        }
        let keyCode = Int32(output.utf8.first ?? 0)
        let handled = session?.process(keyCode: keyCode) ?? false
        if !handled {
            textDocumentProxy.insertText(output)
            session?.noteHostText(output)
            endPredictions()
        }
        if isShifted {
            isShifted = false
            lastShiftTapUptime = nil
            rebuildCharacterRows()
        }
        if handled { refresh() }
    }

    @objc private func space() {
        if spaceTrackpadConsumedTouch {
            spaceTrackpadConsumedTouch = false
            return
        }
        dismissClipboardCapsule()
        let handled = session?.process(keyCode: 0x20) ?? false
        if !handled {
            textDocumentProxy.insertText(" ")
            endPredictions()
        }
        if handled { refresh() }
    }

    @objc private func beginBackspace(_ sender: UIButton) {
        _ = sender
        stopRepeatingBackspace()
        dismissClipboardCapsule()
        if hasActiveEngineComposition {
            // Defer initial single-char deletion while composing so a leftward
            // swipe can clear the entire composing buffer cleanly in one action.
            backspaceHandledOnTouchDown = false
        } else {
            backspaceHandledOnTouchDown = true
            deleteBackwardOnce()
        }

        let timer = Timer(timeInterval: 0.055, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backspaceHandledOnTouchDown = true
                let hasDeletableContent = self.hasActiveEngineComposition || self.textDocumentProxy.hasText
                if hasDeletableContent {
                    self.playKeySound(.delete)
                }
                self.deleteBackwardOnce()
            }
        }
        timer.fireDate = Date().addingTimeInterval(0.22)
        RunLoop.main.add(timer, forMode: .common)
        backspaceRepeatTimer = timer
    }

    @objc private func finishBackspace(_ sender: UIButton) {
        _ = sender
        let consumedBySwipe = backspaceSwipeConsumedTouch
        backspaceSwipeConsumedTouch = false
        if !consumedBySwipe && !backspaceHandledOnTouchDown {
            deleteBackwardOnce()
        }
        stopRepeatingBackspace()
        backspaceHandledOnTouchDown = false
    }

    private func handleBackspaceSwipeLeftClear() {
        stopRepeatingBackspace()
        backspaceHandledOnTouchDown = true
        guard hasActiveEngineComposition else { return }
        clearComposingBuffer()
        playKeySound(.delete)
        playMediumImpactFeedback()
    }

    private func clearComposingBuffer() {
        guard hasActiveEngineComposition else { return }
        session?.clearComposition()
        hasActiveEngineComposition = false
        activeCompositionText = ""
        updateCompositionDisplay("")
        if session != nil { showQuickPunctuation() }
    }

    @objc private func stopRepeatingBackspace() {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }

    private func deleteBackwardOnce() {
        if hasActiveEngineComposition,
           session?.process(keyCode: 0xFF08) == true {
            refresh()
        } else {
            textDocumentProxy.deleteBackward()
            endPredictions()
        }
    }

    @objc private func insertNewline() {
        dismissClipboardCapsule()
        let handled = session?.process(keyCode: 0xFF0D) ?? false
        refresh()
        if !handled {
            textDocumentProxy.insertText("\n")
            endPredictions()
        }
    }

    @objc private func toggleASCII() {
        guard let session else { return }
        // Finish the visible code before entering literal English input.
        if hasActiveEngineComposition, session.process(keyCode: 0xFF0D) {
            refresh()
        }
        _ = session.setOption("ascii_mode", enabled: session.option("ascii_mode") != true)
        if layoutMode != .letters { rebuildCharacterRows() }
        refresh()
    }

    @objc private func toggleShift() {
        let now = ProcessInfo.processInfo.systemUptime
        let isDoubleTap = lastShiftTapUptime.map {
            now - $0 <= Self.shiftDoubleTapInterval
        } ?? false
        lastShiftTapUptime = now
        if isCapsLocked {
            isCapsLocked = false
            isShifted = false
        } else if isDoubleTap {
            isCapsLocked = true
            isShifted = true
        } else {
            isShifted = true
        }
        rebuildCharacterRows()
    }

    @objc private func toggleLayoutMode() {
        layoutMode = layoutMode == .letters ? .numbers : .letters
        isShifted = false
        isCapsLocked = false
        lastShiftTapUptime = nil
        rebuildCharacterRows()
    }

    @objc private func toggleSymbolPage() {
        layoutMode = layoutMode == .numbers ? .symbols : .numbers
        rebuildCharacterRows()
    }

    private func configureKeyFeedback() {
        if #available(iOS 17.5, *) {
            keyFeedbackGenerator = UIImpactFeedbackGenerator(style: .medium, view: view)
            selectionFeedbackGenerator = UISelectionFeedbackGenerator(view: view)
        } else {
            keyFeedbackGenerator = UIImpactFeedbackGenerator(style: .medium)
            selectionFeedbackGenerator = UISelectionFeedbackGenerator()
        }
        keyFeedbackGenerator?.prepare()
        selectionFeedbackGenerator?.prepare()
    }

    private func playSelectionFeedback() {
        let intensity = cachedHapticIntensity
        guard intensity > 0 else { return }
        selectionFeedbackGenerator?.selectionChanged()
        selectionFeedbackGenerator?.prepare()
    }

    private func playMediumImpactFeedback() {
        let intensity = cachedHapticIntensity
        guard intensity > 0 else { return }
        keyFeedbackGenerator?.impactOccurred(intensity: min(1.0, max(intensity, 0.75)))
        keyFeedbackGenerator?.prepare()
    }

    private func configureTouchFeedback(for button: UIButton) {
        // Bind once during configuration; restyling must preserve other touch-down actions.
        let feedbackAction = NSStringFromSelector(#selector(keyTouchDown(_:)))
        let alreadyBound = button.actions(forTarget: self, forControlEvent: .touchDown)?
            .contains(feedbackAction) == true
        if !alreadyBound {
            button.addTarget(self, action: #selector(keyTouchDown(_:)), for: .touchDown)
        }
    }

    @objc private func keyTouchDown(_ sender: UIButton) {
        let sound = (sender as? KeyboardButton)?.keySound ?? .input
        playKeyFeedback(sound)
    }

    private func playKeyFeedback(_ sound: KeyboardKeySound = .input) {
#if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            logger.notice("KeyboardPerf feedbackMs=\((ProcessInfo.processInfo.systemUptime - started) * 1000, privacy: .public)")
        }
#endif
        #if CANDIDATE_UI_TEST
        testFeedbackCount += 1
        #endif
        playKeySound(sound)
        let intensity = cachedHapticIntensity
        guard intensity > 0 else { return }
        keyFeedbackGenerator?.impactOccurred(intensity: intensity)
        keyFeedbackGenerator?.prepare()
    }

    private func playKeySound(_ sound: KeyboardKeySound) {
        #if CANDIDATE_UI_TEST
        guard testKeySoundEnabled else { return }
        testPlayedSounds.append(sound)
        #else
        _ = sound
        guard cachedKeySoundEnabled else { return }
        // Route through UIInputViewAudioFeedback so iOS respects the user's
        // Keyboard Clicks preference and Silent/Mute state across iPhone and iPad.
        UIDevice.current.playInputClick()
        #endif
    }

    private func refresh() {
#if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            logger.notice("KeyboardPerf refreshMs=\((ProcessInfo.processInfo.systemUptime - started) * 1000, privacy: .public)")
        }
#endif
        guard let session else {
            if startupErrorDescription != nil {
                showStatus("引擎不可用")
            }
            asciiButton.setTitle("中", for: .normal)
            return
        }
        guard let snapshot = try? session.readSnapshot() else { return }
        // Only committed text crosses into the host. Publish it before the
        // next local composition: automatic commits can include both.
        if let commit = snapshot.commitText, !commit.isEmpty {
            #if CANDIDATE_UI_TEST
            testLastCommit = commit
            #endif
            // Commit before marking any code that continues after it (for
            // example 比如 + n from "birun").
            commitToHost(commit, cursorBack: snapshot.commitCursorBack)
            learnCommit(commit)
        }
        asciiButton.setTitle(snapshot.status.isASCIIMode ? "英" : "中", for: .normal)
        asciiButton.accessibilityValue = snapshot.status.isASCIIMode ? "英文模式" : "中文模式"
        updateDoublePinyinHintsVisibility()

        let composition = snapshot.composition?.text ?? ""
        activeCompositionText = composition
        hasActiveEngineComposition = !composition.isEmpty
        let isNewQuery = candidateQueryGeneration != snapshot.menu.queryGeneration
        candidateQueryGeneration = snapshot.menu.queryGeneration
        hasMoreCandidateItems = snapshot.menu.hasMoreCandidates
        highlightedCandidateIndex = snapshot.menu.highlightedIndex
        let candidates = snapshot.menu.candidates
        updateCompositionDisplay(composition)
        if composition.isEmpty && candidates.isEmpty {
            if let commit = snapshot.commitText, !commit.isEmpty {
                showPredictions(after: commit)
            } else {
                showQuickPunctuation()
            }
        } else {
            showCandidates(candidates, resetPosition: isNewQuery)
        }
    }

    private func updateCompositionDisplay(_ text: String) {
        compositionLabel.text = usesInlineComposition ? nil : text
        compositionLabel.accessibilityValue = text
        compositionLabel.isHidden = usesInlineComposition || text.isEmpty
        setMarkedComposition(usesInlineComposition ? text : "")
    }

    /// Mirrors the code into the host as marked text, like the system keyboards.
    /// An empty string removes it without committing: `unmarkText()` would leave
    /// the code in the document and cost the user an extra Backspace.
    private func setMarkedComposition(_ text: String) {
        if isHostSettling {
            pendingMarkedComposition = text
            return
        }
        pendingMarkedComposition = nil
        guard text != markedComposition else { return }
        writeHost {
            textDocumentProxy.setMarkedText(
                text,
                selectedRange: NSRange(location: (text as NSString).length, length: 0)
            )
        }
        markedComposition = text
    }

    /// Commits over marked code the way Apple documents for custom keyboards:
    /// mark the final text, then unmark it in place. `insertText` is not used
    /// over marked text: Flutter hosts before flutter#191062 (闲鱼) insert at the
    /// caret and leave the code behind as plain text, or show a second copy
    /// that the document context never reports.
    private func commitToHost(_ text: String, cursorBack: Int = 0) {
        if isHostSettling {
            // Nothing is marked while settling; this follows the previous commit.
            pendingCommit += text
            pendingCommitCursorBack = cursorBack
            return
        }
        let replacesMarkedCode = !markedComposition.isEmpty
        if replacesMarkedCode, text == markedComposition, cursorBack == 0 {
            commitMarkedCode(text)
            return
        }
        writeHost {
            if replacesMarkedCode {
                textDocumentProxy.setMarkedText(
                    text,
                    selectedRange: NSRange(location: (text as NSString).length, length: 0)
                )
                textDocumentProxy.unmarkText()
            } else {
                textDocumentProxy.insertText(text)
                if cursorBack > 0 {
                    textDocumentProxy.adjustTextPosition(byCharacterOffset: -cursorBack)
                }
            }
        }
        markedComposition = ""
        if replacesMarkedCode {
            if cursorBack > 0 {
                pendingPreCommitCursorBack = cursorBack
            }
            ignoresHostEchoUntil = ProcessInfo.processInfo.systemUptime + 0.5
            learnHostEcho()
            beginHostSettling()
        }
    }

    /// Return commits the marked code itself. UIKit hosts keep the underline
    /// after re-marking identical text, so they get insertText, which replaces
    /// the marked code; legacy Flutter (闲鱼) shows that insert twice, so it is
    /// marked and unmarked like other commits. Until a commit has told the two
    /// apart, the code is removed and inserted again once the host settled.
    private func commitMarkedCode(_ text: String) {
        markedComposition = ""
        if hostEchoesCommits == nil, let deadline = hostEchoDeadline,
           ProcessInfo.processInfo.systemUptime >= deadline {
            hostEchoDeadline = nil
            hostEchoesCommits = false
        }
        switch hostEchoesCommits {
        case true?:
            writeHost { textDocumentProxy.insertText(text) }
            beginHostSettling()
        case false?:
            writeHost {
                textDocumentProxy.setMarkedText(
                    text,
                    selectedRange: NSRange(location: (text as NSString).length, length: 0)
                )
                textDocumentProxy.unmarkText()
            }
            ignoresHostEchoUntil = ProcessInfo.processInfo.systemUptime + 0.5
            beginHostSettling()
        case nil:
            writeHost { textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0)) }
            pendingCommit = text
            beginHostSettling()
        }
    }

    private func learnHostEcho() {
        guard hostEchoesCommits == nil else { return }
        hostEchoDeadline = ProcessInfo.processInfo.systemUptime + 0.5
    }

    private func beginHostSettling() {
        isHostSettling = true
        hostSettleTimer?.invalidate()
        hostSettleTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishHostSettling() }
        }
    }

    private func finishHostSettling() {
        hostSettleTimer?.invalidate()
        hostSettleTimer = nil
        guard isHostSettling else { return }
        isHostSettling = false
        let preCursorBack = pendingPreCommitCursorBack
        let commit = pendingCommit
        let cursorBack = pendingCommitCursorBack
        pendingPreCommitCursorBack = 0
        pendingCommit = ""
        pendingCommitCursorBack = 0
        if preCursorBack > 0 {
            writeHost { textDocumentProxy.adjustTextPosition(byCharacterOffset: -preCursorBack) }
            ignoresHostEchoUntil = ProcessInfo.processInfo.systemUptime + 0.5
        }
        if !commit.isEmpty {
            // Plain inserts before a mark keep their order when merged.
            writeHost {
                textDocumentProxy.insertText(commit)
                if cursorBack > 0 {
                    textDocumentProxy.adjustTextPosition(byCharacterOffset: -cursorBack)
                }
            }
            ignoresHostEchoUntil = ProcessInfo.processInfo.systemUptime + 0.5
        }
        if let pending = pendingMarkedComposition {
            setMarkedComposition(pending)
        }
    }

    private func writeHost(_ edit: () -> Void) {
        isEditingHost = true
        edit()
        isEditingHost = false
    }
}
