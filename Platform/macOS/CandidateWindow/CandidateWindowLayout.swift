import AppKit

struct CandidateWindowLayout: Equatable {
    let orientation: CandidateOrientation
    let showsPagination: Bool
    let size: NSSize
    let preeditFrame: NSRect
    let candidateFrames: [NSRect]
    let pageFrame: NSRect
    let previousPageFrame: NSRect
    let nextPageFrame: NSRect
}

enum CandidateWidthDistributor {
    static func distribute(
        desiredWidths: [CGFloat],
        availableWidth: CGFloat,
        minimumWidth: CGFloat
    ) -> [CGFloat] {
        distribute(
            desiredWidths: desiredWidths,
            minimumWidths: Array(repeating: minimumWidth, count: desiredWidths.count),
            availableWidth: availableWidth
        )
    }

    static func distribute(
        desiredWidths: [CGFloat],
        minimumWidths: [CGFloat],
        availableWidth: CGFloat
    ) -> [CGFloat] {
        guard !desiredWidths.isEmpty else {
            return []
        }
        precondition(desiredWidths.count == minimumWidths.count)

        let minimums = minimumWidths.map { max($0, 0) }
        let desired = zip(desiredWidths, minimums).map { max($0, $1) }
        let desiredTotal = desired.reduce(0, +)
        guard desiredTotal > availableWidth else {
            return desired
        }

        let baseTotal = minimums.reduce(0, +)
        guard availableWidth > baseTotal else {
            let scale = baseTotal > 0 ? max(availableWidth, 0) / baseTotal : 0
            return minimums.map { $0 * scale }
        }

        let distributable = availableWidth - baseTotal
        let growth = zip(desired, minimums).map { $0 - $1 }
        let growthTotal = growth.reduce(0, +)
        guard growthTotal > 0 else {
            return Array(repeating: availableWidth / CGFloat(desired.count), count: desired.count)
        }

        return zip(minimums, growth).map { minimum, itemGrowth in
            minimum + distributable * (itemGrowth / growthTotal)
        }
    }
}

enum CandidateHorizontalLayout {
    static func make(
        model: CandidateWindowModel,
        theme: CandidateWindowTheme,
        maximumPanelWidth: CGFloat? = nil
    ) -> CandidateWindowLayout {
        let typography = theme.typography
        let contentChromeWidth = theme.contentChromeWidth
        let effectiveMaxPanelWidth = min(
            theme.maximumPanelWidth,
            maximumPanelWidth ?? theme.maximumPanelWidth
        )
        let itemGapTotal = theme.candidateSpacing * CGFloat(max(model.entries.count - 1, 0))
        let paginationWidth = model.showsPagination ? theme.pageIndicatorWidth : 0
        let fixedWidth = theme.horizontalPadding * 2 + paginationWidth + itemGapTotal
        let maximumItemsWidth = max(effectiveMaxPanelWidth - fixedWidth, 0)

        var minimumWidths = [CGFloat]()
        let desiredWidths = model.entries.enumerated().map { index, entry in
            let textWidth = typography.measure(entry.text, role: .primary).width
            let starChrome = entry.isRecommended
                ? CandidateWindowTheme.recommendedStarGap + CandidateWindowTheme.recommendedStarWidth
                : 0
            let commentWidth = entry.comment.map { typography.measure($0, role: .comment).width } ?? 0
            let commentGap: CGFloat = commentWidth > 0 ? CandidateWindowTheme.commentGap : 0
            let desired = min(
                max(
                    contentChromeWidth + textWidth + starChrome + commentGap + commentWidth,
                    theme.minimumCandidateWidth
                ),
                theme.maximumCandidateWidth
            )
            if index == 0 {
                let primaryMin = min(
                    desired,
                    min(theme.maximumCandidateWidth, max(maximumItemsWidth * 0.45, 160))
                )
                minimumWidths.append(max(primaryMin, min(desired, theme.minimumCandidateWidth)))
            } else {
                minimumWidths.append(
                    min(
                        max(contentChromeWidth + min(textWidth + 2, 112), theme.minimumCandidateWidth),
                        theme.maximumCandidateWidth
                    )
                )
            }
            return desired
        }

        let itemWidths = CandidateWidthDistributor.distribute(
            desiredWidths: desiredWidths,
            minimumWidths: minimumWidths,
            availableWidth: maximumItemsWidth
        )
        let itemsWidth = itemWidths.reduce(0, +)
        let preeditWidth: CGFloat
        if let preedit = model.preedit, !preedit.isEmpty {
            preeditWidth = typography.measure(preedit, role: .preedit).width
                + theme.candidateHorizontalPadding * 2
                + theme.horizontalPadding * 2
        } else {
            preeditWidth = 0
        }
        let naturalPanelWidth = max(fixedWidth + itemsWidth, preeditWidth)
        let panelWidth = min(
            max(naturalPanelWidth, theme.minimumPanelWidth),
            effectiveMaxPanelWidth
        )

        let hasPreedit = !(model.preedit?.isEmpty ?? true)
        let preeditFrame: NSRect
        let candidateRowY: CGFloat
        if hasPreedit {
            preeditFrame = NSRect(
                x: theme.horizontalPadding,
                y: theme.verticalPadding,
                width: max(panelWidth - theme.horizontalPadding * 2, 0),
                height: theme.preeditHeight
            )
            candidateRowY = preeditFrame.maxY + theme.candidateSpacing
        } else {
            preeditFrame = .zero
            candidateRowY = theme.verticalPadding
        }
        let panelHeight = candidateRowY + theme.candidateHeight + theme.verticalPadding

        var candidateFrames = [NSRect]()
        var x = theme.horizontalPadding
        for width in itemWidths {
            candidateFrames.append(
                NSRect(
                    x: x,
                    y: candidateRowY,
                    width: width,
                    height: theme.candidateHeight
                )
            )
            x += width + theme.candidateSpacing
        }

        let pageFrame: NSRect
        let previousPageFrame: NSRect
        let nextPageFrame: NSRect
        if model.showsPagination {
            pageFrame = NSRect(
                x: panelWidth - theme.horizontalPadding - theme.pageIndicatorWidth,
                y: candidateRowY,
                width: theme.pageIndicatorWidth,
                height: theme.candidateHeight
            )
            let controlWidth = floor(pageFrame.width / 3)
            previousPageFrame = NSRect(
                x: pageFrame.minX,
                y: pageFrame.minY,
                width: controlWidth,
                height: pageFrame.height
            )
            nextPageFrame = NSRect(
                x: pageFrame.maxX - controlWidth,
                y: pageFrame.minY,
                width: controlWidth,
                height: pageFrame.height
            )
        } else {
            pageFrame = NSRect(
                x: panelWidth - theme.horizontalPadding,
                y: candidateRowY,
                width: 0,
                height: theme.candidateHeight
            )
            previousPageFrame = .zero
            nextPageFrame = .zero
        }

        return CandidateWindowLayout(
            orientation: .horizontal,
            showsPagination: model.showsPagination,
            size: NSSize(width: ceil(panelWidth), height: ceil(panelHeight)),
            preeditFrame: preeditFrame,
            candidateFrames: candidateFrames,
            pageFrame: pageFrame,
            previousPageFrame: previousPageFrame,
            nextPageFrame: nextPageFrame
        )
    }
}

enum CandidateVerticalLayout {
    static func make(
        model: CandidateWindowModel,
        theme: CandidateWindowTheme
    ) -> CandidateWindowLayout {
        let typography = theme.typography
        let contentChromeWidth = theme.contentChromeWidth
        let desiredEntryWidth = model.entries.map { entry in
            let textWidth = typography.measure(entry.text, role: .primary).width
            let starChrome = entry.isRecommended
                ? CandidateWindowTheme.recommendedStarGap + CandidateWindowTheme.recommendedStarWidth
                : 0
            let commentWidth = entry.comment.map { typography.measure($0, role: .comment).width } ?? 0
            return contentChromeWidth + textWidth + starChrome
                + (commentWidth > 0 ? CandidateWindowTheme.commentGap : 0) + commentWidth
        }.max() ?? 0
        let desiredPreeditWidth: CGFloat
        if let preedit = model.preedit, !preedit.isEmpty {
            desiredPreeditWidth = typography.measure(preedit, role: .preedit).width
                + theme.candidateHorizontalPadding * 2
        } else {
            desiredPreeditWidth = 0
        }
        let desiredContentWidth = max(desiredEntryWidth, desiredPreeditWidth)
        let panelWidth = min(
            max(desiredContentWidth + theme.horizontalPadding * 2, theme.minimumPanelWidth),
            theme.maximumVerticalPanelWidth
        )
        let rowWidth = max(panelWidth - theme.horizontalPadding * 2, 0)

        let hasPreedit = !(model.preedit?.isEmpty ?? true)
        let preeditFrame: NSRect
        let rowsTop: CGFloat
        if hasPreedit {
            preeditFrame = NSRect(
                x: theme.horizontalPadding,
                y: theme.verticalPadding,
                width: rowWidth,
                height: theme.preeditHeight
            )
            rowsTop = preeditFrame.maxY + theme.candidateSpacing
        } else {
            preeditFrame = .zero
            rowsTop = theme.verticalPadding
        }

        let rowCount = CGFloat(model.entries.count)
        let rowGaps = theme.candidateSpacing * CGFloat(max(model.entries.count - 1, 0))
        let rowsHeight = rowCount * theme.candidateHeight + rowGaps
        let pageTop = rowsTop + rowsHeight + theme.candidateSpacing
        let paginationHeight = model.showsPagination
            ? theme.candidateSpacing + theme.candidateHeight
            : 0
        let panelHeight = rowsTop + rowsHeight + paginationHeight + theme.verticalPadding

        let candidateFrames = model.entries.indices.map { index in
            NSRect(
                x: theme.horizontalPadding,
                y: rowsTop + CGFloat(index) * (theme.candidateHeight + theme.candidateSpacing),
                width: rowWidth,
                height: theme.candidateHeight
            )
        }
        let pageFrame: NSRect
        let previousPageFrame: NSRect
        let nextPageFrame: NSRect
        if model.showsPagination {
            let verticalPageWidth = min(theme.pageIndicatorWidth, rowWidth)
            pageFrame = NSRect(
                x: floor((panelWidth - verticalPageWidth) / 2),
                y: pageTop,
                width: verticalPageWidth,
                height: theme.candidateHeight
            )
            let controlWidth = floor(pageFrame.width / 3)
            previousPageFrame = NSRect(
                x: pageFrame.minX,
                y: pageFrame.minY,
                width: controlWidth,
                height: pageFrame.height
            )
            nextPageFrame = NSRect(
                x: pageFrame.maxX - controlWidth,
                y: pageFrame.minY,
                width: controlWidth,
                height: pageFrame.height
            )
        } else {
            pageFrame = .zero
            previousPageFrame = .zero
            nextPageFrame = .zero
        }

        return CandidateWindowLayout(
            orientation: .vertical,
            showsPagination: model.showsPagination,
            size: NSSize(width: ceil(panelWidth), height: ceil(panelHeight)),
            preeditFrame: preeditFrame,
            candidateFrames: candidateFrames,
            pageFrame: pageFrame,
            previousPageFrame: previousPageFrame,
            nextPageFrame: nextPageFrame
        )
    }
}
