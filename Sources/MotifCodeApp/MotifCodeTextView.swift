import AppKit
import MotifCore
import SwiftUI

/// Native AppKit code editor (`NSScrollView` + `NSTextView` + `LineNumberRulerView`)
/// guaranteeing 1:1 logical line numbers with zero drift across soft-wrap, vertical scroll,
/// panel/window resizing, and font size changes, plus exact UTF-16 range jump & highlight.
public struct MotifCodeTextView: NSViewRepresentable {
    let text: String
    var highlightedRange: NSRange?
    var highlightedLine: Int?
    var findQuery: String
    var findMatchIndex: Int
    var fontSize: CGFloat
    var wordWrap: Bool
    let onTextCommit: (_ previous: String, _ current: String) -> Void

    public init(
        text: String,
        highlightedRange: NSRange? = nil,
        highlightedLine: Int? = nil,
        findQuery: String = "",
        findMatchIndex: Int = 0,
        fontSize: CGFloat = 12,
        wordWrap: Bool = true,
        onTextCommit: @escaping (_ previous: String, _ current: String) -> Void
    ) {
        self.text = text
        self.highlightedRange = highlightedRange
        self.highlightedLine = highlightedLine
        self.findQuery = findQuery
        self.findMatchIndex = findMatchIndex
        self.fontSize = fontSize
        self.wordWrap = wordWrap
        self.onTextCommit = onTextCommit
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wordWrap
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .white
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero

        // Use TextKit 1 (`usingTextLayoutManager: false`) so `NSLayoutManager` line fragment
        // rects align deterministically with logical lines during soft-wrap and scrolling.
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.usesFindBar = false
        textView.drawsBackground = true
        textView.backgroundColor = .white
        textView.textColor = NSColor(calibratedRed: 0.13, green: 0.12, blue: 0.22, alpha: 1.0)
        textView.insertionPointColor = NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 1.0)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 0.20)
        ]
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = !wordWrap
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = wordWrap ? [.width] : []
        textView.textContainer?.widthTracksTextView = wordWrap
        textView.textContainer?.containerSize = NSSize(
            width: wordWrap ? 320 : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.delegate = context.coordinator
        textView.string = text

        scrollView.documentView = textView

        let ruler = LineNumberRulerView(textView: textView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        context.coordinator.attach(scrollView: scrollView, textView: textView, ruler: ruler)
        context.coordinator.applyHighlightsAndScroll(
            highlightedRange: highlightedRange,
            highlightedLine: highlightedLine,
            findQuery: findQuery,
            findMatchIndex: findMatchIndex,
            forceScroll: highlightedRange != nil || highlightedLine != nil
        )
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onTextCommit = onTextCommit
        guard let textView = context.coordinator.textView,
              let ruler = context.coordinator.ruler else { return }

        // Sync font size
        let targetFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        if textView.font?.pointSize != fontSize {
            textView.font = targetFont
            ruler.needsDisplay = true
        }

        // Sync word wrap
        if textView.textContainer?.widthTracksTextView != wordWrap {
            scrollView.hasHorizontalScroller = !wordWrap
            textView.isHorizontallyResizable = !wordWrap
            textView.autoresizingMask = wordWrap ? [.width] : []
            textView.textContainer?.widthTracksTextView = wordWrap
            let width = wordWrap ? max(120, scrollView.contentSize.width) : CGFloat.greatestFiniteMagnitude
            textView.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            if wordWrap {
                textView.frame.size.width = scrollView.contentSize.width
            }
            textView.layoutManager?.ensureLayout(for: textView.textContainer!)
            ruler.needsDisplay = true
        }

        // Sync external text changes without fighting active user typing
        if !context.coordinator.isEditingLocally && !textView.string.utf8.elementsEqual(text.utf8) {
            context.coordinator.displayedText = text
            context.coordinator.inputHistory.removeAllActions()
            let savedSelection = textView.selectedRange()
            textView.string = text
            let len = (text as NSString).length
            let clamped = NSRange(
                location: min(savedSelection.location, len),
                length: min(savedSelection.length, max(0, len - min(savedSelection.location, len)))
            )
            textView.setSelectedRange(clamped)
            ruler.invalidateLineCache()
        }

        let highlightChanged = context.coordinator.lastHighlightedRange != highlightedRange
            || context.coordinator.lastHighlightedLine != highlightedLine
            || context.coordinator.lastFindQuery != findQuery
            || context.coordinator.lastFindMatchIndex != findMatchIndex

        if highlightChanged {
            context.coordinator.applyHighlightsAndScroll(
                highlightedRange: highlightedRange,
                highlightedLine: highlightedLine,
                findQuery: findQuery,
                findMatchIndex: findMatchIndex,
                forceScroll: true
            )
        }
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        // Track the bytes in AppKit, not the latest SwiftUI binding. The model
        // can publish a disk refresh before updateNSView runs.
        var displayedText: String
        var onTextCommit: (String, String) -> Void
        let inputHistory = UndoManager()
        public func undoManager(for view: NSTextView) -> UndoManager? { inputHistory }
        weak var scrollView: NSScrollView?
        weak var textView: NSTextView?
        weak var ruler: LineNumberRulerView?
        var isEditingLocally = false
        var lastHighlightedRange: NSRange?
        var lastHighlightedLine: Int?
        var lastFindQuery: String = ""
        var lastFindMatchIndex: Int = 0
        private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

        init(parent: MotifCodeTextView) {
            displayedText = parent.text
            onTextCommit = parent.onTextCommit
        }

        deinit {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func attach(scrollView: NSScrollView, textView: NSTextView, ruler: LineNumberRulerView) {
            self.scrollView = scrollView
            self.textView = textView
            self.ruler = ruler

            let contentView = scrollView.contentView
            contentView.postsBoundsChangedNotifications = true
            textView.postsFrameChangedNotifications = true
            scrollView.postsFrameChangedNotifications = true

            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: contentView, queue: .main) { [weak ruler] _ in
                MainActor.assumeIsolated { ruler?.needsDisplay = true }
            })
            observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: textView, queue: .main) { [weak ruler] _ in
                MainActor.assumeIsolated { ruler?.needsDisplay = true }
            })
            observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: scrollView, queue: .main) { [weak ruler] _ in
                MainActor.assumeIsolated { ruler?.needsDisplay = true }
            })
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            isEditingLocally = true
            let previous = displayedText
            displayedText = textView.string
            onTextCommit(previous, displayedText)
            ruler?.invalidateLineCache()
            isEditingLocally = false
        }

        func applyHighlightsAndScroll(
            highlightedRange: NSRange?,
            highlightedLine: Int?,
            findQuery: String,
            findMatchIndex: Int,
            forceScroll: Bool
        ) {
            lastHighlightedRange = highlightedRange
            lastHighlightedLine = highlightedLine
            lastFindQuery = findQuery
            lastFindMatchIndex = findMatchIndex

            guard let textView, let storage = textView.textStorage else { return }
            let nsText = textView.string as NSString
            let fullRange = NSRange(location: 0, length: nsText.length)

            storage.beginEditing()
            storage.removeAttribute(.backgroundColor, range: fullRange)

            // 1. Highlight find matches
            var findScrollRange: NSRange?
            if !findQuery.isEmpty, nsText.length > 0 {
                var searchRange = fullRange
                var matches: [NSRange] = []
                while searchRange.location < nsText.length {
                    let found = nsText.range(of: findQuery, options: [.caseInsensitive], range: searchRange)
                    if found.location == NSNotFound { break }
                    matches.append(found)
                    let nextLoc = found.location + max(1, found.length)
                    if nextLoc >= nsText.length { break }
                    searchRange = NSRange(location: nextLoc, length: nsText.length - nextLoc)
                }
                let activeIdx = matches.isEmpty ? -1 : ((findMatchIndex % matches.count) + matches.count) % matches.count
                for (idx, range) in matches.enumerated() {
                    let color = idx == activeIdx
                        ? NSColor(calibratedRed: 0.90, green: 0.62, blue: 0.18, alpha: 0.36)
                        : NSColor(calibratedRed: 0.95, green: 0.80, blue: 0.30, alpha: 0.22)
                    storage.addAttribute(.backgroundColor, value: color, range: range)
                }
                if activeIdx >= 0 {
                    findScrollRange = matches[activeIdx]
                }
            }

            // 2. Highlight jumped source location (both logical line band and exact UTF-16 token span)
            var resolvedLine: Int? = highlightedLine
            var targetRange: NSRange?
            if let hr = highlightedRange, hr.location != NSNotFound, hr.location <= nsText.length {
                let loc = min(hr.location, nsText.length)
                let len = min(max(0, hr.length), nsText.length - loc)
                let clamped = NSRange(location: loc, length: len)
                targetRange = clamped
                let lineRange = nsText.lineRange(for: NSRange(location: loc, length: 0))
                if lineRange.length > 0 {
                    storage.addAttribute(
                        .backgroundColor,
                        value: NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 0.11),
                        range: lineRange
                    )
                }
                if clamped.length > 0 {
                    storage.addAttribute(
                        .backgroundColor,
                        value: NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 0.26),
                        range: clamped
                    )
                }
                resolvedLine = Self.logicalLineNumber(in: nsText, utf16Offset: loc)
            } else if let hl = highlightedLine, hl >= 1, nsText.length > 0 {
                if let lr = Self.rangeOfLogicalLine(hl, in: nsText) {
                    targetRange = lr
                    storage.addAttribute(
                        .backgroundColor,
                        value: NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 0.13),
                        range: lr
                    )
                }
            }
            storage.endEditing()

            ruler?.highlightedLogicalLine = resolvedLine
            ruler?.needsDisplay = true

            if forceScroll, let scrollTarget = findScrollRange ?? targetRange, nsText.length > 0 {
                let safeTarget = NSRange(
                    location: min(scrollTarget.location, nsText.length),
                    length: min(scrollTarget.length, max(0, nsText.length - min(scrollTarget.location, nsText.length)))
                )
                textView.layoutManager?.ensureLayout(for: textView.textContainer!)
                textView.scrollRangeToVisible(safeTarget)
                // Center the highlighted line vertically in the viewport
                if let lm = textView.layoutManager, let tc = textView.textContainer, let scrollView {
                    let glyphRange = lm.glyphRange(forCharacterRange: safeTarget, actualCharacterRange: nil)
                    let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                    let visH = scrollView.contentView.bounds.height
                    let desiredY = max(0, rect.midY + textView.textContainerInset.height - visH * 0.4)
                    scrollView.contentView.scroll(to: NSPoint(x: 0, y: desiredY))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    ruler?.needsDisplay = true
                }
            }
        }

        static func logicalLineNumber(in text: NSString, utf16Offset: Int) -> Int {
            let clamped = min(max(0, utf16Offset), text.length)
            var line = 1
            var idx = 0
            while idx < clamped {
                if text.character(at: idx) == 10 { // '\n'
                    line += 1
                }
                idx += 1
            }
            return line
        }

        static func rangeOfLogicalLine(_ targetLine: Int, in text: NSString) -> NSRange? {
            guard targetLine >= 1 else { return nil }
            var currentLine = 1
            var start = 0
            let len = text.length
            while currentLine < targetLine && start < len {
                if text.character(at: start) == 10 {
                    currentLine += 1
                }
                start += 1
            }
            guard currentLine == targetLine else { return nil }
            var end = start
            while end < len && text.character(at: end) != 10 {
                end += 1
            }
            return NSRange(location: start, length: max(0, end - start))
        }
    }
}

/// Custom `NSRulerView` that renders exactly ONE line number per logical `\n`-delimited line,
/// anchored to the first visual line fragment of that logical line so soft-wrapping NEVER produces
/// extra line numbers and vertical scrolling / resizing / font changes stay pixel-aligned.
@MainActor
final class LineNumberRulerView: NSRulerView {
    private weak var textView: NSTextView?
    var highlightedLogicalLine: Int?
    private var cachedLineStarts: [Int] = [0]
    private var cachedLength: Int = -1
    private var cachedHash: Int = 0

    override var isFlipped: Bool { true }

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 46
        self.clipsToBounds = true
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func invalidateLineCache() {
        cachedLength = -1
        updateRuleThickness()
        needsDisplay = true
    }

    private func ensureLineStarts(for nsText: NSString) {
        let len = nsText.length
        let hash = nsText.hash
        if len == cachedLength && hash == cachedHash { return }
        var starts: [Int] = [0]
        starts.reserveCapacity(max(16, len / 32))
        var idx = 0
        while idx < len {
            if nsText.character(at: idx) == 10 { // '\n'
                starts.append(idx + 1)
            }
            idx += 1
        }
        cachedLineStarts = starts
        cachedLength = len
        cachedHash = hash
        updateRuleThickness()
    }

    private func updateRuleThickness() {
        let digits = max(3, String(max(1, cachedLineStarts.count)).count)
        let fontSize = textView?.font?.pointSize ?? 12
        let needed = ceil(CGFloat(digits) * (fontSize * 0.68) + 18)
        if abs(ruleThickness - needed) > 1 {
            ruleThickness = needed
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        // Gutter background & trailing hairline
        NSColor(calibratedRed: 0.965, green: 0.963, blue: 0.992, alpha: 1.0).setFill()
        rect.fill()

        NSColor(calibratedRed: 0.87, green: 0.86, blue: 0.94, alpha: 1.0).setFill()
        NSRect(x: bounds.width - 1, y: rect.minY, width: 1, height: rect.height).fill()

        guard let textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              let scrollView = textView.enclosingScrollView else { return }

        let nsText = textView.string as NSString
        ensureLineStarts(for: nsText)

        let visibleRect = scrollView.contentView.bounds
        let textOriginY = textView.textContainerOrigin.y
        let textFont = textView.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: max(9.5, textFont.pointSize - 1.0), weight: .regular)
        let highlightFont = NSFont.monospacedDigitSystemFont(ofSize: max(9.5, textFont.pointSize - 1.0), weight: .semibold)
        let normalAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: NSColor(calibratedRed: 0.44, green: 0.42, blue: 0.56, alpha: 0.72)
        ]
        let activeAttrs: [NSAttributedString.Key: Any] = [
            .font: highlightFont,
            .foregroundColor: NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 1.0)
        ]

        // Empty document: draw line 1 cleanly
        if nsText.length == 0 {
            let lineRect = convert(NSRect(x: 0, y: textOriginY, width: 1, height: max(15, textFont.pointSize + 4)), from: textView)
            drawLineNumber(1, y: lineRect.minY, lineHeight: lineRect.height, normalAttrs: normalAttrs, activeAttrs: activeAttrs)
            return
        }

        // Ensure layout for visible region so lineFragmentUsedRect is always exact
        let queryRect = NSRect(
            x: 0,
            y: max(0, visibleRect.minY - textOriginY - 40),
            width: max(1, textContainer.containerSize.width),
            height: max(1, visibleRect.height + 80)
        )
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: queryRect, in: textContainer)
        let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange, actualGlyphRange: nil)

        // Binary search first logical line overlapping visibleCharRange.location
        let firstLineIdx = max(0, lowerBound(cachedLineStarts, target: visibleCharRange.location) - 1)
        let maxCharEnd = NSMaxRange(visibleCharRange)

        for lineIdx in firstLineIdx..<cachedLineStarts.count {
            let charStart = cachedLineStarts[lineIdx]
            if charStart > maxCharEnd && lineIdx > firstLineIdx { break }

            let fragRect: NSRect
            if charStart < nsText.length {
                let glyphIdx = layoutManager.glyphIndexForCharacter(at: charStart)
                fragRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: nil)
            } else {
                // Trailing empty line after final '\n'
                fragRect = layoutManager.extraLineFragmentRect
            }

            guard fragRect.height > 0 else { continue }
            let inTextView = NSRect(x: 0, y: fragRect.minY + textOriginY, width: 1, height: fragRect.height)
            let inRuler = convert(inTextView, from: textView)
            if inRuler.maxY < rect.minY { continue }
            if inRuler.minY > rect.maxY { break }

            drawLineNumber(lineIdx + 1, y: inRuler.minY, lineHeight: inRuler.height, normalAttrs: normalAttrs, activeAttrs: activeAttrs)
        }
    }

    private func drawLineNumber(
        _ number: Int,
        y: CGFloat,
        lineHeight: CGFloat,
        normalAttrs: [NSAttributedString.Key: Any],
        activeAttrs: [NSAttributedString.Key: Any]
    ) {
        let isHighlighted = highlightedLogicalLine == number
        if isHighlighted {
            NSColor(calibratedRed: 0.47, green: 0.40, blue: 0.91, alpha: 0.14).setFill()
            NSRect(x: 0, y: y, width: bounds.width - 1, height: lineHeight).fill()
        }
        let label = "\(number)" as NSString
        let attrs = isHighlighted ? activeAttrs : normalAttrs
        let size = label.size(withAttributes: attrs)
        let drawX = bounds.width - size.width - 8
        let drawY = y + (lineHeight - size.height) * 0.5
        label.draw(at: NSPoint(x: drawX, y: drawY), withAttributes: attrs)
    }

    private func lowerBound(_ array: [Int], target: Int) -> Int {
        var lo = 0
        var hi = array.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if array[mid] < target { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
