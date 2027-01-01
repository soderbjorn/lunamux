/// Bottom tab dock for the switcher-style overview — the iOS port of Android's
/// `TabDock.kt`.
///
/// The overview renders tabs as an app-switcher card row (`SwitcherCardRow` in
/// `OverviewView.swift`); this dock is the analogue of the OS switcher's app-icon
/// row beneath the cards: one compact labelled chip per tab, so every tab stays
/// visible and directly reachable wherever the row is flung.
///
/// Semantics mirror the row's browse-vs-commit split:
///  - tapping a **non-centred** chip only centres that tab's card (no server
///    command);
///  - tapping the **centred** chip opens that tab's focused pane — the same
///    commit a tap on the centred card performs;
///  - long-pressing a chip opens the tab menu (rename / listing toggles / close);
///  - a trailing `⋮` lists unlisted (hidden) tabs; picking one activates it
///    server-side so it surfaces in the row.
///
/// This replaces the former top `OverviewTabStrip`.
///
/// - SeeAlso: `OverviewView`
/// - SeeAlso: `SwitcherMotion`
import SwiftUI
import Client

/// Scale of a chip a full card away from the focus.
private let dockSiblingScale: CGFloat = 0.78

/// Opacity of a chip a full card away from the focus.
private let dockSiblingAlpha: CGFloat = 0.50

/// Gap between chips, uniform whatever their scale — see ``DockLayout``.
private let dockChipGap: CGFloat = 6

/// How far out of focus the slot at `index` is when the row sits at `focus`,
/// from 1 (fully focused) down to 0, handed over across one card of movement.
///
/// - Parameters:
///   - index: the slot's index.
///   - focus: the row's fractional card index.
/// - Returns: the emphasis, 0…1.
private func dockEmphasis(_ index: Int, _ focus: CGFloat) -> CGFloat {
    min(max(1 - abs(CGFloat(index) - focus), 0), 1)
}

/// The scale the slot at `index` is drawn at: full size at the focus,
/// ``dockSiblingScale`` a card away. Also what ``DockLayout`` walks, so the drawn
/// size and the laid-out gap can never disagree.
///
/// - Parameters:
///   - index: the slot's index.
///   - focus: the row's fractional card index.
/// - Returns: the scale factor.
private func dockScale(_ index: Int, _ focus: CGFloat) -> CGFloat {
    dockSiblingScale + (1 - dockSiblingScale) * dockEmphasis(index, focus)
}

/// The switcher's bottom tab dock: one chip per tab (status dot + title), the
/// focused tab at the front, with the tab menu on long-press and the
/// unlisted-tabs `⋮` at the end.
///
/// The strip is not a scroller. It follows the card row's *continuous* position:
/// the chip under the visible card sits in the middle of the dock, and while a
/// drag or settle is in flight the whole strip slides with it, the focus handing
/// over between two chips fractionally rather than jumping when the centred card
/// changes. Nothing here animates on its own — the motion *is* the row's.
///
/// Composed by `OverviewView` below the card row (hidden while editing a layout,
/// whose gestures own the screen).
struct TabDock: View {
    /// The visible tabs, in row order.
    let tabs: [Client.OverviewBackingViewModel.OverviewTab]
    /// Hidden tabs not in ``tabs``; surfaced via the trailing `⋮`.
    let unlistedTabs: [Client.OverviewBackingViewModel.UnlistedTab]
    /// The row whose position the dock follows.
    let motion: SwitcherMotion
    /// Whether "Close Tab" is offered (false for the last tab).
    let closeEnabled: Bool
    /// Centre the card at the given index (no server command).
    let onCenter: (Int) -> Void
    /// Open the given tab's focused pane (commits the tab).
    let onDive: (Client.OverviewBackingViewModel.OverviewTab) -> Void
    /// Activate an unlisted tab by id (it then surfaces in the row).
    let onActivateUnlisted: (String) -> Void
    let onRename: (Client.OverviewBackingViewModel.OverviewTab) -> Void
    /// Flip the tab's hidden-from-tab-strip ("unlisted") flag.
    let onToggleHidden: (Client.OverviewBackingViewModel.OverviewTab) -> Void
    /// Flip the tab's hidden-from-sidebar flag.
    let onToggleSidebarHidden: (Client.OverviewBackingViewModel.OverviewTab) -> Void
    let onClose: (Client.OverviewBackingViewModel.OverviewTab) -> Void

    var body: some View {
        let focus = motion.position
        let centered = motion.centeredIndex
        DockLayout(focus: focus, tabCount: tabs.count, gap: dockChipGap) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                DockChip(tab: tab, centered: index == centered)
                    .scaleEffect(dockScale(index, focus))
                    .opacity(dockSiblingAlpha + (1 - dockSiblingAlpha) * dockEmphasis(index, focus))
                    .onTapGesture {
                        if index == centered { onDive(tab) } else { onCenter(index) }
                    }
                    .contextMenu { tabMenu(tab) }
            }
            // The overflow menu travels with the strip like everything else, or it
            // would sit past the dock's right edge and be clipped away — and with
            // it the only route back to a hidden tab.
            if !unlistedTabs.isEmpty {
                unlistedMenu
                    .scaleEffect(dockScale(tabs.count, focus))
                    .opacity(dockSiblingAlpha + (1 - dockSiblingAlpha) * dockEmphasis(tabs.count, focus))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .clipped()
        .background(Palette.background)
    }

    /// The per-tab long-press menu: rename, the two listing toggles (tab strip /
    /// sidebar — orthogonal flags, each labelled by its current state, worded as
    /// on web/Electron), and close.
    @ViewBuilder
    private func tabMenu(_ tab: Client.OverviewBackingViewModel.OverviewTab) -> some View {
        Button { onRename(tab) } label: { Label("Rename\u{2026}", systemImage: "pencil") }
        Button { onToggleHidden(tab) } label: {
            Label(
                tab.isHidden ? "Show in tab bar" : "Hide in tab bar",
                systemImage: tab.isHidden ? "eye" : "eye.slash"
            )
        }
        Button { onToggleSidebarHidden(tab) } label: {
            Label(
                tab.isHiddenFromSidebar ? "Show in side bar" : "Hide in side bar",
                systemImage: tab.isHiddenFromSidebar ? "eye" : "eye.slash"
            )
        }
        if closeEnabled {
            Divider()
            Button(role: .destructive) { onClose(tab) } label: { Label("Close Tab", systemImage: "xmark") }
        }
    }

    /// The trailing `⋮` listing unlisted tabs; picking one activates it.
    private var unlistedMenu: some View {
        Menu {
            ForEach(unlistedTabs, id: \.id) { tab in
                Button {
                    onActivateUnlisted(tab.id)
                } label: {
                    Label(tab.title.isEmpty ? "(untitled)" : tab.title, systemImage: "rectangle.stack")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(Palette.textSecondary)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Unlisted tabs")
    }
}

/// One dock chip: an aggregate status dot (when working/waiting) and the title.
///
/// The centred chip is filled and outlined in the accent; the server-active tab's
/// label carries the accent even while the row is browsing elsewhere — the only
/// cue left for it once the cards stopped ringing themselves in accent.
private struct DockChip: View {
    let tab: Client.OverviewBackingViewModel.OverviewTab
    let centered: Bool
    @Environment(\.horizontalSizeClass) private var hSize

    var body: some View {
        HStack(spacing: hSize.scaled(4)) {
            if tab.aggregateState != nil {
                StatusDot(state: tab.aggregateState, box: hSize.scaled(12))
            }
            Text(tab.title)
                .font(hSize.pick(.subheadline, .title3))
                .lineLimit(1)
                .frame(maxWidth: hSize.scaled(120), alignment: .leading)
                .foregroundStyle(centered || tab.isActive ? Palette.headerAccent : Palette.textSecondary)
        }
        .padding(.horizontal, hSize.scaled(12))
        .padding(.vertical, hSize.scaled(6))
        .background(
            RoundedRectangle(cornerRadius: 8).fill(centered ? Palette.headerAccent.opacity(0.18) : Palette.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8).stroke(
                centered ? Palette.headerAccent : Palette.textSecondary.opacity(0.4),
                lineWidth: centered ? 2 : 1
            )
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Places the dock's slots so the focused one sits at the centre and every
/// *visible* gap is ``dockChipGap``.
///
/// Laying the strip out from scaled widths is the point: a chip shrunk about its
/// own centre leaves half its lost width as a hole on each side, and since titles
/// differ in length the gaps would come out uneven. Walking the scaled widths
/// keeps them equal. A `Layout` rather than measured preferences, so the widths
/// are always this pass's — never a stale or zero measurement from before the
/// strip was placed.
private struct DockLayout: Layout {
    /// The row's fractional card index.
    let focus: CGFloat
    /// How many leading slots are tabs (the `⋮` after them can't be focused).
    let tabCount: Int
    /// The visible gap between slots.
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        let natural = sizes.map(\.width).reduce(0, +) + gap * CGFloat(max(0, sizes.count - 1))
        return CGSize(width: proposal.width ?? natural, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var centres: [CGFloat] = []
        centres.reserveCapacity(sizes.count)
        var left: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            let scaled = size.width * dockScale(index, focus)
            centres.append(left + scaled / 2)
            left += scaled + gap
        }
        // The point the dock centres on: one chip's centre, or a blend of two
        // while the row is between cards.
        let lastTab = max(0, min(tabCount, sizes.count) - 1)
        let position = min(max(focus, 0), CGFloat(lastTab))
        let low = Int(position.rounded(.down))
        let high = min(low + 1, lastTab)
        let fraction = position - CGFloat(low)
        let focusCentre = centres[low] * (1 - fraction) + centres[high] * fraction
        for (index, subview) in subviews.enumerated() {
            let x = bounds.midX - focusCentre + centres[index]
            subview.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .center,
                proposal: ProposedViewSize(sizes[index])
            )
        }
    }
}
