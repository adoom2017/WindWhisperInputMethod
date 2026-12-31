import AppKit
import Foundation

enum M5SmokeTest {
    static func run() -> Int32 {
        do {
            try verifyThemeFallbacks()
            print("themeFallbacks=passed")
            try verifyDualFontTypography()
            print("dualFontTypography=passed")
            try verifyDensityCornerRadiusPaddingLayouts()
            print("densityCornerRadiusPadding=passed")
            try verifyHorizontalLayout()
            print("horizontalLayout=passed")
            try verifySinglePagePaginationVisibility()
            print("singlePagePagination=passed")
            try verifyWidthDistribution()
            print("longTextTruncation=passed")
            try verifyNativeMaterialConfiguration()
            print("nativeMaterialConfiguration=passed")
            try MainActor.assumeIsolated {
                try verifyVisualSnapshots()
                try verifyInputModeIndicatorSnapshots()
            }
            print("visualSnapshots=passed")
            return EXIT_SUCCESS
        } catch {
            fputs("M5 smoke test failed: \(error.localizedDescription)\n", stderr)
            return EXIT_FAILURE
        }
    }

    @MainActor
    static func preview() -> Int32 {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        guard let visibleFrame = NSScreen.main?.visibleFrame else {
            fputs("M5 preview failed: no visible screen.\n", stderr)
            return EXIT_FAILURE
        }

        let coordinator = CandidateWindowCoordinator { _ in }
        let anchorRect = NSRect(
            x: visibleFrame.midX - 300,
            y: visibleFrame.midY + 80,
            width: 2,
            height: 24
        )
        coordinator.update(
            menu: singlePagePreviewMenu,
            anchorRect: anchorRect,
            clientWindowLevel: CGWindowLevel(kCGNormalWindowLevel)
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        coordinator.update(
            menu: singlePagePreviewMenu,
            anchorRect: anchorRect,
            clientWindowLevel: CGWindowLevel(kCGNormalWindowLevel)
        )
        RunLoop.main.run(until: Date().addingTimeInterval(20))
        coordinator.hide()
        return EXIT_SUCCESS
    }

    @MainActor
    static func previewInputModeIndicator() -> Int32 {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        guard let visibleFrame = NSScreen.main?.visibleFrame else {
            fputs("Input mode indicator preview failed: no visible screen.\n", stderr)
            return EXIT_FAILURE
        }

        let coordinator = InputModeIndicatorCoordinator()
        let anchorRect = NSRect(
            x: visibleFrame.midX,
            y: visibleFrame.midY + 40,
            width: 2,
            height: 24
        )
        coordinator.show(
            state: .english,
            anchorRect: anchorRect,
            clientWindowLevel: CGWindowLevel(kCGNormalWindowLevel),
            autoHide: false
        )
        RunLoop.main.run(until: Date().addingTimeInterval(20))
        coordinator.hide()
        return EXIT_SUCCESS
    }

    private static func verifyThemeFallbacks() throws {
        let normal = CandidateWindowTheme.system(
            environment: CandidateAccessibilityEnvironment(
                reduceTransparency: false,
                increaseContrast: false,
                reduceMotion: false
            )
        )
        let accessible = CandidateWindowTheme.system(
            environment: CandidateAccessibilityEnvironment(
                reduceTransparency: true,
                increaseContrast: true,
                reduceMotion: true
            )
        )
        guard
            !normal.reduceTransparency,
            normal.animationDuration > 0,
            accessible.reduceTransparency,
            accessible.increaseContrast,
            accessible.animationDuration == 0,
            accessible.cornerRadius < normal.cornerRadius
        else {
            throw InputEngineError.smokeAssertion("candidate accessibility theme fallback is incorrect.")
        }
    }

    private static func verifyDualFontTypography() throws {
        let runs = CandidateWindowTypography.splitRuns("风语Swift6候选123")
        guard runs == [
            CandidateTextRun(text: "风语", isEnglish: false),
            CandidateTextRun(text: "Swift6", isEnglish: true),
            CandidateTextRun(text: "候选", isEnglish: false),
            CandidateTextRun(text: "123", isEnglish: true),
        ] else {
            throw InputEngineError.smokeAssertion("per-run CJK/English font segmentation is incorrect.")
        }

        let environment = CandidateAccessibilityEnvironment(
            reduceTransparency: false,
            increaseContrast: false,
            reduceMotion: true
        )
        var settings = FengYuSettingsSnapshot.defaults
        settings.chineseFontName = "Songti SC"
        settings.englishFontName = "Menlo"
        let theme = CandidateWindowTheme.system(environment: environment, settings: settings)
        let attributed = theme.typography.attributedString(for: "风语Swift6", role: .primary)
        let chineseFont = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let englishFont = attributed.attribute(.font, at: 2, effectiveRange: nil) as? NSFont
        guard let chineseFont, let englishFont else {
            throw InputEngineError.smokeAssertion("dual-font attributed string did not apply fonts.")
        }
        if NSFontManager.shared.availableFontFamilies.contains("Songti SC"),
            NSFontManager.shared.availableFontFamilies.contains("Menlo")
        {
            guard chineseFont.familyName != englishFont.familyName,
                englishFont.familyName == "Menlo"
            else {
                throw InputEngineError.smokeAssertion(
                    "distinct Chinese/English fonts were not applied to their respective runs."
                )
            }
        }

        // Verify layout measurement uses the exact same attributed string width.
        let measured = theme.typography.measure("风语Swift6", role: .primary)
        guard abs(measured.width - attributed.size().width) < 0.001,
            abs(measured.height - attributed.size().height) < 0.001
        else {
            throw InputEngineError.smokeAssertion("layout measurement diverged from attributed string metrics.")
        }

        // Verify fallback for unknown font names never crashes or returns zero metrics.
        var fallbackSettings = FengYuSettingsSnapshot.defaults
        fallbackSettings.chineseFontName = "NonExistentChineseFontXYZ"
        fallbackSettings.englishFontName = "NonExistentEnglishFontXYZ"
        let fallbackTheme = CandidateWindowTheme.system(
            environment: environment,
            settings: fallbackSettings
        )
        guard fallbackTheme.typography.measure("风语123", role: .primary).width > 0 else {
            throw InputEngineError.smokeAssertion("unknown custom font did not fall back safely.")
        }

        // Verify optional preedit layout & measurement.
        let preeditModel = CandidateWindowModel(menu: previewMenu, preedit: "feng'yu 123")
        let horizontalWithPreedit = CandidateHorizontalLayout.make(model: preeditModel, theme: theme)
        let verticalWithPreedit = CandidateVerticalLayout.make(model: preeditModel, theme: theme)
        guard !horizontalWithPreedit.preeditFrame.isEmpty,
            !verticalWithPreedit.preeditFrame.isEmpty,
            horizontalWithPreedit.candidateFrames[0].minY > horizontalWithPreedit.preeditFrame.maxY,
            verticalWithPreedit.candidateFrames[0].minY > verticalWithPreedit.preeditFrame.maxY
        else {
            throw InputEngineError.smokeAssertion("preedit layout frame was not reserved cleanly.")
        }
    }

    private static func verifyDensityCornerRadiusPaddingLayouts() throws {
        let environment = CandidateAccessibilityEnvironment(
            reduceTransparency: false,
            increaseContrast: false,
            reduceMotion: true
        )
        var compactSettings = FengYuSettingsSnapshot.defaults
        compactSettings.candidateLayoutDensity = .compact
        compactSettings.candidateCornerRadius = 2
        compactSettings.candidatePadding = 2

        var standardSettings = FengYuSettingsSnapshot.defaults
        standardSettings.candidateLayoutDensity = .standard
        standardSettings.candidateCornerRadius = 8
        standardSettings.candidatePadding = 4

        var relaxedSettings = FengYuSettingsSnapshot.defaults
        relaxedSettings.candidateLayoutDensity = .relaxed
        relaxedSettings.candidateCornerRadius = 14
        relaxedSettings.candidatePadding = 10

        let compactTheme = CandidateWindowTheme.system(environment: environment, settings: compactSettings)
        let standardTheme = CandidateWindowTheme.system(environment: environment, settings: standardSettings)
        let relaxedTheme = CandidateWindowTheme.system(environment: environment, settings: relaxedSettings)

        guard compactTheme.candidateHeight < standardTheme.candidateHeight,
            standardTheme.candidateHeight < relaxedTheme.candidateHeight,
            compactTheme.cornerRadius == 2,
            standardTheme.cornerRadius == 8,
            relaxedTheme.cornerRadius == 14,
            compactTheme.horizontalPadding == 2,
            standardTheme.horizontalPadding == 4,
            relaxedTheme.horizontalPadding == 10
        else {
            throw InputEngineError.smokeAssertion("density/cornerRadius/padding metrics were not applied to theme.")
        }

        let compactVertical = CandidateVerticalLayout.make(model: longTextModel, theme: compactTheme)
        let standardVertical = CandidateVerticalLayout.make(model: longTextModel, theme: standardTheme)
        let relaxedVertical = CandidateVerticalLayout.make(model: longTextModel, theme: relaxedTheme)
        guard compactVertical.size.height < standardVertical.size.height,
            standardVertical.size.height < relaxedVertical.size.height,
            compactVertical.candidateFrames[0].minX == 2,
            relaxedVertical.candidateFrames[0].minX == 10
        else {
            throw InputEngineError.smokeAssertion("vertical layout did not reflect density and padding settings.")
        }

        let compactHorizontal = CandidateHorizontalLayout.make(model: longTextModel, theme: compactTheme)
        let relaxedHorizontal = CandidateHorizontalLayout.make(model: longTextModel, theme: relaxedTheme)
        guard compactHorizontal.size.height < relaxedHorizontal.size.height,
            compactHorizontal.candidateFrames[0].minX == 2,
            relaxedHorizontal.candidateFrames[0].minX == 10
        else {
            throw InputEngineError.smokeAssertion("horizontal layout did not reflect density and padding settings.")
        }
    }

    private static func verifyHorizontalLayout() throws {
        let theme = CandidateWindowTheme.system(
            environment: CandidateAccessibilityEnvironment(
                reduceTransparency: false,
                increaseContrast: false,
                reduceMotion: false
            )
        )
        let layout = CandidateHorizontalLayout.make(model: longTextModel, theme: theme)
        guard
            layout.candidateFrames.count == longTextModel.entries.count,
            layout.size.width <= theme.maximumPanelWidth + 0.001,
            layout.size.height == theme.verticalPadding * 2 + theme.candidateHeight,
            layout.candidateFrames.allSatisfy({ $0.minY == theme.verticalPadding }),
            layout.candidateFrames.allSatisfy({ $0.maxX <= layout.pageFrame.minX + 0.001 }),
            layout.candidateFrames[3].width >= theme.minimumCandidateWidth,
            layout.pageFrame.maxX <= layout.size.width + 0.001
        else {
            throw InputEngineError.smokeAssertion("horizontal candidate layout exceeded its bounds.")
        }
        for pair in zip(layout.candidateFrames, layout.candidateFrames.dropFirst()) {
            guard pair.0.maxX <= pair.1.minX + 0.001 else {
                throw InputEngineError.smokeAssertion("horizontal candidate cells overlap.")
            }
        }
    }

    private static func verifyWidthDistribution() throws {
        let widths = CandidateWidthDistributor.distribute(
            desiredWidths: [220, 180, 120],
            availableWidth: 360,
            minimumWidth: 68
        )
        guard
            widths.count == 3,
            abs(widths.reduce(0, +) - 360) < 0.001,
            widths.allSatisfy({ $0 >= 68 }),
            widths[0] > widths[1],
            widths[1] > widths[2]
        else {
            throw InputEngineError.smokeAssertion("long candidate widths were not constrained fairly.")
        }
    }

    private static func verifySinglePagePaginationVisibility() throws {
        let theme = CandidateWindowTheme.system(
            environment: CandidateAccessibilityEnvironment(
                reduceTransparency: false,
                increaseContrast: false,
                reduceMotion: false
            )
        )
        let singlePageModel = CandidateWindowModel(menu: singlePagePreviewMenu)
        let pagedModel = CandidateWindowModel(menu: previewMenu)
        let singleHorizontal = CandidateHorizontalLayout.make(
            model: singlePageModel,
            theme: theme
        )
        let pagedHorizontal = CandidateHorizontalLayout.make(model: pagedModel, theme: theme)
        let singleVertical = CandidateVerticalLayout.make(model: singlePageModel, theme: theme)
        let pagedVertical = CandidateVerticalLayout.make(model: pagedModel, theme: theme)

        let overflowSingleModel = CandidateWindowModel(menu: overflowSinglePagePreviewMenu)
        let overflowPagedModel = CandidateWindowModel(menu: overflowPagedPreviewMenu)
        let overflowSingleHorizontal = CandidateHorizontalLayout.make(
            model: overflowSingleModel,
            theme: theme
        )
        let overflowPagedHorizontal = CandidateHorizontalLayout.make(
            model: overflowPagedModel,
            theme: theme
        )

        let sentenceModel = CandidateWindowModel(menu: sentencePreviewMenu)
        let sentenceHorizontal = CandidateHorizontalLayout.make(
            model: sentenceModel,
            theme: theme
        )
        let desiredPrimaryWidth = theme.contentChromeWidth
            + theme.typography.measure("还是一样的功能", role: .primary).width

        let starredMenu = MenuSnapshot(
            pageSize: 5,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: 0,
            candidates: [
                CandidateSnapshot(text: "权力", comment: nil, isRecommended: true),
                CandidateSnapshot(text: "权利", comment: nil, isRecommended: false),
            ]
        )
        let plainMenu = MenuSnapshot(
            pageSize: 5,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: 0,
            candidates: [
                CandidateSnapshot(text: "权力", comment: nil, isRecommended: false),
                CandidateSnapshot(text: "权利", comment: nil, isRecommended: false),
            ]
        )
        let starredLayout = CandidateHorizontalLayout.make(
            model: CandidateWindowModel(menu: starredMenu),
            theme: theme
        )
        let plainLayout = CandidateHorizontalLayout.make(
            model: CandidateWindowModel(menu: plainMenu),
            theme: theme
        )

        guard
            !singlePageModel.showsPagination,
            !singleHorizontal.showsPagination,
            singleHorizontal.pageFrame.width == 0,
            singleHorizontal.previousPageFrame.isEmpty,
            singleHorizontal.nextPageFrame.isEmpty,
            singleHorizontal.size.width < pagedHorizontal.size.width,
            overflowSingleHorizontal.candidateFrames.map(\.width).reduce(0, +)
                > overflowPagedHorizontal.candidateFrames.map(\.width).reduce(0, +),
            sentenceHorizontal.candidateFrames[0].width >= desiredPrimaryWidth - 0.5,
            starredLayout.candidateFrames[0].width > plainLayout.candidateFrames[0].width + 10,
            (singleHorizontal.candidateFrames.last?.maxX ?? 0)
                <= singleHorizontal.size.width - theme.horizontalPadding,
            !singleVertical.showsPagination,
            singleVertical.pageFrame.isEmpty,
            singleVertical.size.height
                == pagedVertical.size.height - theme.candidateHeight - theme.candidateSpacing
        else {
            throw InputEngineError.smokeAssertion(
                "single-page candidate layout still reserved pagination chrome or truncated primary sentence."
            )
        }
    }

    private static func verifyNativeMaterialConfiguration() throws {
        guard
            CandidatePanelConfiguration.styleMask.contains(.nonactivatingPanel),
            CandidatePanelConfiguration.material == .popover,
            CandidatePanelConfiguration.blendingMode == .behindWindow
        else {
            throw InputEngineError.smokeAssertion("native material configuration is incorrect.")
        }
        if #available(macOS 26.0, *) {
            guard CandidatePanelConfiguration.renderingMode == .nativeGlass else {
                throw InputEngineError.smokeAssertion("native glass was not selected on macOS 26.")
            }
        }
    }

    @MainActor
    private static func verifyVisualSnapshots() throws {
        _ = NSApplication.shared
        let environments = [
            CandidateAccessibilityEnvironment(
                reduceTransparency: false,
                increaseContrast: false,
                reduceMotion: false
            ),
            CandidateAccessibilityEnvironment(
                reduceTransparency: true,
                increaseContrast: true,
                reduceMotion: true
            ),
        ]
        let appearances = [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua]

        for environment in environments {
            for appearanceName in appearances {
                let theme = CandidateWindowTheme.system(environment: environment)
                for orientation in CandidateOrientation.allCases {
                    let view = CandidateListView(frame: .zero)
                    view.appearance = NSAppearance(named: appearanceName)
                    view.update(model: longTextModel, theme: theme, orientation: orientation)
                    view.frame = NSRect(origin: .zero, size: view.preferredSize)
                    guard
                        let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                    else {
                        throw InputEngineError.smokeAssertion("candidate snapshot bitmap could not be created.")
                    }
                    view.cacheDisplay(in: view.bounds, to: representation)
                    guard
                        let png = representation.representation(using: .png, properties: [:]),
                        png.count > 1_000
                    else {
                        throw InputEngineError.smokeAssertion("candidate visual snapshot was empty.")
                    }
                }
            }
        }
    }

    @MainActor
    private static func verifyInputModeIndicatorSnapshots() throws {
        let appearances = [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua]
        for appearanceName in appearances {
            for state in [InputModeIndicatorState.chinese, .english] {
                let view = InputModeIndicatorView(
                    frame: NSRect(origin: .zero, size: InputModeIndicatorCoordinator.panelSize)
                )
                view.appearance = NSAppearance(named: appearanceName)
                view.updateAccessibilityEnvironment(
                    reduceTransparency: false,
                    increaseContrast: false
                )
                view.update(state: state)
                guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    throw InputEngineError.smokeAssertion(
                        "input mode indicator bitmap could not be created."
                    )
                }
                view.cacheDisplay(in: view.bounds, to: representation)
                guard
                    let png = representation.representation(using: .png, properties: [:]),
                    png.count > 500
                else {
                    throw InputEngineError.smokeAssertion(
                        "input mode indicator snapshot was empty."
                    )
                }
            }
        }
    }

    private static var longTextModel: CandidateWindowModel {
        CandidateWindowModel(menu: previewMenu)
    }

    private static var previewMenu: MenuSnapshot {
        MenuSnapshot(
            pageSize: 5,
            pageNumber: 1,
            isLastPage: false,
            highlightedIndex: 1,
            candidates: [
                CandidateSnapshot(text: "风语", comment: "feng yu"),
                CandidateSnapshot(text: "这是一个需要截断的很长候选词", comment: "辅助编码 abcdef"),
                CandidateSnapshot(text: "输入法", comment: "shu ru fa"),
                CandidateSnapshot(text: "候选", comment: nil),
                CandidateSnapshot(text: "毛玻璃", comment: "native material"),
            ]
        )
    }

    private static var singlePagePreviewMenu: MenuSnapshot {
        MenuSnapshot(
            pageSize: previewMenu.pageSize,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: previewMenu.highlightedIndex,
            candidates: previewMenu.candidates
        )
    }

    private static var overflowPagedPreviewMenu: MenuSnapshot {
        MenuSnapshot(
            pageSize: 5,
            pageNumber: 0,
            isLastPage: false,
            highlightedIndex: 0,
            candidates: [
                CandidateSnapshot(text: "这是一个非常长的句子候选一", comment: nil),
                CandidateSnapshot(text: "这是一个非常长的句子候选二", comment: nil),
                CandidateSnapshot(text: "这是一个非常长的句子候选三", comment: nil),
                CandidateSnapshot(text: "这是一个非常长的句子候选四", comment: nil),
                CandidateSnapshot(text: "这是一个非常长的句子候选五", comment: nil),
            ]
        )
    }

    private static var overflowSinglePagePreviewMenu: MenuSnapshot {
        MenuSnapshot(
            pageSize: 5,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: 0,
            candidates: overflowPagedPreviewMenu.candidates
        )
    }

    private static var sentencePreviewMenu: MenuSnapshot {
        MenuSnapshot(
            pageSize: 5,
            pageNumber: 0,
            isLastPage: false,
            highlightedIndex: 0,
            candidates: [
                CandidateSnapshot(text: "还是一样的功能", comment: nil),
                CandidateSnapshot(text: "还是这样的功能", comment: nil),
                CandidateSnapshot(text: "海市一样的功n", comment: nil),
                CandidateSnapshot(text: "孩是一样的功能", comment: nil),
                CandidateSnapshot(text: "害是一样的功能", comment: nil),
            ]
        )
    }
}
