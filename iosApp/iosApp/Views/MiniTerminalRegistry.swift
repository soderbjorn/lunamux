/// Overview-scoped registry of live, read-only terminal miniatures — the iOS
/// counterpart of Android's `MiniTerminalRegistry.kt` — plus the process-wide
/// cache of each session's last screen that the dive transition reads.
///
/// The overview shows a terminal thumbnail per visible pane. Opening (and
/// closing) a PTY socket from each thumbnail's own view lifecycle made rendering
/// churn: switching tabs tore down every socket and rebuilt them on return, and
/// the rapid close→reopen to the same session raced the server's attach/detach
/// handling, so thumbnails came up blank.
///
/// This registry decouples the PTY socket + headless emulator lifecycle from the
/// pane views. It opens at most one socket per session id, keeps it alive for as
/// long as the overview is on screen, and publishes each session's screen as a
/// ``TerminalFrame`` — the resolved coloured grid at the server's own cols×rows —
/// through a ``MiniTerminalFrameBox``, at most every 100 ms. Panes that share a
/// session (linked views) share a single socket.
///
/// Publishing is gated twice, so the registry only ever does work that shows up
/// on screen: nothing is published before the attach redraw lands (a snapshot of
/// the fresh 80×24 emulator is a blank frame that would replace the seeded
/// last-known screen), and nothing is published while no thumbnail is showing
/// the session (an off-screen switcher card keeps its socket, not its snapshot
/// cost) — a deferred snapshot is taken the moment a viewer returns. SwiftUI
/// cannot report how many views observe an `@Observable`, so viewers announce
/// themselves through ``attach(_:)`` / ``detach(_:)``.
///
/// Read-only invariant: entries never call `PtySocket.resize`/`send`, so a
/// thumbnail can never shrink the real PTY for other clients. The headless
/// `SwiftTerm.Terminal` is fed bytes and resized to the server-pushed size only;
/// its `send` delegate callback is a no-op.
///
/// - SeeAlso: `TerminalFrame`
/// - SeeAlso: `TerminalThumbnail`
/// - SeeAlso: `OverviewView`
import Foundation
import QuartzCore
import SwiftTerm
import Client

/// Minimum interval between published frames per session (~10 fps). Bursty
/// output coalesces; the first event after an idle stretch publishes at once.
private let thumbFrameMinInterval: CFTimeInterval = 0.1

/// How many sessions may hold a live socket + emulator at once. Comfortably above
/// the handful of cards the switcher shows, so the cap only ever retires sessions
/// the row has been flung past.
private let maxLiveEntries = 8

/// Observable holder for one session's latest frame. A thumbnail reads `frame`
/// in its body, so a publish re-renders just that thumbnail.
@Observable
final class MiniTerminalFrameBox {
    /// The session's latest snapshot, or `nil` before the first one.
    var frame: TerminalFrame?

    /// - Parameter frame: the seed, normally the session's cached last frame.
    init(frame: TerminalFrame?) {
        self.frame = frame
    }
}

/// Holds one live emulator + PTY socket per session id for the lifetime of the
/// overview. Main-thread only: `FlowObserver` delivers there, and every
/// emulator read and write happens there, so nothing needs a lock.
final class MiniTerminalRegistry {
    /// One live miniature and its publishing state.
    private final class Entry {
        let sessionId: String
        let socket: Client.PtySocket
        let terminal: SwiftTerm.Terminal
        let delegate: HeadlessTerminalDelegate
        let observer: Client.FlowObserver
        let box: MiniTerminalFrameBox
        /// Whether the attach redraw has landed; nothing is published before.
        var hasContent = false
        /// Thumbnails currently showing this session (see ``attach(_:)``).
        var viewers = 0
        /// A change went unpublished because nobody was looking.
        var deferred = false
        /// A publish is already queued.
        var publishScheduled = false
        /// When the last frame went out, for the throttle.
        var lastPublish: CFTimeInterval = 0
        /// Stamp for the next frame.
        var revision: Int
        /// Set once the entry is retired, so a queued publish becomes a no-op.
        var shutDown = false
        /// Recency stamp for the cap (higher is more recent).
        var lastUse = 0

        init(
            sessionId: String,
            socket: Client.PtySocket,
            terminal: SwiftTerm.Terminal,
            delegate: HeadlessTerminalDelegate,
            observer: Client.FlowObserver,
            box: MiniTerminalFrameBox
        ) {
            self.sessionId = sessionId
            self.socket = socket
            self.terminal = terminal
            self.delegate = delegate
            self.observer = observer
            self.box = box
            self.revision = box.frame?.revision ?? 0
        }

        /// Stop for good: cancel the collector and detach the socket (so the
        /// close reaches the server even as the overview unwinds).
        func shutdown() {
            shutDown = true
            observer.clear()
            socket.closeDetached()
        }
    }

    private let client: Client.LunamuxClient
    private var entries: [String: Entry] = [:]
    private var closed = false
    private var useClock = 0

    /// - Parameter client: the connected client used to open PTY sockets.
    init(client: Client.LunamuxClient) {
        self.client = client
    }

    /// Return the frame box for `sessionId`, creating and starting the
    /// underlying socket + emulator on first request. Subsequent calls (and
    /// other panes sharing the session) get the same box.
    ///
    /// Called from a SwiftUI view body, so it mutates only the registry's own
    /// dictionary (never SwiftUI-observed state); the box is seeded from the
    /// last-frame cache, so a returning card paints its last-known screen at once.
    ///
    /// - Parameter sessionId: the PTY session to mirror.
    /// - Returns: the session's live frame box.
    func box(for sessionId: String) -> MiniTerminalFrameBox {
        if closed { return MiniTerminalFrameBox(frame: Self.lastFrame(for: sessionId)) }
        if let existing = entries[sessionId] { return existing.box }
        let entry = makeEntry(sessionId: sessionId)
        entries[sessionId] = entry
        return entry.box
    }

    /// A thumbnail of `sessionId` came on screen. Publishes a deferred change at
    /// once, so a card scrolled back into view shows the session as it is now,
    /// and retires stale entries beyond the cap.
    ///
    /// Called from the thumbnail's `onAppear`.
    ///
    /// - Parameter sessionId: the session the thumbnail shows.
    func attach(_ sessionId: String) {
        guard let entry = entries[sessionId] else { return }
        entry.viewers += 1
        useClock += 1
        entry.lastUse = useClock
        if entry.deferred { markDirty(entry) }
        trimToCap()
    }

    /// A thumbnail of `sessionId` left the screen. Called from `onDisappear`.
    ///
    /// - Parameter sessionId: the session the thumbnail showed.
    func detach(_ sessionId: String) {
        guard let entry = entries[sessionId] else { return }
        entry.viewers = max(0, entry.viewers - 1)
    }

    /// The theme changed: republish every session so on-screen thumbnails
    /// repaint (off-screen ones catch up when they return). Called by
    /// `OverviewView` on a theme or appearance change.
    func paletteChanged() {
        for entry in entries.values { markDirty(entry) }
    }

    /// Retire entries beyond ``maxLiveEntries``, least recently shown first,
    /// skipping any a thumbnail is still showing.
    ///
    /// Entries used to live until the overview closed. That was tolerable when a
    /// swipe reached one tab; the switcher's row is flung across many, and each
    /// entry is a socket and an emulator holding a screen.
    private func trimToCap() {
        guard entries.count > maxLiveEntries else { return }
        let stale = entries
            .filter { $0.value.viewers == 0 }
            .sorted { $0.value.lastUse < $1.value.lastUse }
            .prefix(entries.count - maxLiveEntries)
        for (id, entry) in stale {
            entries.removeValue(forKey: id)
            entry.shutdown()
        }
    }

    /// Build and start a live entry: open the socket, wire a headless emulator,
    /// and collect server-pushed size + output into it.
    private func makeEntry(sessionId: String) -> Entry {
        // `initialGrid: nil` — a thumbnail has no grid of its own to declare, so
        // the server synthesizes its attach redraw at the PTY's current dims.
        // Passed explicitly because Kotlin default arguments are not exported to
        // Swift: the parameter is optional in Kotlin and mandatory here.
        let socket = client.openPtySocket(sessionId: sessionId, initialGrid: nil)
        let delegate = HeadlessTerminalDelegate()
        let terminal = SwiftTerm.Terminal(delegate: delegate)
        let entry = Entry(
            sessionId: sessionId,
            socket: socket,
            terminal: terminal,
            delegate: delegate,
            observer: Client.FlowObserver(),
            box: MiniTerminalFrameBox(frame: Self.lastFrame(for: sessionId))
        )

        // One ordered event stream: size, output and reconnect resets applied
        // to the headless emulator in the order the server produced them (so a
        // resize can't race the bytes it wraps and mangle the thumbnail).
        entry.observer.observe(flow: socket.events) { [weak self, weak entry] value in
            guard let self, let entry, !entry.shutDown else { return }
            if let bytesEv = value as? Client.PtyEventBytes {
                let bytes = bytesEv.data.toMiniBytes()
                // RIS shows the cursor again without telling the delegate, so
                // the tracked flag is reset ahead of the feed; a `?25l` later in
                // the same chunk then hides it as usual.
                if containsTerminalReset(bytes) { entry.delegate.cursorVisible = true }
                entry.terminal.feed(byteArray: bytes)
                entry.hasContent = true
            } else if let sizeEv = value as? Client.PtyEventSize {
                let cols = Int(sizeEv.cols)
                let rows = Int(sizeEv.rows)
                guard cols > 0, rows > 0 else { return }
                entry.terminal.resize(cols: cols, rows: rows)
            } else if value is Client.PtyEventReset {
                entry.delegate.cursorVisible = true
                entry.terminal.feed(byteArray: [0x1b, UInt8(ascii: "c")])
            } else {
                // Governance: a thumbnail renders at whatever width the server
                // sends and never votes, so it has nothing to change.
                return
            }
            self.markDirty(entry)
        }
        return entry
    }

    /// Something changed in `entry`'s screen: publish it, throttled, if anyone is
    /// looking — otherwise remember to when someone does.
    private func markDirty(_ entry: Entry) {
        guard entry.hasContent, !entry.shutDown else { return }
        guard entry.viewers > 0 else {
            entry.deferred = true
            return
        }
        guard !entry.publishScheduled else { return }
        entry.publishScheduled = true
        let wait = max(0, thumbFrameMinInterval - (CACurrentMediaTime() - entry.lastPublish))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.publish(entry)
        }
    }

    /// Take and publish one snapshot of `entry`.
    private func publish(_ entry: Entry) {
        entry.publishScheduled = false
        guard !entry.shutDown else { return }
        guard entry.viewers > 0 else {
            entry.deferred = true
            return
        }
        entry.deferred = false
        entry.revision += 1
        let frame = snapshotFrame(
            entry.terminal,
            palette: ThumbPalette.current(),
            cursorVisible: entry.delegate.cursorVisible,
            revision: entry.revision
        )
        entry.box.frame = frame
        entry.lastPublish = CACurrentMediaTime()
        Self.putFrame(frame, for: entry.sessionId)
    }

    /// Tear down every live entry: cancel its collectors and close its socket.
    /// Idempotent. Called by `OverviewView` on disappear.
    func close() {
        guard !closed else { return }
        closed = true
        for entry in entries.values { entry.shutdown() }
        entries.removeAll()
    }

    // MARK: - Last-frame cache

    /// Process-wide cache of each session's most recent frame, surviving registry
    /// teardown (the overview closes every socket whenever it leaves the screen).
    /// Seeds fresh entries, so returning to the overview paints the last-known
    /// screen immediately, and seeds the terminal screen's dive placeholder.
    /// Sixteen entries comfortably covers a world's visible panes. Main-thread only.
    private static var lastFrames: [String: TerminalFrame] = [:]
    /// Insertion order of ``lastFrames``, oldest first, for eviction.
    private static var lastFrameOrder: [String] = []
    private static let lastFrameCapacity = 16

    /// The last frame published for `sessionId` by any registry, or by the
    /// terminal screen on the way out.
    ///
    /// Read by `TerminalScreen`, which paints it over its still-empty terminal
    /// until the session's own output lands.
    ///
    /// - Parameter sessionId: the session whose frame to look up.
    /// - Returns: the cached frame, or `nil` if none was ever published.
    static func lastFrame(for sessionId: String) -> TerminalFrame? {
        if let live = liveSources[sessionId]?() { return live }
        return lastFrames[sessionId]
    }

    /// Snapshotters for sessions a full-screen terminal currently has open,
    /// registered by `TerminalCoordinator` for its lifetime.
    ///
    /// They are what makes the dive's reverse zoom land on the screen the user
    /// was just looking at: the overview reappears — and builds its cards — at
    /// the *start* of the pop, while the terminal screen is still alive and is
    /// the only thing that knows the session's current screen. Main-thread only.
    private static var liveSources: [String: () -> TerminalFrame?] = [:]

    /// Register (or, with `nil`, remove) the live snapshotter for `sessionId`.
    ///
    /// - Parameters:
    ///   - source: produces the session's current screen, or `nil` to unregister.
    ///   - sessionId: the session the full-screen terminal shows.
    static func setLiveSource(_ source: (() -> TerminalFrame?)?, for sessionId: String) {
        liveSources[sessionId] = source
    }

    /// Cache a frame. Called by every publish and by `TerminalCoordinator` as the
    /// user leaves a terminal — the full-screen view owns the only live emulator
    /// while the overview's registry is torn down, so without this the card the
    /// user returns to would show the session as it was before they opened it.
    ///
    /// - Parameters:
    ///   - frame: the snapshot to cache.
    ///   - sessionId: the session it belongs to.
    static func putFrame(_ frame: TerminalFrame, for sessionId: String) {
        if lastFrames.updateValue(frame, forKey: sessionId) != nil {
            lastFrameOrder.removeAll { $0 == sessionId }
        }
        lastFrameOrder.append(sessionId)
        while lastFrameOrder.count > lastFrameCapacity {
            lastFrames.removeValue(forKey: lastFrameOrder.removeFirst())
        }
    }

    /// Drop every cached frame. Called by `ConnectionHolder.disconnect`: the cache
    /// is keyed by bare session id, so without this it would keep a left host's
    /// screens in memory and — if two hosts ever mint the same id — seed the next
    /// host's overview with the previous host's screen.
    static func clearFrameCache() {
        lastFrames.removeAll()
        lastFrameOrder.removeAll()
    }
}

/// `TerminalDelegate` for a headless miniature emulator.
///
/// `send` is a no-op: the miniature is read-only and must never write back to the
/// PTY (that would let a thumbnail steer the real session). It also tracks cursor
/// visibility, which SwiftTerm keeps private but reports through these callbacks.
final class HeadlessTerminalDelegate: TerminalDelegate {
    /// Whether the program has the cursor shown (DECTCEM).
    var cursorVisible = true

    func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
        // Read-only miniature: swallow any reply the emulator would send.
    }

    func showCursor(source: SwiftTerm.Terminal) {
        cursorVisible = true
    }

    func hideCursor(source: SwiftTerm.Terminal) {
        cursorVisible = false
    }
}

/// Whether `bytes` contains a full terminal reset (RIS, `ESC c`).
///
/// - Parameter bytes: a chunk of PTY output.
/// - Returns: true when an `ESC c` pair occurs anywhere in it.
private func containsTerminalReset(_ bytes: [UInt8]) -> Bool {
    guard bytes.count >= 2 else { return false }
    for i in 0..<(bytes.count - 1) where bytes[i] == 0x1b && bytes[i + 1] == 0x63 {
        return true
    }
    return false
}

// MARK: - Kotlin/Swift byte bridge

private extension KotlinByteArray {
    /// Copy this Kotlin `ByteArray` into a Swift `[UInt8]` for `Terminal.feed`.
    func toMiniBytes() -> [UInt8] {
        var result = [UInt8](repeating: 0, count: Int(size))
        for i in 0..<Int(size) {
            result[i] = UInt8(bitPattern: get(index: Int32(i)))
        }
        return result
    }
}
