import AppKit
import os

/// Native AppKit cell for non-bubble activity rows (tool-call headers, system
/// reminders, skill bodies, subagent summaries). Replaces the per-row
/// `NSHostingController` SwiftUI render with one layer-backed cell, mirroring
/// `ActivityRowChrome`: an icon + a one-line title + badges + a right-aligned
/// timestamp inside a rounded `windowBackgroundColor` box, with a hover-revealed
/// `scope` affordance and a click that opens the overlay / drills into the
/// thread. The `plainSummary` variant (subagent summaries) drops the background,
/// timestamp, scope and click — an indented tertiary line matching
/// `SubagentSummaryRow`. The `quiet` variant (the quiet-tool-rows setting)
/// keeps the click and the hover scope but draws no box at rest, only a hover
/// fill; its badges are text, a group member is indented past the group
/// title's start, and a group title's chevron follows its words. Reused by
/// identifier across the table. (#129)
@MainActor
final class ActivityRowCellView: NSTableCellView {
    private static let log = Logger(subsystem: "com.tbd.app", category: "activity-row-cell")

    // MARK: Chrome constants (mirror ActivityRowChrome)

    private enum Metrics {
        /// EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12).
        static let insetTop: CGFloat = 4
        static let insetLeading: CGFloat = 12
        static let insetBottom: CGFloat = 4
        static let insetTrailing: CGFloat = 12
        /// HStack(spacing: 6) between icon and title.
        static let hStackSpacing: CGFloat = 6
        /// Icon column width (Image…frame(width: 14)).
        static let iconWidth: CGFloat = 14
        /// Spacer(minLength: 8) before the timestamp/scope.
        static let trailingSpacer: CGFloat = 8
        /// Plain subagent-summary leading indent (padding(.leading, 32)).
        static let plainIndent: CGFloat = 32
        static let cornerRadius: CGFloat = 6
        /// Extra leading indent of a quiet row under an open group's title:
        /// one icon column and its gap. The group title has no icon and starts
        /// at the leading inset, so a member's icon sits this far past it, where
        /// an unindented row's title starts.
        static let groupMemberIndent: CGFloat = iconWidth + hStackSpacing
        /// Gap between a quiet row's title and its text badges — about one
        /// space, so "· 1 failed" reads as the end of the title.
        static let quietBadgeGap: CGFloat = 3
        /// Gap before an inline accessory (the quiet group title's chevron).
        static let inlineAccessoryGap: CGFloat = 4
        /// Width of the inline accessory's column; the symbol is drawn
        /// unscaled and centered in it.
        static let inlineAccessoryWidth: CGFloat = 10
    }

    // MARK: Fonts (map SwiftUI text styles → NSFont)

    private static let subheadlineFont = NSFont.preferredFont(forTextStyle: .subheadline)
    private static let caption2Font = NSFont.preferredFont(forTextStyle: .caption2)
    private static let calloutMonoFont = NSFont.monospacedSystemFont(
        ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
    /// A small chevron beside subheadline text, as Claude Desktop draws its
    /// disclosure arrow.
    private static let inlineAccessoryConfiguration = NSImage.SymbolConfiguration(
        pointSize: 9, weight: .semibold)

    // MARK: Subviews

    private let backgroundBox = ActivityRoundedBoxView()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let badgeStack = NSStackView()
    private let timestampField = NSTextField(labelWithString: "")
    private let scopeView = NSImageView()
    /// The accessory drawn right after the title's words (and badges) when the
    /// presentation asks for it inline; `scopeView` is the trailing one.
    private let inlineAccessoryView = NSImageView()

    // MARK: Constraints reconfigured per style

    private var widthConstraint: NSLayoutConstraint!
    private var heightConstraint: NSLayoutConstraint!
    private var iconLeading: NSLayoutConstraint!
    /// Both zeroed for an icon-less presentation, so the title lands exactly on
    /// the row's leading inset instead of hanging off an empty icon column.
    private var iconWidth: NSLayoutConstraint!
    private var titleLeading: NSLayoutConstraint!
    /// The badges' least distance from the title: the chrome gap, or the
    /// smaller quiet one.
    private var badgeMinLeading: NSLayoutConstraint!
    /// Quiet rows with badges only: the badges follow the title at exactly
    /// the quiet gap, so text badges read as the title's last words.
    private var badgeHugsTitle: NSLayoutConstraint!
    /// The inline accessory follows the title, or the badges when there are
    /// any. Exactly one of the two is active.
    private var inlineAfterTitle: NSLayoutConstraint!
    private var inlineAfterBadges: NSLayoutConstraint!

    // MARK: State

    private var onOpen: (() -> Void)?
    private var trackingArea: NSTrackingArea?
    private var currentStyle: ActivityRowPresentation.RowStyle = .chrome
    private var accessoryAlwaysVisible = false
    /// Box fill alpha drives the hover-lift (0.4 → 0.65).
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        widthConstraint = widthAnchor.constraint(equalToConstant: 1)
        heightConstraint = heightAnchor.constraint(equalToConstant: 1)

        backgroundBox.cornerRadius = Metrics.cornerRadius
        backgroundBox.translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = .secondaryLabelColor

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.maximumNumberOfLines = 1
        titleField.lineBreakMode = .byTruncatingTail
        titleField.cell?.lineBreakMode = .byTruncatingTail
        titleField.drawsBackground = false
        titleField.isBezeled = false
        titleField.isEditable = false
        titleField.isSelectable = false
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeStack.translatesAutoresizingMaskIntoConstraints = false
        badgeStack.orientation = .horizontal
        badgeStack.spacing = 4
        badgeStack.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        badgeStack.setContentHuggingPriority(.required, for: .horizontal)

        timestampField.translatesAutoresizingMaskIntoConstraints = false
        timestampField.font = Self.caption2Font
        timestampField.textColor = .tertiaryLabelColor
        timestampField.alignment = .right
        timestampField.drawsBackground = false
        timestampField.isBezeled = false
        timestampField.isEditable = false
        timestampField.isSelectable = false
        timestampField.maximumNumberOfLines = 1
        timestampField.setContentCompressionResistancePriority(.required, for: .horizontal)
        timestampField.setContentHuggingPriority(.required, for: .horizontal)

        scopeView.translatesAutoresizingMaskIntoConstraints = false
        scopeView.image = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)
        scopeView.contentTintColor = .tertiaryLabelColor
        scopeView.imageScaling = .scaleProportionallyDown
        scopeView.alphaValue = 0
        scopeView.setContentCompressionResistancePriority(.required, for: .horizontal)
        scopeView.setContentHuggingPriority(.required, for: .horizontal)

        inlineAccessoryView.translatesAutoresizingMaskIntoConstraints = false
        inlineAccessoryView.contentTintColor = .tertiaryLabelColor
        inlineAccessoryView.imageScaling = .scaleNone
        inlineAccessoryView.isHidden = true
        inlineAccessoryView.setAccessibilityElement(false)
        inlineAccessoryView.setContentCompressionResistancePriority(.required, for: .horizontal)
        inlineAccessoryView.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(backgroundBox)
        addSubview(iconView)
        addSubview(titleField)
        addSubview(badgeStack)
        addSubview(timestampField)
        addSubview(scopeView)
        addSubview(inlineAccessoryView)

        let m = Metrics.self
        iconLeading = iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: m.insetLeading)
        iconWidth = iconView.widthAnchor.constraint(equalToConstant: m.iconWidth)
        titleLeading = titleField.leadingAnchor.constraint(
            equalTo: iconView.trailingAnchor, constant: m.hStackSpacing)
        badgeMinLeading = badgeStack.leadingAnchor.constraint(
            greaterThanOrEqualTo: titleField.trailingAnchor, constant: m.hStackSpacing)
        badgeHugsTitle = badgeStack.leadingAnchor.constraint(
            equalTo: titleField.trailingAnchor, constant: m.quietBadgeGap)
        inlineAfterTitle = inlineAccessoryView.leadingAnchor.constraint(
            equalTo: titleField.trailingAnchor, constant: m.inlineAccessoryGap)
        inlineAfterBadges = inlineAccessoryView.leadingAnchor.constraint(
            equalTo: badgeStack.trailingAnchor, constant: m.inlineAccessoryGap)

        NSLayoutConstraint.activate([
            widthConstraint,
            heightConstraint,

            backgroundBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundBox.topAnchor.constraint(equalTo: topAnchor),
            backgroundBox.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconLeading,
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidth,

            titleLeading,
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),

            badgeMinLeading,
            badgeStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            timestampField.leadingAnchor.constraint(
                greaterThanOrEqualTo: badgeStack.trailingAnchor, constant: m.trailingSpacer),
            timestampField.centerYAnchor.constraint(equalTo: centerYAnchor),

            scopeView.leadingAnchor.constraint(equalTo: timestampField.trailingAnchor, constant: m.hStackSpacing),
            scopeView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -m.insetTrailing),
            scopeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            scopeView.widthAnchor.constraint(equalToConstant: m.iconWidth),

            inlineAfterTitle,
            inlineAccessoryView.trailingAnchor.constraint(
                lessThanOrEqualTo: trailingAnchor, constant: -m.insetTrailing),
            inlineAccessoryView.centerYAnchor.constraint(equalTo: centerYAnchor),
            inlineAccessoryView.widthAnchor.constraint(equalToConstant: m.inlineAccessoryWidth)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Configure

    /// Resets ALL state from `presentation`, pinned to `columnWidth × height`
    /// (the box `heightOfRow` measured). `onOpen` is invoked on click for chrome
    /// and quiet rows that carry a target.
    func configure(
        presentation: ActivityRowPresentation,
        columnWidth: CGFloat,
        height: CGFloat,
        onOpen: (() -> Void)?
    ) {
        currentStyle = presentation.style
        accessoryAlwaysVisible = presentation.accessoryAlwaysVisible
        self.onOpen = onOpen
        hovering = false

        let w = max(columnWidth, 1)
        let h = max(height, 1)
        if abs(widthConstraint.constant - w) > 0.5 { widthConstraint.constant = w }
        if abs(heightConstraint.constant - h) > 0.5 { heightConstraint.constant = h }

        if let icon = presentation.iconSystemName {
            iconView.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            iconView.isHidden = false
            iconWidth.constant = Metrics.iconWidth
            titleLeading.constant = Metrics.hStackSpacing
        } else {
            // Collapse the icon column rather than leaving a hole: an empty
            // 14pt gutter next to sibling rows that fill theirs reads as a
            // failed image, so the title takes the leading inset itself.
            iconView.image = nil
            iconView.isHidden = true
            iconWidth.constant = 0
            titleLeading.constant = 0
        }

        titleField.attributedStringValue = Self.attributedTitle(
            presentation.titleSegments, truncation: presentation.titleTruncation)
        titleField.lineBreakMode = presentation.titleTruncation
        titleField.cell?.lineBreakMode = presentation.titleTruncation
        titleField.toolTip = presentation.titleTooltip
        setAccessibilityLabel(
            presentation.accessibilityLabel
                ?? presentation.titleSegments.map(\.text).joined(separator: " ")
        )
        setAccessibilityRole(onOpen == nil ? .group : .button)

        rebuildBadges(presentation.badges)
        scopeView.image = NSImage(
            systemSymbolName: presentation.accessorySystemName ?? "scope",
            accessibilityDescription: nil
        )

        switch presentation.style {
        case .chrome:
            iconLeading.constant = Metrics.insetLeading
            iconView.contentTintColor = .secondaryLabelColor
            backgroundBox.fillColor = Self.boxColor(hovering: false)
            backgroundBox.isHidden = false
            scopeView.isHidden = false
            scopeView.alphaValue = presentation.accessoryAlwaysVisible ? 0.75 : 0
            if let ts = presentation.timestamp {
                timestampField.stringValue = ts.absoluteShort
                timestampField.isHidden = false
            } else {
                timestampField.stringValue = ""
                timestampField.isHidden = true
            }
        case .quiet:
            iconLeading.constant = Metrics.insetLeading
                + (presentation.indented ? Metrics.groupMemberIndent : 0)
            iconView.contentTintColor = .secondaryLabelColor
            backgroundBox.fillColor = Self.quietBoxColor(hovering: false)
            backgroundBox.isHidden = false
            // An inline accessory replaces the trailing one; otherwise the
            // trailing scope glyph shows on hover, as on a chrome row.
            scopeView.isHidden = presentation.accessoryInline
            scopeView.alphaValue = presentation.accessoryAlwaysVisible && !presentation.accessoryInline ? 0.75 : 0
            timestampField.stringValue = ""
            timestampField.isHidden = true
        case .plainSummary:
            iconLeading.constant = Metrics.plainIndent
            iconView.contentTintColor = .tertiaryLabelColor
            backgroundBox.isHidden = true
            scopeView.isHidden = true
            scopeView.alphaValue = 0
            timestampField.stringValue = ""
            timestampField.isHidden = true
        }

        // Text badges follow a quiet title at one space's width. Ordered so
        // the equality and the minimum gap never conflict: the equality is
        // dropped before the minimum widens, and added only after it narrows.
        let quiet = presentation.style == .quiet
        let hugsTitle = quiet && !presentation.badges.isEmpty
        if !hugsTitle { badgeHugsTitle.isActive = false }
        badgeMinLeading.constant = quiet ? Metrics.quietBadgeGap : Metrics.hStackSpacing
        if hugsTitle { badgeHugsTitle.isActive = true }
        configureInlineAccessory(presentation)
    }

    /// Shows the presentation's accessory right after the title's words, or
    /// after its badges when it has any, or hides the inline accessory.
    private func configureInlineAccessory(_ presentation: ActivityRowPresentation) {
        if presentation.accessoryInline, let name = presentation.accessorySystemName {
            inlineAccessoryView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(Self.inlineAccessoryConfiguration)
            inlineAccessoryView.isHidden = false
        } else {
            inlineAccessoryView.image = nil
            inlineAccessoryView.isHidden = true
        }
        // Deactivate before activating, so the two are never active at once.
        let followsBadges = presentation.accessoryInline && !presentation.badges.isEmpty
        if followsBadges {
            inlineAfterTitle.isActive = false
            inlineAfterBadges.isActive = true
        } else {
            inlineAfterBadges.isActive = false
            inlineAfterTitle.isActive = true
        }
    }

    /// Builds the one-line title `NSAttributedString`, joining segments with a
    /// space and mapping each segment's style to font + color (mirrors the
    /// `Text` styling inside the SwiftUI cards). A leading paragraph style carries
    /// the truncation mode so a single-line field truncates as specified.
    private static func attributedTitle(
        _ segments: [ActivityRowSegment], truncation: NSLineBreakMode
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = truncation
        for (index, segment) in segments.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: " ")) }
            result.append(NSAttributedString(string: segment.text, attributes: attributes(for: segment.style)))
        }
        result.addAttribute(
            .paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
        return result
    }

    private static func attributes(for style: ActivityRowSegment.Style) -> [NSAttributedString.Key: Any] {
        switch style {
        case .primary:
            return [.font: subheadlineFont, .foregroundColor: NSColor.labelColor]
        case .secondary:
            return [.font: subheadlineFont, .foregroundColor: NSColor.secondaryLabelColor]
        case .tertiary:
            return [.font: caption2Font, .foregroundColor: NSColor.tertiaryLabelColor]
        case .monospace:
            return [.font: calloutMonoFont, .foregroundColor: NSColor.secondaryLabelColor]
        }
    }

    /// A badge's label, in the font and color of its kind. A text badge is the
    /// label alone; a capsule badge wraps it in a box.
    private static func makeBadgeLabel(_ badge: ActivityRowBadge) -> NSTextField {
        let label = NSTextField(labelWithString: badge.text)
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        switch badge.kind {
        case .neutral:
            label.font = caption2Font
            label.textColor = .secondaryLabelColor
        case .error:
            label.font = caption2Font
            label.textColor = .systemRed
        case .neutralText:
            label.font = caption2Font
            label.textColor = .tertiaryLabelColor
        case .errorText:
            label.font = subheadlineFont
            label.textColor = .systemRed
        }
        return label
    }

    private func rebuildBadges(_ badges: [ActivityRowBadge]) {
        for view in badgeStack.arrangedSubviews {
            badgeStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for badge in badges {
            badgeStack.addArrangedSubview(Self.makeBadge(badge))
        }
        badgeStack.isHidden = badges.isEmpty
    }

    private static func makeBadge(_ badge: ActivityRowBadge) -> NSView {
        let label = makeBadgeLabel(badge)
        let fill: NSColor
        switch badge.kind {
        case .neutral:
            fill = NSColor.quaternaryLabelColor.withAlphaComponent(0.5)
        case .error:
            fill = NSColor.systemRed.withAlphaComponent(0.2)
        case .neutralText, .errorText:
            // Text, no capsule: the quiet style.
            return label
        }

        let box = ActivityRoundedBoxView()
        box.cornerRadius = 8
        box.translatesAutoresizingMaskIntoConstraints = false
        box.fillColor = fill

        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1)
        ])
        return box
    }

    // MARK: Box color (mirror ActivityRowChrome background)

    private static func boxColor(hovering: Bool) -> NSColor {
        NSColor.windowBackgroundColor.withAlphaComponent(hovering ? 0.65 : 0.4)
    }

    /// The quiet row's box: nothing at rest, and the chrome row's hover fill
    /// under the pointer, so the row still shows what a click will open.
    private static func quietBoxColor(hovering: Bool) -> NSColor {
        hovering ? boxColor(hovering: true) : .clear
    }

    /// Chrome and quiet rows track hover and open on click; a plain summary
    /// does neither.
    private var isInteractive: Bool { currentStyle != .plainSummary }

    // MARK: Hover tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInActiveApp, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive else { return }
        setHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard isInteractive else { return }
        setHover(false)
    }

    private func setHover(_ value: Bool) {
        guard hovering != value else { return }
        hovering = value
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            ctx.allowsImplicitAnimation = true
            scopeView.animator().alphaValue = value || accessoryAlwaysVisible ? 0.8 : 0
        }
        backgroundBox.fillColor = currentStyle == .quiet
            ? Self.quietBoxColor(hovering: value)
            : Self.boxColor(hovering: value)
    }

    // MARK: Click to open

    override func mouseDown(with event: NSEvent) {
        guard isInteractive, let onOpen else {
            super.mouseDown(with: event)
            return
        }
        onOpen()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isInteractive, let onOpen else { return false }
        onOpen()
        return true
    }

    // MARK: Test backstop

    /// Realized drawn height of the cell's content (laid-out subtree height),
    /// for harness render==measure assertions.
    var realizedContentHeight: CGFloat {
        layoutSubtreeIfNeeded()
        return bounds.height
    }
}

/// A layer-backed rounded box (private to the activity cell) that re-resolves its
/// CGColor against the current appearance — the same pattern the bubble cell uses
/// for its tint, replicated here to avoid touching the bubble file. Decorative:
/// never intercepts the mouse, so the cell's own `mouseDown` handles clicks. (#129)
@MainActor
private final class ActivityRoundedBoxView: NSView {
    var fillColor: NSColor = .clear {
        didSet {
            guard fillColor != oldValue else { return }
            needsDisplay = true
        }
    }
    var cornerRadius: CGFloat = 6 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        var resolved: CGColor = fillColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = fillColor.cgColor
        }
        layer?.backgroundColor = resolved
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
