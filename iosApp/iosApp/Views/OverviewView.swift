import SwiftUI
import QuartzCore
import Client

/// Name of the stable canvas coordinate space edit-mode move/resize drags are
/// measured in (see the note on `ExposeCanvas`'s `.coordinateSpace`).
private let overviewCanvasSpace = "overviewCanvas"

/// The switcher's vertical rhythm: the gap above the cards, between the cards
/// and the dock, and below the dock, all the same, so the dock reads as one of
/// three evenly spaced bands rather than as stuck to the bottom edge.
private let switcherEdgeGap: CGFloat = 12

/// Corner radius of a switcher card.
private let switcherCardCorner: CGFloat = 20

/// Distance between two cards. Constant across the zoom levels: at
/// ``SwitcherZoom/out`` a proportional gap left the cards nearly touching.
private let switcherCardGap: CGFloat = 16

/// How much of a card has to be on screen for a tap on it to open it rather than
/// merely centre it. Above half, it is the card the user is looking at.
private let cardTapDiveFraction: CGFloat = 0.55

/// How long after a dive another is ignored, so two handlers seeing one tap
/// cannot push two terminals — short enough that a dive interrupted by Back does
/// not leave the switcher unable to open anything.
private let diveDebounce: CFTimeInterval = 0.4

/// Graphical "overview" mode for the Sessions screen (issues #44, #58), in the
/// **app-switcher idiom** — the iOS port of Android's `OverviewContent`.
///
/// One rounded card per tab (each a scaled exposé of that tab's pane layout,
/// with live terminal previews) sits in a free-flinging, centre-snapping row, so
/// moving across many tabs is one gesture; a labelled tab dock below follows the
/// row for orientation and direct jumps (see `TabDock`). Pinching the row moves
/// it between three card sizes (`SwitcherZoom`), from one card to read to a row
/// to survey.
///
/// **Browsing is not committing.** Flinging the row never activates a tab
/// server-side; only opening a pane does, exactly like the OS switcher, where
/// scrubbing through cards changes nothing until you pick one. The browsed card
/// is published as `OverviewViewModel.browsedTabId`, so the toolbar's New window
/// and Layout act on the card the user is looking at.
///
/// Window management (issue #58) is layered on the centred card's canvas:
///  - Tapping a pane focuses it and opens its full-screen route — for a terminal
///    with a zoom out of the pane (see `DiveTransition`).
///  - Long-pressing a pane opens a **context menu** (Open / Maximize / Restore /
///    Minimize / Move or resize / Rename / Close).
///  - "Move or resize" expands that tab to the full surface in an **edit-layout
///    mode** where every pane can be dragged and corner-resized; a banner offers
///    Done.
///  - Minimized panes appear in a strip at the bottom of their card; tapping one
///    restores it.
///
/// All decisions (geometry maths, `LAYOUT_STATE` authoring, the edit/drag state)
/// live in the shared `OverviewBackingViewModel` (via `OverviewViewModel`) so
/// iOS and Android render the same model; this file is the SwiftUI front-end.
/// The view-model is **hoisted** from `TreeView` so the toolbar's New window /
/// Layout actions drive the same instance.
///
/// - SeeAlso: `OverviewViewModel`
/// - SeeAlso: `SwitcherMotion`
/// - SeeAlso: `TabDock`
/// - SeeAlso: `MiniTerminalRegistry`
struct OverviewView: View {
    /// Shared overview model, hoisted from `TreeView` so the toolbar shares it.
    @Bindable var viewModel: OverviewViewModel
    /// Open a terminal pane, by session id and pane (leaf) id.
    var onOpenTerminal: (String, String) -> Void
    var onOpenFileBrowser: (String) -> Void
    var onOpenGit: (String) -> Void

    /// One registry for the whole overview: it owns the terminal miniatures'
    /// sockets/emulators so they survive the row being flung. Created on appear
    /// once a live client is available, torn down on disappear.
    @State private var registry: MiniTerminalRegistry?

    /// The zoom posture the row is laid out at, read from local state once: from
    /// then on the row owns it, and a pinch is the only thing that changes it.
    @State private var zoom: SwitcherZoom = .persisted

    /// When the last dive happened, for ``diveDebounce``.
    @State private var lastDive: CFTimeInterval = 0

    /// Rename / close targets raised from a pane's (or dock chip's) context
    /// menu. Drive the rename alert and the close confirmation dialog.
    @State private var renameTarget: PaneTarget?
    @State private var renameText: String = ""
    @State private var closeTarget: PaneTarget?

    /// Rename / close targets raised from a tab chip's context menu. Drive the
    /// tab rename alert and the tab close confirmation dialog.
    @State private var renameTabTarget: PaneTarget?
    @State private var renameTabText: String = ""
    @State private var closeTabTarget: PaneTarget?

    /// The system appearance; the thumbnails' palette follows it.
    @Environment(\.colorScheme) private var colorScheme

    /// The row's position and physics, owned by the view-model.
    private var motion: SwitcherMotion { viewModel.switcher }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.background)
            .onAppear {
                if registry == nil, let client = ConnectionHolder.shared.client {
                    registry = MiniTerminalRegistry(client: client)
                }
                viewModel.start()
                syncRow()
            }
            .onDisappear {
                viewModel.stop()
                registry?.close()
                registry = nil
                viewModel.browsedTabId = nil
            }
            .onChange(of: viewModel.tabs.map(\.id)) { _, ids in
                // A tab being edited can go away under us — closed or hidden from
                // another client, or a world switch. Nothing would render its edit
                // surface then, so leave edit mode.
                if let editing = viewModel.editTabId, !ids.contains(editing) {
                    viewModel.exitEdit()
                }
                syncRow()
            }
            .onChange(of: viewModel.worldId) { _, _ in syncRow() }
            .onChange(of: viewModel.activeTabId) { _, id in followServerActiveTab(id) }
            .onChange(of: motion.centeredIndex) { _, _ in publishBrowsedTab() }
            .onChange(of: colorScheme) { _, _ in registry?.paletteChanged() }
            .modifier(OverviewDialogs(
                renameTarget: $renameTarget,
                renameText: $renameText,
                closeTarget: $closeTarget,
                onClose: { viewModel.closePane(paneId: $0) },
                renameTabTarget: $renameTabTarget,
                renameTabText: $renameTabText,
                closeTabTarget: $closeTabTarget
            ))
    }

    /// The disconnected / empty placeholders, the full-surface edit canvas, or
    /// the switcher card row over its dock.
    @ViewBuilder
    private var content: some View {
        if !viewModel.isConnected {
            placeholder("Disconnected")
        } else if viewModel.tabs.isEmpty {
            placeholder("No tabs")
        } else if let editing = viewModel.tabs.first(where: { $0.id == viewModel.editTabId }) {
            // Editing expands the tab to the full surface, so move and resize keep
            // their precision; the dock is hidden because its chips would compete
            // for the drags.
            VStack(spacing: 0) {
                EditBanner { viewModel.exitEdit() }
                canvas(for: editing, editing: true)
            }
        } else {
            VStack(spacing: 0) {
                SwitcherCardRow(
                    tabs: viewModel.tabs,
                    motion: motion,
                    zoom: $zoom,
                    onCenter: { motion.scroll(to: $0) },
                    onDiveTab: { diveIntoTab($0) }
                ) { tab in
                    canvas(for: tab, editing: false)
                }
                .padding(.top, switcherEdgeGap)

                TabDock(
                    tabs: viewModel.tabs,
                    unlistedTabs: viewModel.unlistedTabs,
                    motion: motion,
                    closeEnabled: viewModel.tabs.count > 1,
                    onCenter: { motion.scroll(to: $0) },
                    onDive: { diveIntoTab($0) },
                    onActivateUnlisted: { viewModel.setActiveTab($0) },
                    onRename: { tab in
                        renameTabText = tab.title
                        renameTabTarget = PaneTarget(id: tab.id, title: tab.title)
                    },
                    onToggleHidden: { tab in
                        viewModel.setTabHidden(tabId: tab.id, hidden: !tab.isHidden)
                    },
                    onToggleSidebarHidden: { tab in
                        viewModel.setTabHiddenFromSidebar(tabId: tab.id, hidden: !tab.isHiddenFromSidebar)
                    },
                    onClose: { tab in
                        closeTabTarget = PaneTarget(id: tab.id, title: tab.title)
                    }
                )
                .padding(.vertical, switcherEdgeGap)
            }
        }
    }

    /// The exposé canvas for one tab, wired to this view's callbacks — shared by
    /// a switcher card and the full-surface edit canvas.
    private func canvas(for tab: Client.OverviewBackingViewModel.OverviewTab, editing: Bool) -> some View {
        ExposeCanvas(
            tab: tab,
            editing: editing,
            drag: viewModel.drag?.tabId == tab.id ? viewModel.drag : nil,
            registry: registry,
            viewModel: viewModel,
            onOpen: { pane in divePane(tab, pane) },
            onRename: { leaf in beginRename(leaf) },
            onClose: { leaf in closeTarget = PaneTarget(id: leaf.id, title: leaf.title) }
        )
    }

    // MARK: Row ↔ model

    /// Keep the row in step with the tab list: adopt its count, and centre the
    /// active tab the first time a world's tabs arrive (a world shows a disjoint
    /// tab list, so its index from another world means nothing).
    ///
    /// The row's position lives in the view-model, so coming back from a pane
    /// leaves it where it was rather than re-seeding it.
    private func syncRow() {
        let tabs = viewModel.tabs
        motion.setCount(tabs.count)
        guard !tabs.isEmpty else { return }
        let worldKey = viewModel.worldId ?? ""
        if viewModel.switcherSeededWorld != worldKey {
            viewModel.switcherSeededWorld = worldKey
            motion.jump(to: tabs.firstIndex { $0.id == viewModel.activeTabId } ?? 0)
        }
        publishBrowsedTab()
    }

    /// One-way server→row sync: an external active-tab change (desktop, another
    /// phone, an unlisted tab picked from the dock) re-centres the row — but never
    /// mid-gesture, where the user's fling wins over a remote echo. Keyed on
    /// *which* tab is active, so closing a tab ahead of it does not yank the row.
    private func followServerActiveTab(_ id: String?) {
        syncRow()
        guard let index = viewModel.tabs.firstIndex(where: { $0.id == id }) else { return }
        if !motion.isInteracting, motion.restingIndex != index {
            motion.scroll(to: index)
        }
    }

    /// Publish the browsed card, so the toolbar targets what the user sees.
    private func publishBrowsedTab() {
        let tabs = viewModel.tabs
        let index = motion.centeredIndex
        let id = tabs.indices.contains(index) ? tabs[index].id : nil
        if viewModel.browsedTabId != id { viewModel.browsedTabId = id }
    }

    // MARK: Diving

    /// Open `pane` — the ONLY thing that commits a tab server-side: activate the
    /// tab (browsing never did), focus the pane, and navigate at once (the server
    /// round-trip stays async). Debounced so one tap cannot push twice.
    private func divePane(
        _ tab: Client.OverviewBackingViewModel.OverviewTab,
        _ pane: Client.OverviewBackingViewModel.OverviewPane
    ) {
        let now = CACurrentMediaTime()
        guard now - lastDive > diveDebounce else { return }
        lastDive = now
        viewModel.activateAndFocus(tabId: tab.id, paneId: pane.leaf.id, activate: !tab.isActive)
        switch leafKind(pane.leaf) {
        case .fileBrowser: onOpenFileBrowser(pane.leaf.id)
        case .git: onOpenGit(pane.leaf.id)
        case .terminal, .empty: onOpenTerminal(pane.leaf.sessionId, pane.leaf.id)
        }
    }

    /// Open a tab rather than a specific pane: its focused pane, else the topmost.
    /// Shared by the dock's centred chip and a tap on a readable neighbour card —
    /// both mean "open the tab I can see".
    private func diveIntoTab(_ tab: Client.OverviewBackingViewModel.OverviewTab) {
        if let target = tab.panes.first(where: { $0.isFocused }) ?? tab.panes.max(by: { $0.z < $1.z }) {
            divePane(tab, target)
        } else if !tab.isActive {
            // Every pane is docked, so there is nothing to open — activate the
            // tab instead, or the tap reads as a dead button.
            viewModel.setActiveTab(tab.id)
        }
    }

    private func beginRename(_ leaf: Client.LeafNode) {
        renameText = leaf.title
        renameTarget = PaneTarget(id: leaf.id, title: leaf.title)
    }

    /// A centered dim caption for the disconnected / empty states.
    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(Palette.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A pane targeted by the rename alert or close confirmation.
struct PaneTarget: Identifiable {
    let id: String
    let title: String
}

// MARK: - Dialogs

/// The overview's rename alert + close confirmation, extracted into a modifier
/// to keep `OverviewView.body` small enough for SwiftUI's type checker (the
/// same pattern as `TreeDialogsModifier`).
private struct OverviewDialogs: ViewModifier {
    @Binding var renameTarget: PaneTarget?
    @Binding var renameText: String
    @Binding var closeTarget: PaneTarget?
    let onClose: (String) -> Void
    @Binding var renameTabTarget: PaneTarget?
    @Binding var renameTabText: String
    @Binding var closeTabTarget: PaneTarget?

    func body(content: Content) -> some View {
        content
            .alert(
                "Rename Window",
                isPresented: .init(
                    get: { renameTarget != nil },
                    set: { if !$0 { renameTarget = nil } }
                ),
                presenting: renameTarget
            ) { target in
                TextField("Name", text: $renameText)
                Button("Rename") {
                    commitRename(target)
                    renameTarget = nil
                }
                Button("Cancel", role: .cancel) { renameTarget = nil }
            } message: { _ in
                Text("Leave empty to use the window's working directory as its name.")
            }
            .confirmationDialog(
                closeTarget.map { "Close \u{201C}\($0.title)\u{201D}?" } ?? "",
                isPresented: .init(
                    get: { closeTarget != nil },
                    set: { if !$0 { closeTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: closeTarget
            ) { target in
                Button("Close Window", role: .destructive) {
                    onClose(target.id)
                    closeTarget = nil
                }
                Button("Cancel", role: .cancel) { closeTarget = nil }
            } message: { _ in
                Text("The window's session will be ended.")
            }
            .alert(
                "Rename Tab",
                isPresented: .init(
                    get: { renameTabTarget != nil },
                    set: { if !$0 { renameTabTarget = nil } }
                ),
                presenting: renameTabTarget
            ) { target in
                TextField("Name", text: $renameTabText)
                Button("Rename") {
                    commitTabRename(target)
                    renameTabTarget = nil
                }
                Button("Cancel", role: .cancel) { renameTabTarget = nil }
            }
            .confirmationDialog(
                closeTabTarget.map { "Close \u{201C}\($0.title)\u{201D}?" } ?? "",
                isPresented: .init(
                    get: { closeTabTarget != nil },
                    set: { if !$0 { closeTabTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: closeTabTarget
            ) { target in
                Button("Close Tab", role: .destructive) {
                    closeTab(target)
                    closeTabTarget = nil
                }
                Button("Cancel", role: .cancel) { closeTabTarget = nil }
            } message: { _ in
                Text("All windows in this tab will be closed and their sessions ended.")
            }
    }

    /// Commit the rename; a blank title clears the custom name so the pane falls
    /// back to its cwd-derived title.
    private func commitRename(_ target: PaneTarget) {
        let trimmed = renameText.trimmingCharacters(in: .whitespaces)
        guard let socket = ConnectionHolder.shared.windowSocket else { return }
        Task {
            try? await Client.PaneActionsKt.renamePane(
                socket: socket, paneId: target.id, title: trimmed
            )
        }
    }

    /// Commit a tab rename. A tab always carries a name, so a blank entry is
    /// ignored rather than clearing it (unlike a pane).
    private func commitTabRename(_ target: PaneTarget) {
        let trimmed = renameTabText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let socket = ConnectionHolder.shared.windowSocket else { return }
        Task {
            try? await Client.PaneActionsKt.renameTab(
                socket: socket, tabId: target.id, title: trimmed
            )
        }
    }

    /// Close the whole tab (and end all its windows' sessions).
    private func closeTab(_ target: PaneTarget) {
        guard let socket = ConnectionHolder.shared.windowSocket else { return }
        Task {
            try? await Client.PaneActionsKt.closeTab(socket: socket, tabId: target.id)
        }
    }
}


// MARK: - Switcher card row

/// The app-switcher card row: one rounded card per tab, flung with momentum and
/// a soft centre snap (see `SwitcherMotion`), pinchable between the three
/// `SwitcherZoom` levels.
///
/// **A level is a real layout; only the pinch itself is a transform.** At rest
/// the cards are laid out at the level's size, so thumbnails draw at that size
/// and the dive's zoom grows out of the card's true frame. While a pinch is in
/// flight the row previews the new size with a scale, and lands the layout on it
/// when the fingers lift.
///
/// Only the cards near the centre exist, so a world of tabs does not open a
/// socket per tab; the window moves once per card crossed, while the per-frame
/// motion is a single offset in ``TrackOffset``, which reads the position without
/// re-evaluating any card.
///
/// What a tap does depends on how much of a card is on screen: the centred card's
/// panes take their own taps and menus; any other card is covered by a gate that
/// opens it when you can actually read it (every visible neighbour, zoomed out)
/// and only centres a sliver peeking in at the edge.
private struct SwitcherCardRow<Card: View>: View {
    let tabs: [Client.OverviewBackingViewModel.OverviewTab]
    let motion: SwitcherMotion
    /// The level the row is laid out at; a pinch writes it.
    @Binding var zoom: SwitcherZoom
    /// Centre the card at the given index.
    let onCenter: (Int) -> Void
    /// Open a tab's own target pane (its focused, else topmost).
    let onDiveTab: (Client.OverviewBackingViewModel.OverviewTab) -> Void
    /// A card's content for a tab (its exposé canvas).
    @ViewBuilder let card: (Client.OverviewBackingViewModel.OverviewTab) -> Card

    /// The in-pinch preview of the next level, as a multiple of the current one;
    /// exactly 1 whenever no pinch is in flight.
    @State private var preview: CGFloat = 1
    /// Whether the titles above the cards show. Set the moment a pinch is
    /// released rather than when the layout lands, so a title fades over the
    /// settle instead of after it; there is no room above a card at
    /// ``SwitcherZoom/in``, and only one card to be looking at.
    @State private var titlesShown: Bool?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let cardWidth = size.width * zoom.cardFraction
            // Both dimensions, always: see SwitcherZoom for what happens to a
            // thumbnail in a card narrowed at full height.
            let cardHeight = size.height * zoom.cardScale
            let stride = cardWidth + switcherCardGap
            let centered = motion.centeredIndex
            let range = visibleRange(width: size.width, cardWidth: cardWidth, stride: stride, centered: centered)
            let showTitles = titlesShown ?? (zoom != .in)

            ZStack {
                ForEach(range, id: \.self) { index in
                    let tab = tabs[index]
                    SwitcherCard(
                        title: tab.title,
                        showTitle: showTitles,
                        gated: index != centered,
                        onGateTap: {
                            let fraction = visibleFraction(
                                index: index, width: size.width, cardWidth: cardWidth, stride: stride
                            )
                            if fraction >= cardTapDiveFraction { onDiveTab(tab) } else { onCenter(index) }
                        },
                        onGateLongPress: { onCenter(index) }
                    ) {
                        card(tab)
                    }
                    .frame(width: cardWidth, height: cardHeight)
                    .offset(x: CGFloat(index) * stride)
                    .id(tab.id)
                }
            }
            .modifier(TrackOffset(motion: motion, stride: stride))
            .frame(width: size.width, height: size.height)
            .scaleEffect(preview)
            .contentShape(Rectangle())
            .gesture(dragGesture(stride: stride))
            .simultaneousGesture(touchGesture)
            .simultaneousGesture(pinchGesture)
        }
    }

    /// The cards worth building: everything that can be on screen from the
    /// centred card's half-card of slack either way, at the previewed size.
    private func visibleRange(width: CGFloat, cardWidth: CGFloat, stride: CGFloat, centered: Int) -> [Int] {
        guard !tabs.isEmpty, stride > 0 else { return [] }
        let previewScale = max(preview, 0.01)
        let reach = (width / previewScale + cardWidth) / (2 * stride) + 0.5
        let radius = Int(reach.rounded(.up))
        let lo = max(0, centered - radius)
        let hi = min(tabs.count - 1, centered + radius)
        return lo <= hi ? Array(lo...hi) : []
    }

    /// How much of the card at `index` is on screen right now, 0…1. Measured at
    /// tap time rather than tracked, because it only matters then.
    private func visibleFraction(index: Int, width: CGFloat, cardWidth: CGFloat, stride: CGFloat) -> CGFloat {
        guard cardWidth > 0 else { return 0 }
        let centre = (CGFloat(index) - motion.position) * stride
        let start = max(centre - cardWidth / 2, -width / 2)
        let end = min(centre + cardWidth / 2, width / 2)
        return min(max((end - start) / cardWidth, 0), 1)
    }

    /// The row's own drag. Attached to the row's fixed frame, not to the moving
    /// track, so the translation is the finger's and not the finger's minus the
    /// track sliding under it.
    private func dragGesture(stride: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                motion.dragChanged(translation: value.translation.width, stride: stride)
            }
            .onEnded { value in
                motion.dragEnded(velocity: value.velocity.width, stride: stride)
            }
    }

    /// Every touch, for the press-stops-the-settle rule. Simultaneous, so the
    /// panes' own taps and menus still see the same touch.
    private var touchGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in motion.touchDown() }
            .onEnded { _ in motion.touchUp() }
    }

    /// The pinch between zoom levels. Clamped to the outermost and innermost
    /// levels, so a pinch pushed past one stops dead rather than banking travel
    /// it would have to give back before responding.
    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                motion.pinching = true
                preview = min(
                    max(value.magnification, SwitcherZoom.out.cardFraction / zoom.cardFraction),
                    SwitcherZoom.in.cardFraction / zoom.cardFraction
                )
            }
            .onEnded { _ in
                let target = SwitcherZoom.nearest(zoom.cardFraction * preview)
                let changed = target != zoom
                withAnimation(.easeOut(duration: 0.2)) { titlesShown = target != .in }
                // The layout lands on the new level as the preview returns to 1,
                // in one animation, so the transform is gone by the time anything
                // can be tapped. The position is a card index, so the centred
                // card stays centred across the change of stride.
                withAnimation(.spring(response: 0.3, dampingFraction: 1)) {
                    zoom = target
                    preview = 1
                }
                motion.pinching = false
                motion.touchUp()
                if changed { SwitcherZoom.persist(target) }
            }
    }
}

/// Shifts the card track by the row's position. The only view that reads the
/// position on every frame of a fling: `content` is opaque here, so the cards
/// inside are moved, never re-evaluated.
private struct TrackOffset: ViewModifier {
    let motion: SwitcherMotion
    let stride: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: -motion.position * stride)
    }
}

/// One switcher card: the tab's canvas on a rounded, hairline-bordered surface,
/// with its title in the slack above it.
///
/// No accent ring: the panes inside draw their own outline (accented when
/// focused), so an accent around the card read as a double border. Which tab is
/// server-active is said by its dock chip. The title is placed outside the card's
/// frame rather than laid out above it, so the card's box stays exactly the card.
private struct SwitcherCard<Content: View>: View {
    let title: String
    let showTitle: Bool
    /// Whether a gate covers the card (it is not the centred one).
    let gated: Bool
    let onGateTap: () -> Void
    let onGateLongPress: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: switcherCardCorner)
        content()
            .background(Palette.surface.opacity(0.35))
            .clipShape(shape)
            .overlay(shape.stroke(Palette.textSecondary.opacity(0.22), lineWidth: 1))
            .overlay {
                if gated {
                    // A card that is not the centred one still gets a gate, so a
                    // pane's own taps and menu cannot fire on a card the row is not on.
                    Color.clear
                        .contentShape(shape)
                        .onTapGesture(perform: onGateTap)
                        .onLongPressGesture(perform: onGateLongPress)
                }
            }
            .overlay(alignment: .top) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .frame(height: 18)
                    .padding(.horizontal, switcherCardCorner)
                    .offset(y: -(7 + 18))
                    .opacity(showTitle ? 1 : 0)
                    .allowsHitTesting(false)
            }
    }
}

// MARK: - Edit banner

/// The edit-layout banner shown above the canvas while a tab is being arranged.
/// Mirrors the Android `EditBanner`.
private struct EditBanner: View {
    let onDone: () -> Void

    var body: some View {
        HStack {
            Text("Drag to move \u{00B7} drag a corner to resize")
                .font(.caption)
                .foregroundStyle(Palette.headerAccent)
            Spacer()
            Button(action: onDone) {
                HStack(spacing: 2) {
                    Image(systemName: "checkmark")
                    Text("Done")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.headerAccent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Palette.headerAccent.opacity(0.14))
    }
}

// MARK: - Exposé canvas

/// Lays out a tab's on-canvas panes by their fractional geometry mapped onto the
/// available content area, hosts each pane's interaction (tap / context menu, or
/// the edit-mode move/resize gestures), and shows the dock strip beneath when
/// the tab has minimized panes. Mirrors the Android `ExposeCanvas`.
private struct ExposeCanvas: View {
    let tab: Client.OverviewBackingViewModel.OverviewTab
    let editing: Bool
    /// The live drag iff it targets a pane in this tab, else `nil`.
    let drag: Client.OverviewBackingViewModel.Drag?
    let registry: MiniTerminalRegistry?
    let viewModel: OverviewViewModel
    let onOpen: (Client.OverviewBackingViewModel.OverviewPane) -> Void
    let onRename: (Client.LeafNode) -> Void
    let onClose: (Client.LeafNode) -> Void

    var body: some View {
        VStack(spacing: 0) {
            canvas
            if !tab.dock.isEmpty {
                DockStrip(
                    dock: tab.dock,
                    onRestore: { docked in viewModel.restore(tabId: tab.id, paneId: docked.leaf.id) },
                    onRename: onRename,
                    onClose: onClose
                )
            }
        }
    }

    @ViewBuilder
    private var canvas: some View {
        if tab.panes.isEmpty && tab.dock.isEmpty {
            Text("No windows in this tab")
                .font(.system(size: 13))
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tab.panes.isEmpty {
            // Everything is docked — keep the dock visible with a hint above it.
            Text("All windows minimized")
                .font(.system(size: 13))
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let margin: CGFloat = 8
            GeometryReader { geo in
                let canvasW = geo.size.width - margin * 2
                let canvasH = geo.size.height - margin * 2
                ZStack(alignment: .topLeading) {
                    ForEach(tab.panes, id: \.leaf.id) { pane in
                        let dragging = drag?.paneId == pane.leaf.id
                        let box = boxFor(pane, dragging: dragging)
                        PaneCell(
                            pane: pane,
                            tabId: tab.id,
                            editing: editing,
                            dragging: dragging,
                            canvasW: canvasW,
                            canvasH: canvasH,
                            registry: registry,
                            viewModel: viewModel,
                            onOpen: { onOpen(pane) },
                            onRename: { onRename(pane.leaf) },
                            onClose: { onClose(pane.leaf) }
                        )
                        .frame(width: canvasW * box.w, height: canvasH * box.h)
                        .offset(x: margin + canvasW * box.x, y: margin + canvasH * box.y)
                        .zIndex(dragging ? 1 : 0)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                // Measure edit-mode drags against this stable space, NOT each
                // pane's own (moving) frame. The dragged pane slides under the
                // finger via `.offset`, so a `.local` translation collapses back
                // toward zero as the view chases the touch — the two fight and
                // the pane jumps back and forth. A fixed canvas space reports the
                // true finger movement regardless of the pane's offset.
                .coordinateSpace(.named(overviewCanvasSpace))
            }
        }
    }

    /// The rectangle a pane occupies: the live drag box while dragging, full
    /// bleed while maximized, otherwise its stored geometry.
    private func boxFor(_ pane: Client.OverviewBackingViewModel.OverviewPane, dragging: Bool) -> Box {
        if dragging, let d = drag {
            return Box(x: d.box.x, y: d.box.y, w: d.box.width, h: d.box.height)
        }
        if pane.maximized { return Box(x: 0, y: 0, w: 1, h: 1) }
        return Box(x: pane.x, y: pane.y, w: pane.width, h: pane.height)
    }

    /// A lightweight geometry box in tab fractions.
    private struct Box { let x, y, w, h: Double }
}

// MARK: - Pane cell (visual + interaction)

/// One pane in the canvas: the visual `MiniPane` card plus its interaction
/// layer. In the idle state a tap focuses + drills in and a long-press opens the
/// native context menu; in edit mode the card is draggable (move) with a
/// bottom-right resize handle. Mirrors the Android `ExposeCanvas` per-pane Box.
private struct PaneCell: View {
    let pane: Client.OverviewBackingViewModel.OverviewPane
    let tabId: String
    let editing: Bool
    let dragging: Bool
    let canvasW: CGFloat
    let canvasH: CGFloat
    let registry: MiniTerminalRegistry?
    let viewModel: OverviewViewModel
    let onOpen: () -> Void
    let onRename: () -> Void
    let onClose: () -> Void

    /// Cumulative translation of the in-flight gesture, so each `onChanged`
    /// forwards an *incremental* delta to the backing VM (which adds it to the
    /// live box). Reset on gesture end. Only the touched pane runs its gesture,
    /// so per-cell state is sufficient.
    @State private var lastMove: CGSize = .zero
    @State private var lastResize: CGSize = .zero

    var body: some View {
        MiniPane(pane: pane, registry: registry, raised: dragging)
            .padding(3)
            .contentShape(Rectangle())
            .modifier(PaneInteraction(
                editing: editing,
                idle: { AnyView(idleLayer) },
                edit: { AnyView(editLayer) }
            ))
    }

    /// Idle: whole-card tap (focus + open) and a long-press context menu.
    private var idleLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }
            .contextMenu { contextMenuItems }
    }

    /// Edit: a move drag over the whole card plus a corner resize handle.
    private var editLayer: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(moveGesture)
            ResizeHandle(onChanged: applyResize, onEnded: endDrag)
                .padding(5)
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button { onOpen() } label: { Label("Open", systemImage: "arrow.up.forward.app") }
        if pane.maximized {
            Button { viewModel.toggleMaximize(tabId: tabId, paneId: pane.leaf.id) } label: {
                Label("Restore", systemImage: "arrow.down.right.and.arrow.up.left")
            }
        } else {
            Button { viewModel.toggleMaximize(tabId: tabId, paneId: pane.leaf.id) } label: {
                Label("Maximize", systemImage: "arrow.up.left.and.arrow.down.right")
            }
        }
        Button { viewModel.minimize(tabId: tabId, paneId: pane.leaf.id) } label: {
            Label("Minimize", systemImage: "minus")
        }
        Button { viewModel.enterEdit(tabId: tabId) } label: {
            Label("Move or resize", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
        }
        Divider()
        Button { onRename() } label: { Label("Rename\u{2026}", systemImage: "pencil") }
        Button(role: .destructive) { onClose() } label: { Label("Close", systemImage: "xmark") }
    }

    // MARK: Gestures

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(overviewCanvasSpace))
            .onChanged { value in
                if lastMove == .zero { viewModel.beginDrag(tabId: tabId, paneId: pane.leaf.id) }
                let d = CGSize(
                    width: value.translation.width - lastMove.width,
                    height: value.translation.height - lastMove.height
                )
                lastMove = value.translation
                viewModel.dragMoveBy(
                    dxFrac: Double(d.width / canvasW),
                    dyFrac: Double(d.height / canvasH)
                )
            }
            .onEnded { _ in endDrag() }
    }

    /// Forward an incremental resize delta from the corner handle's gesture.
    private func applyResize(_ translation: CGSize) {
        if lastResize == .zero { viewModel.beginDrag(tabId: tabId, paneId: pane.leaf.id) }
        let d = CGSize(
            width: translation.width - lastResize.width,
            height: translation.height - lastResize.height
        )
        lastResize = translation
        viewModel.dragResizeBy(
            dwFrac: Double(d.width / canvasW),
            dhFrac: Double(d.height / canvasH)
        )
    }

    private func endDrag() {
        lastMove = .zero
        lastResize = .zero
        viewModel.endDrag()
    }
}

/// Applies either the idle or the edit interaction overlay to a pane card,
/// rebuilt when the mode flips. Kept as a tiny modifier so `PaneCell.body`
/// stays trivial for the type checker.
private struct PaneInteraction: ViewModifier {
    let editing: Bool
    let idle: () -> AnyView
    let edit: () -> AnyView

    func body(content: Content) -> some View {
        content.overlay { editing ? edit() : idle() }
    }
}

/// The bottom-right resize handle shown on every pane in edit mode: an accent
/// square with a diagonal grip, sized generously for touch. Mirrors the Android
/// `ResizeHandle`. Reports cumulative gesture translation; `PaneCell` diffs it
/// into incremental deltas.
private struct ResizeHandle: View {
    let onChanged: (CGSize) -> Void
    let onEnded: () -> Void
    @Environment(\.horizontalSizeClass) private var hSize

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(Palette.headerAccent)
            Image(systemName: "arrow.down.right")
                .font(.system(size: hSize.scaled(9), weight: .bold))
                .foregroundStyle(Palette.background)
        }
        .frame(width: hSize.scaled(26), height: hSize.scaled(26))
        .contentShape(Rectangle())
        .gesture(
            // Same stable canvas space as the move gesture: the handle rides on
            // the pane's bottom-right corner, which moves as the pane resizes,
            // so a `.local` translation would feed back and jitter.
            DragGesture(minimumDistance: 1, coordinateSpace: .named(overviewCanvasSpace))
                .onChanged { onChanged($0.translation) }
                .onEnded { _ in onEnded() }
        )
    }
}

// MARK: - Dock strip

/// The dock strip: a horizontally-scrollable row of chips for the tab's
/// minimized panes. Tapping a chip restores it; long-pressing opens a context
/// menu (so a parked pane can be renamed/closed without restoring). Mirrors the
/// Android `DockStrip`.
private struct DockStrip: View {
    let dock: [Client.OverviewBackingViewModel.DockedPane]
    let onRestore: (Client.OverviewBackingViewModel.DockedPane) -> Void
    let onRename: (Client.LeafNode) -> Void
    let onClose: (Client.LeafNode) -> Void
    @Environment(\.horizontalSizeClass) private var hSize

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(dock, id: \.leaf.id) { docked in
                    chip(docked)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .background(Palette.background)
    }

    private func chip(_ docked: Client.OverviewBackingViewModel.DockedPane) -> some View {
        HStack(spacing: hSize.scaled(4)) {
            StatusDot(state: docked.sessionState, box: hSize.scaled(12))
            PaneIcon(kind: leafKind(docked.leaf), floating: false, size: hSize.scaled(12))
            Text(docked.leaf.title)
                .font(.system(size: hSize.scaled(11)))
                .lineLimit(1)
                .foregroundStyle(Palette.textSecondary)
        }
        .padding(.horizontal, hSize.scaled(8))
        .padding(.vertical, hSize.scaled(4))
        .background(
            RoundedRectangle(cornerRadius: 6).fill(Palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Palette.textSecondary.opacity(0.3), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { onRestore(docked) }
        .contextMenu {
            Button { onRestore(docked) } label: { Label("Restore", systemImage: "arrow.up.left.and.arrow.down.right") }
            Divider()
            Button { onRename(docked.leaf) } label: { Label("Rename\u{2026}", systemImage: "pencil") }
            Button(role: .destructive) { onClose(docked.leaf) } label: { Label("Close", systemImage: "xmark") }
        }
    }
}

// MARK: - Mini pane (visual)

/// A single miniature pane: a themed, rounded card with a tiny title bar and the
/// type-specific live miniature. Purely visual — tap / context menu / drag are
/// layered on by `PaneCell`. The focused (or dragged) pane gets the accent
/// outline, matching the web's focused-pane treatment. Mirrors the Android
/// `MiniPane`.
private struct MiniPane: View {
    let pane: Client.OverviewBackingViewModel.OverviewPane
    let registry: MiniTerminalRegistry?
    /// Whether to lift the card (used for the pane being dragged in edit mode).
    var raised: Bool = false
    @Environment(\.horizontalSizeClass) private var hSize
    /// The dive transition's namespace (see `DiveTransition`).
    @Environment(\.diveNamespace) private var diveNamespace

    var body: some View {
        let highlighted = pane.isFocused || raised
        VStack(spacing: 0) {
            titleBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.surface)
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6).stroke(
                highlighted ? Palette.headerAccent : Palette.textSecondary.opacity(0.35),
                lineWidth: highlighted ? 2 : 1
            )
        )
        .shadow(color: raised ? Color.black.opacity(0.35) : .clear, radius: raised ? 8 : 0, y: raised ? 3 : 0)
    }

    /// The compact title bar: status dot (when active), pane-type icon, title.
    ///
    /// The title colour is the brightest theme token regardless of focus —
    /// matching the web/Mac pane headers, which never dim inactive panes (only
    /// the card's accent outline marks focus). The strip carries an elevated
    /// `surfaceAlt` background and a hairline `border` divider so it reads as a
    /// distinct title bar above the pane content, and the title sits a little
    /// larger (web parity, 11 pt).
    private var titleBar: some View {
        HStack(spacing: hSize.scaled(4)) {
            if pane.sessionState != nil {
                StatusDot(state: pane.sessionState, box: hSize.scaled(12))
            }
            PaneIcon(kind: leafKind(pane.leaf), floating: false, size: hSize.scaled(13))
            Text(pane.leaf.title)
                .font(.system(size: hSize.scaled(11), weight: .medium))
                .lineLimit(1)
                .foregroundStyle(Palette.textBright)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, hSize.scaled(6))
        .padding(.vertical, hSize.scaled(3))
        .background(Palette.surfaceAlt)
        .overlay(alignment: .bottom) { Palette.border.frame(height: 1) }
    }

    /// The type-specific live miniature.
    @ViewBuilder
    private var content: some View {
        switch leafKind(pane.leaf) {
        case .fileBrowser:
            MiniFileBrowserPane(paneId: pane.leaf.id)
        case .git:
            MiniGitPane(paneId: pane.leaf.id)
        case .terminal, .empty:
            // The dive grows out of this box — the content, not the whole card,
            // because the other end is the terminal's content.
            MiniTerminalPane(registry: registry, sessionId: pane.leaf.sessionId)
                .diveSource(id: pane.leaf.id, in: diveNamespace)
        }
    }
}

/// The pane's content type, dispatched on the leaf's content (terminal is the
/// default for `TerminalContent` and legacy null-content leaves). Shared by the
/// canvas panes, the dock chips, and the mini-pane title bar.
///
/// Agent consoles (`Client.AgentContent`) deliberately map to `.terminal`:
/// their byte stream is served over the same `/pty/{sessionId}` socket a
/// shell pane uses, so SwiftTerm renders both agent modes — the transcript
/// mirror (read + cooked typed input) and the painted screen grid.
private func leafKind(_ leaf: Client.LeafNode) -> LeafKind {
    if leaf.content is Client.GitContent { return .git }
    if leaf.content is Client.FileBrowserContent { return .fileBrowser }
    if leaf.content is Client.AgentContent { return .terminal }
    return .terminal
}

// MARK: - Terminal miniature

/// Read-only terminal miniature: the session's real screen — colours, columns,
/// cursor — drawn by `TerminalThumbnail`, filling the pane's height and cropping
/// the columns that overflow, the same fit the full-screen mirror uses. A thin
/// renderer: all socket/emulator lifecycle lives in the overview-scoped
/// `MiniTerminalRegistry`. Mirrors the Android `MiniTerminalPane`.
///
/// It tells the registry while it is on screen, so off-screen sessions keep
/// their socket but stop paying for snapshots.
private struct MiniTerminalPane: View {
    let registry: MiniTerminalRegistry?
    let sessionId: String

    var body: some View {
        let theme = Palette.settings
        let bg = theme.map { Color(argb: $0.bg) } ?? Palette.background
        // Seeded from the last-frame cache, so a card coming back paints its
        // last-known screen while its socket reattaches.
        let frame = registry?.box(for: sessionId).frame ?? MiniTerminalRegistry.lastFrame(for: sessionId)

        TerminalThumbnail(frame: frame, fallbackBackground: bg)
            // Attach for exactly as long as this view is on screen *and* the
            // registry exists: the registry is created in the overview's
            // onAppear, after this view's first appearance.
            .task(id: registry.map { ObjectIdentifier($0) }) {
                guard let registry else { return }
                registry.attach(sessionId)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 3_600_000_000_000)
                }
                registry.detach(sessionId)
            }
    }
}

// MARK: - File-browser miniature

/// Read-only file-browser miniature: a compact replica of the file browser's
/// first screen (the root directory listing). Mirrors the Android
/// `MiniFileBrowserPane`.
private struct MiniFileBrowserPane: View {
    let paneId: String
    @State private var model = MiniFileBrowserModel()
    @Environment(\.horizontalSizeClass) private var hSize

    /// Max rows the miniature lists before it clips to the pane bounds.
    private let maxRows = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.entries.isEmpty {
                Text("\u{2026}")
                    .font(.system(size: hSize.scaled(10)))
                    .foregroundStyle(Palette.textSecondary)
            } else {
                ForEach(Array(model.entries.prefix(maxRows)), id: \.relPath) { entry in
                    HStack(spacing: hSize.scaled(5)) {
                        Image(systemName: entry.isDir ? "folder.fill" : "doc.text")
                            .font(.system(size: hSize.scaled(9)))
                            .foregroundStyle(entry.isDir ? Palette.headerAccent : Palette.textSecondary)
                            .frame(width: hSize.scaled(12))
                        Text(entry.name)
                            .font(.system(size: hSize.scaled(10)))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, hSize.scaled(6))
        .padding(.vertical, hSize.scaled(5))
        .background(Palette.background)
        .onAppear { model.start(paneId: paneId) }
        .onDisappear { model.stop() }
    }
}

// MARK: - Git miniature

/// Read-only git miniature: a compact replica of the git pane's first screen
/// (the changed-files list). Mirrors the Android `MiniGitPane`.
private struct MiniGitPane: View {
    let paneId: String
    @State private var model = MiniGitModel()
    @Environment(\.horizontalSizeClass) private var hSize

    /// Max rows (headers + files) before the miniature clips to the pane bounds.
    private let maxRows = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.entries.isEmpty {
                Text(model.isLoading ? "\u{2026}" : "No changes")
                    .font(.system(size: hSize.scaled(10)))
                    .foregroundStyle(Palette.textSecondary)
            } else {
                ForEach(miniGitRows(model.entries, budget: maxRows)) { row in
                    switch row {
                    case .header(let directory):
                        Text(directory.isEmpty ? "ROOT" : directory.uppercased())
                            .font(.system(size: hSize.scaled(8), weight: .semibold))
                            .tracking(0.5)
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 3)
                            .padding(.bottom, 1)
                    case .file(let entry):
                        HStack(spacing: hSize.scaled(5)) {
                            GitStatusBadge(status: entry.status, size: hSize.scaled(12))
                            Text(basename(entry.filePath))
                                .font(.system(size: hSize.scaled(10)))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, hSize.scaled(6))
        .padding(.vertical, hSize.scaled(5))
        .background(Palette.background)
        .onAppear { model.start(paneId: paneId) }
        .onDisappear { model.stop() }
    }

    private func basename(_ path: String) -> String {
        path.components(separatedBy: "/").last ?? path
    }
}

/// One row in the git miniature — a directory header or a changed file.
private enum MiniGitRow: Identifiable {
    case header(String)
    case file(Client.GitFileEntry)

    var id: String {
        switch self {
        case .header(let directory): return "h:\(directory)"
        case .file(let entry): return "f:\(entry.filePath)"
        }
    }
}

/// Flatten changed `entries` into directory-grouped rows (preserving the
/// server's order), capped at `budget` rows total. Mirrors the Android
/// `MiniGitPane`'s row-budget loop.
private func miniGitRows(_ entries: [Client.GitFileEntry], budget: Int) -> [MiniGitRow] {
    var order: [String] = []
    var grouped: [String: [Client.GitFileEntry]] = [:]
    for entry in entries {
        let dir = entry.directory
        if grouped[dir] == nil { order.append(dir) }
        grouped[dir, default: []].append(entry)
    }

    var rows: [MiniGitRow] = []
    var remaining = budget
    for dir in order {
        if remaining <= 0 { break }
        rows.append(.header(dir))
        remaining -= 1
        for entry in grouped[dir] ?? [] {
            if remaining <= 0 { break }
            rows.append(.file(entry))
            remaining -= 1
        }
    }
    return rows
}
