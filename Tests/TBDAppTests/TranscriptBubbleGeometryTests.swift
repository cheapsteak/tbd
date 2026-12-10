import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TBDApp
import TBDShared

/// Locks in the role-dependent horizontal geometry of the table-based chat
/// bubble: assistant messages drop the 52pt opposite-side gutter and span the
/// full column, while user messages keep the gutter (right-anchored bubble).
/// Also pins the VERTICAL chrome, which carries no role/timestamp header line.
@MainActor
struct TranscriptBubbleGeometryTests {
    private let columnWidth: CGFloat = 800

    @Test func assistantBodyWidthDropsGutter() {
        let g = TranscriptBubbleGeometry.self
        // 800 - 24 - 0 == 776 (assistant: no gutter, no body inset).
        let expected = columnWidth
            - g.outerHorizontal(for: .assistant, columnWidth: columnWidth)
            - g.bodyHorizontal(for: .assistant)
        #expect(g.bodyWidth(columnWidth: columnWidth, role: .assistant) == expected)
        #expect(g.bodyWidth(columnWidth: columnWidth, role: .assistant) == 776)
    }

    @Test func userBodyWidthKeepsGutter() {
        let g = TranscriptBubbleGeometry.self
        // 800 - 76 - 22 == 702 (user: gutter + 11pt-per-side bubble padding).
        let expected = columnWidth
            - g.outerHorizontal(for: .user, columnWidth: columnWidth)
            - g.bodyHorizontal(for: .user)
        #expect(g.bodyWidth(columnWidth: columnWidth, role: .user) == expected)
        #expect(g.bodyWidth(columnWidth: columnWidth, role: .user) == 702)
    }

    @Test func bodyHorizontalIsRoleDependent() {
        let g = TranscriptBubbleGeometry.self
        // Assistant content sits flush at the box edge (aligns with header + tool
        // rows); user keeps the visible 11pt-per-side chat-bubble padding.
        #expect(g.bodyHorizontal(for: .assistant) == 0)
        #expect(g.bodyHorizontal(for: .user) == 22)
    }

    @Test func assistantIsWiderThanUser() {
        let g = TranscriptBubbleGeometry.self
        let assistant = g.bodyWidth(columnWidth: columnWidth, role: .assistant)
        let user = g.bodyWidth(columnWidth: columnWidth, role: .user)
        // Assistant is wider by the 52pt gutter folded into the user's outer inset
        // (76 vs 24 == 52) PLUS the 22pt user bubble padding the assistant drops
        // (22 vs 0) == 74.
        #expect(assistant - user == 74)
    }

    @Test func outerHorizontalIsRoleDependent() {
        let g = TranscriptBubbleGeometry.self
        #expect(g.outerHorizontal(for: .assistant, columnWidth: columnWidth) == 24)
        #expect(g.outerHorizontal(for: .user, columnWidth: columnWidth) == 76)
    }

    @Test func narrowUserBubbleDropsOppositeSideGutter() {
        let g = TranscriptBubbleGeometry.self
        #expect(g.outerHorizontal(for: .user, columnWidth: 679) == 24)
        #expect(g.bodyWidth(columnWidth: 679, role: .user) == 633)
    }

    // MARK: - Vertical chrome carries no attribution header

    /// A bubble shows no "Claude · 5:33 PM" header — position and tint say who
    /// spoke — so the row's fixed chrome budgets NOTHING for a header line or a
    /// header→body gap. If either crept back into `rowHeight`, every row would
    /// reserve dead space above its prose and this goes red.
    @Test func rowHeightChromeBudgetsNoHeaderLine() {
        let g = TranscriptBubbleGeometry.self
        #expect(g.rowHeight(blocksHeight: 0, role: .assistant, quiet: false)
            == g.bodyVertical + g.outerVertical * 2)
        #expect(g.rowHeight(blocksHeight: 100, role: .assistant, quiet: false) == 132)
        #expect(g.rowHeight(blocksHeight: 100, role: .user, quiet: false) == 132)
        // …and neither role budgets a header line at all.
        #expect(g.headerHeight(for: .assistant) == 0)
        #expect(g.headerHeight(for: .user) == 0)
        // With no header between them, `outerVertical` is the ONLY separation
        // between adjacent bubbles — a 16pt gutter.
        #expect(g.outerVertical == 8)
        #expect(g.bodyVertical == 16)
    }

    // MARK: - Quieter tool rows: space around Claude's messages

    /// `docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.6: with the setting
    /// on, an assistant message, which draws no bubble, drops its 8 pt inner
    /// padding above and below and keeps the 8 pt outer padding. A user or peer
    /// message draws a bubble and keeps both under either setting; with the
    /// setting off every role pads exactly as `bodyVertical` says.
    @Test func quietAssistantDropsOnlyItsInnerVerticalPadding() {
        let g = TranscriptBubbleGeometry.self
        #expect(g.bodyVerticalPadding(for: .assistant, quiet: false) == g.bodyVertical)
        #expect(g.bodyVerticalPadding(for: .assistant, quiet: true) == 0)
        #expect(g.rowHeight(blocksHeight: 100, role: .assistant, quiet: true) == 116)
        #expect(g.rowHeight(blocksHeight: 100, role: .assistant, quiet: false)
            - g.rowHeight(blocksHeight: 100, role: .assistant, quiet: true) == 16)
        #expect(g.rowHeight(stackHeight: 100, role: .assistant, quiet: true) == 116)
        for role in [TranscriptBubbleGeometry.Role.user, .peer] {
            #expect(g.bodyVerticalPadding(for: role, quiet: true) == g.bodyVertical)
            #expect(g.bodyVerticalPadding(for: role, quiet: false) == g.bodyVertical)
            let quietHeight = g.rowHeight(blocksHeight: 100, role: role, quiet: true)
            let plainHeight = g.rowHeight(blocksHeight: 100, role: role, quiet: false)
            #expect(quietHeight == plainHeight, "\(role): quiet \(quietHeight) vs off \(plainHeight)")
        }
    }

    /// Measure == render under both settings, for every role, through ONE
    /// reused cell — the table recycles a bubble cell across roles and across a
    /// change of setting, so `configure` must reset the vertical insets every
    /// time. `realizedRowHeight` reads the drawn box, so an inset left over from
    /// the previous configuration shows up as a 16 pt mismatch.
    @Test func reusedCellRealizesAtTheReservedHeightUnderEitherSetting() {
        let sender = PeerSender(
            name: "Acme Deploy Watch", from: "uds:/tmp/cc-socks/4242.sock",
            verified: true, pid: 4242)
        let body = "Deploy finished on acme-prod, and the release note draft is waiting for review."
        let items: [TranscriptItem] = [
            .assistantText(id: "a", text: body, timestamp: nil, usage: nil),
            .userPrompt(id: "u", text: body, timestamp: nil),
            .peerMessage(id: "p", sender: sender, text: body, deliveredPayload: nil, timestamp: nil)
        ]
        let cell = TranscriptBubbleCellView()
        // Quiet then off then quiet again, so each role lands on a cell last
        // configured under the other setting, or as another role.
        for quiet in [true, false, true] {
            for item in items {
                let reserved = Self.configure(cell, item: item, quiet: quiet, columnWidth: columnWidth)
                let realized = cell.realizedRowHeight
                #expect(abs(realized - reserved) <= 1.0,
                        "\(item.id) quiet=\(quiet): realized=\(realized) reserved=\(reserved)")
            }
        }

        // The same assistant message, configured under each setting: the drawn
        // row is 16 pt shorter with the setting on.
        let assistant = items[0]
        _ = Self.configure(cell, item: assistant, quiet: false, columnWidth: columnWidth)
        let plainRealized = cell.realizedRowHeight
        _ = Self.configure(cell, item: assistant, quiet: true, columnWidth: columnWidth)
        let quietRealized = cell.realizedRowHeight
        #expect(abs((plainRealized - quietRealized) - 16) <= 1.0,
                "off=\(plainRealized) quiet=\(quietRealized)")
    }

    /// Configures `cell` for `item` the way the table does — measured blocks,
    /// the reserved row height for the role and setting — and lays it out.
    /// Returns the reserved row height.
    private static func configure(
        _ cell: TranscriptBubbleCellView, item: TranscriptItem, quiet: Bool, columnWidth: CGFloat
    ) -> CGFloat {
        let role = TranscriptBubbleGeometry.role(for: item)
        let blocks = TranscriptBubbleGeometry.composedBlocks(
            for: item, badgeUsage: nil, linkResolver: nil)
        let bodyWidth = TranscriptBubbleGeometry.bodyWidth(columnWidth: columnWidth, role: role)
        let measurer = MessageBlockMeasurer()
        let heights = measurer.blockHeights(blocks, bodyWidth: bodyWidth)
        let reserved = TranscriptBubbleGeometry.rowHeight(
            blocksHeight: measurer.blocksHeight(fromBlockHeights: heights), role: role, quiet: quiet)
        cell.configure(
            blocks: blocks,
            blockHeights: heights,
            sourceText: TranscriptBubbleGeometry.text(for: item),
            role: role,
            quiet: quiet,
            peerHeader: TranscriptBubbleGeometry.peerHeader(for: item, worktrees: [], navigate: nil),
            accessibilityAttribution: TranscriptBubbleGeometry.accessibilityAttribution(for: item),
            bodyWidth: bodyWidth,
            columnWidth: columnWidth,
            cachedHeight: reserved,
            onLinkClicked: nil,
            onShowDelivered: nil)
        cell.layoutSubtreeIfNeeded()
        return reserved
    }

    /// The attribution string still exists, but only as spoken text: the native
    /// cell draws none of it, and carries it as the cell's accessibility label so
    /// VoiceOver users keep speaker identity.
    @Test func nativeBubbleCellDrawsNoHeaderButSpeaksTheAttribution() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let item = TranscriptItem.assistantText(id: "a", text: "hello", timestamp: date, usage: nil)
        let attribution = TranscriptBubbleGeometry.accessibilityAttribution(for: item)
        #expect(attribution.hasPrefix("Claude · "))

        let blocks = TranscriptBubbleGeometry.composedBlocks(
            for: item, badgeUsage: nil, linkResolver: nil)
        let bodyWidth = TranscriptBubbleGeometry.bodyWidth(columnWidth: columnWidth, role: .assistant)
        let measurer = MessageBlockMeasurer()
        let heights = measurer.blockHeights(blocks, bodyWidth: bodyWidth)
        let rowHeight = TranscriptBubbleGeometry.rowHeight(
            blocksHeight: measurer.blocksHeight(fromBlockHeights: heights), role: .assistant, quiet: false)

        let cell = TranscriptBubbleCellView()
        cell.configure(
            blocks: blocks, blockHeights: heights, sourceText: "hello",
            role: .assistant, quiet: false, peerHeader: nil, accessibilityAttribution: attribution,
            bodyWidth: bodyWidth, columnWidth: columnWidth, cachedHeight: rowHeight,
            onLinkClicked: nil, onShowDelivered: nil)
        cell.layoutSubtreeIfNeeded()

        // Spoken, not drawn.
        #expect(cell.accessibilityLabel() == attribution)
        let drawn = Self.drawnStrings(in: cell)
        #expect(drawn == ["hello"], "the bubble must draw its prose and nothing else, got \(drawn)")

        // …and no dead space is left where the header used to be: the realized
        // subtree is exactly the row height the table reserved.
        #expect(abs(cell.realizedRowHeight - rowHeight) <= 1.0,
                "realized=\(cell.realizedRowHeight) reserved=\(rowHeight)")
    }

    /// The SwiftUI bubble must not grow a header the native cell dropped (this
    /// repo's standing two-renderer trap). Both paths lay the same one-line
    /// message out, so their heights agree to well under one caption2 line — the
    /// header the two used to share was a caption2 line plus a 3pt gap, so its
    /// return on either side breaks this.
    @Test func swiftUIBubbleMatchesTheNativeHeaderlessHeight() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let item = TranscriptItem.assistantText(id: "a", text: "hello", timestamp: date, usage: nil)

        let controller = NSHostingController(rootView: ChatBubbleView(item: item))
        controller.sizingOptions = [.preferredContentSize]
        let swiftHeight = controller.sizeThatFits(
            in: NSSize(width: columnWidth, height: .greatestFiniteMagnitude)).height
        // DEFENSIVE SKIP: SwiftUI measurement collapses to 0 in a fully headless
        // environment (same posture as TranscriptRowLayoutTests).
        guard swiftHeight > 0 else { return }

        let blocks = TranscriptBubbleGeometry.composedBlocks(
            for: item, badgeUsage: nil, linkResolver: nil)
        let bodyWidth = TranscriptBubbleGeometry.bodyWidth(columnWidth: columnWidth, role: .assistant)
        let nativeHeight = TranscriptBubbleGeometry.rowHeight(
            blocksHeight: MessageBlockMeasurer().blocksHeight(blocks, bodyWidth: bodyWidth),
            role: .assistant, quiet: false)

        let caption = NSFont.preferredFont(forTextStyle: .caption2)
        let captionLine = ceil(caption.ascender - caption.descender + caption.leading)
        #expect(abs(swiftHeight - nativeHeight) < captionLine,
                Comment(rawValue: "SwiftUI bubble (\(swiftHeight)) and native row (\(nativeHeight)) "
                    + "differ by at least a caption2 line (\(captionLine)) — one is drawing a header"))
    }

    /// Every string actually drawn by `view`'s subtree (label fields + prose text
    /// views), trimmed, in tree order.
    private static func drawnStrings(in view: NSView) -> [String] {
        var found: [String] = []
        func walk(_ v: NSView) {
            if let field = v as? NSTextField {
                found.append(field.stringValue)
            } else if let text = v as? NSTextView {
                found.append(text.string)
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
