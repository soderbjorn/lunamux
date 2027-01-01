/// The overview switcher's motion: where the card row is, how it moves under a
/// drag, a flick and a settle, and the three zoom postures a pinch moves it
/// between. The iOS counterpart of the `SwitcherCardRow` / `SwitcherZoom`
/// machinery in Android's `OverviewScreen.kt`.
///
/// Android gets momentum from a `LazyRow` and a snap fling behaviour. SwiftUI has
/// no equivalent with the two properties the switcher needs — a *continuous*
/// position that the dock can follow frame by frame, and a settle whose feel is
/// ours to tune — so the row's position is plain state here, driven by a display
/// link through a damped spring with the constants Android tuned on device.
/// Everything that reads the row reads ``SwitcherMotion/position``, so the cards
/// and the dock can never disagree about where it is.
///
/// - SeeAlso: `OverviewView`
/// - SeeAlso: `TabDock`
import SwiftUI
import QuartzCore
import Client

// MARK: - Zoom

/// Fraction of the row's width one card occupies at ``SwitcherZoom/in`` — the
/// widest a card is ever drawn, and the reference every other level is a
/// fraction of.
let switcherCardFractionIn: CGFloat = 0.89

/// The three postures the card row snaps between under a pinch, as the fraction
/// of the row's width one card takes up on screen.
///
/// Cards scale in BOTH dimensions, never width alone. A thumbnail fits its box by
/// filling the height and cropping the columns that overflow the width (see
/// `TerminalThumbnailView`), so a card squeezed horizontally at full height would
/// show *less of the terminal* the further you zoomed out — the opposite of what
/// zooming out is for. Scaling uniformly keeps the same window of text in view at
/// every level and only changes how large it is drawn.
///
/// The raw values are the names Android persists (`LocalState.switcherZoom` is
/// shared), so a posture chosen on one platform's build reads back on the other's.
enum SwitcherZoom: String, CaseIterable {
    /// Both neighbours mostly in view either side of the centred card, read as
    /// shapes and colours with their titles above them. Not smaller: cards keep
    /// their aspect, so below this the row becomes a band of postage stamps.
    case out = "Out"
    /// The OS switcher's own proportions: one card still large enough to read,
    /// both neighbours showing at the edges.
    case `default` = "Default"
    /// One card at nearly the full width — the reading posture.
    case `in` = "In"

    /// The on-screen card width as a fraction of the row's.
    var cardFraction: CGFloat {
        switch self {
        case .out: return 0.45
        case .default: return 0.62
        case .in: return switcherCardFractionIn
        }
    }

    /// How much of an ``in`` card this level's card measures, in both dimensions.
    var cardScale: CGFloat { cardFraction / switcherCardFractionIn }

    /// The level a persisted name names, or ``default`` for anything else —
    /// deliberately total, so a file written by a build with other levels lands
    /// on the default rather than failing.
    ///
    /// - Parameter name: a persisted level name, or `nil`/`""`.
    /// - Returns: the level to open at.
    static func of(name: String?) -> SwitcherZoom {
        allCases.first { $0.rawValue == name } ?? .default
    }

    /// The level whose ``cardFraction`` is nearest `fraction` — where a pinch
    /// lands when the fingers lift.
    ///
    /// - Parameter fraction: the card width the gesture ended on.
    /// - Returns: the level to settle to.
    static func nearest(_ fraction: CGFloat) -> SwitcherZoom {
        allCases.min { abs($0.cardFraction - fraction) < abs($1.cardFraction - fraction) } ?? .default
    }

    /// The posture saved in local state, read once when the switcher is built:
    /// from then on the switcher owns the level and a pinch is the only thing
    /// that changes it.
    static var persisted: SwitcherZoom {
        let state = AppRepository.shared.state.value as? Client.LocalState
        return of(name: state?.switcherZoom)
    }

    /// Persist `level` so it survives a restart. Called when a pinch settles on a
    /// level other than the one it started from.
    ///
    /// - Parameter level: the level to remember.
    static func persist(_ level: SwitcherZoom) {
        Task { try? await AppRepository.shared.setSwitcherZoom(level: level.rawValue) }
    }
}

// MARK: - Motion

/// Velocity, in points/s, above which a release is a *flick* rather than a
/// let-go. Deliberately tiny: the OS switcher moves on with the smallest
/// deliberate push, and a row that rubber-banded back read as refusing it.
private let switcherFlickIntent: CGFloat = 80

/// Stiffness of the settle (`ω²`, unit mass). Tuned on Android's device against
/// the OS switcher: very soft…
private let switcherSnapStiffness: Double = 50

/// …but overdamped, so it eases to a stop without ever looking pulled into place.
private let switcherSnapDamping: Double = 1.2

/// How far a drag past either end may stretch, as a fraction of the overshoot.
private let switcherRubberBand: CGFloat = 0.35

/// The time a flick's momentum is projected over to pick its landing card —
/// UIKit's normal deceleration rate (0.998/ms) integrated to rest.
private let switcherProjection: CGFloat = 0.998 / (1 - 0.998) / 1000

/// The card row's position and its physics. Main-thread only.
///
/// Owned by `OverviewViewModel` rather than the view, so the row stays on the
/// card the user was browsing across a dive into a terminal and back, and across
/// the overview being rebuilt for a theme change.
@Observable
final class SwitcherMotion {
    /// The row's position as a fractional card index — 1.4 means "40% of the way
    /// from card 1 to card 2". Read by the card track and the dock at every frame.
    private(set) var position: CGFloat = 0

    /// The card the row is on: ``position`` rounded. Written only when it
    /// changes, so views that depend on it (every card's tap gate, the dock's
    /// selected chip) re-render once per card crossed rather than every frame.
    private(set) var centeredIndex: Int = 0

    /// Whether a finger is dragging the row.
    @ObservationIgnored private var dragging = false
    /// Whether a pinch owns the gesture; drags are ignored meanwhile.
    @ObservationIgnored var pinching = false
    /// ``position`` when the current drag began.
    @ObservationIgnored private var dragStart: CGFloat = 0
    /// The finger's translation when the drag was recognised, so the slop the
    /// recogniser waited out does not land as a jump.
    @ObservationIgnored private var dragSlop: CGFloat = 0
    /// Whether a finger is down on the row at all.
    @ObservationIgnored private var touching = false
    /// Number of cards; positions are clamped to it.
    @ObservationIgnored private(set) var count = 0

    /// The settle in flight: its target and velocity (cards/s).
    @ObservationIgnored private var target: CGFloat?
    @ObservationIgnored private var velocity: Double = 0
    @ObservationIgnored private var link: CADisplayLink?

    /// Whether the row is moving on its own (a settle is in flight).
    var isSettling: Bool { target != nil }

    /// Whether the user is dragging or pinching the row — a remote active-tab
    /// change must not yank it then.
    var isInteracting: Bool { dragging || pinching }

    /// The index the row will rest on: the settle's target while one is in
    /// flight, otherwise the centred card.
    var restingIndex: Int { target.map { Int($0.rounded()) } ?? centeredIndex }

    /// Adopt a new card count (tabs added, closed or a world switch), keeping
    /// the position in range.
    ///
    /// - Parameter count: the number of cards in the row.
    func setCount(_ count: Int) {
        self.count = count
        let maxIndex = CGFloat(max(0, count - 1))
        if position > maxIndex {
            stop()
            setPosition(maxIndex)
        }
        if let t = target, t > maxIndex { target = maxIndex }
    }

    /// Jump to `index` without animation — opening the switcher, or a world
    /// switch, which shows a disjoint tab list.
    ///
    /// - Parameter index: the card to centre.
    func jump(to index: Int) {
        stop()
        setPosition(CGFloat(clampIndex(index)))
    }

    /// Settle onto `index` along the row's spring. Used by a tap on an edge card,
    /// a dock chip, and a server-side active-tab change.
    ///
    /// - Parameter index: the card to centre.
    func scroll(to index: Int) {
        start(target: CGFloat(clampIndex(index)), velocity: velocity)
    }

    // MARK: Gestures

    /// A finger went down anywhere on the row. A press during a settle stops it,
    /// as on the OS switcher, so the card under the finger holds still to be
    /// tapped.
    ///
    /// Reported on every touch move; acts only on the first of each touch.
    func touchDown() {
        guard !touching else { return }
        touching = true
        if isSettling { stop() }
    }

    /// Every finger is up. If the row was stopped mid-settle by a press that
    /// turned out not to be a drag, it would otherwise rest between two cards.
    func touchUp() {
        touching = false
        guard !dragging, !pinching, !isSettling else { return }
        if abs(position - position.rounded()) > 0.001 {
            scroll(to: Int(position.rounded()))
        }
    }

    /// The drag moved; its first report begins it.
    ///
    /// - Parameters:
    ///   - translation: the finger's horizontal travel since the touch began, in points.
    ///   - stride: the distance between two cards' starts, in points.
    func dragChanged(translation: CGFloat, stride: CGFloat) {
        guard !pinching, stride > 0 else { return }
        if !dragging {
            stop()
            dragging = true
            dragStart = position
            dragSlop = translation
        }
        let raw = dragStart - (translation - dragSlop) / stride
        let maxIndex = CGFloat(max(0, count - 1))
        if raw < 0 {
            setPosition(raw * switcherRubberBand)
        } else if raw > maxIndex {
            setPosition(maxIndex + (raw - maxIndex) * switcherRubberBand)
        } else {
            setPosition(raw)
        }
    }

    /// The drag ended: pick the landing card and settle onto it.
    ///
    /// How *far* a flick travels is its projected momentum; whether a release
    /// advances at all is a separate decision, and any deliberate flick advances
    /// at least one card (see ``switcherFlickIntent``). Only a release with
    /// essentially no velocity falls back to whichever card is nearest. The
    /// projection is clamped to the row, so a fling toward either end eases into
    /// the edge card instead of running into a wall.
    ///
    /// - Parameters:
    ///   - velocity: the finger's horizontal velocity at release, points/s.
    ///   - stride: the distance between two cards' starts, in points.
    func dragEnded(velocity: CGFloat, stride: CGFloat) {
        guard dragging else { return }
        dragging = false
        guard stride > 0 else { return }
        // Finger right is the row moving toward earlier cards.
        let cardsPerSecond = -velocity / stride
        var landing = (position + cardsPerSecond * switcherProjection).rounded()
        if velocity < -switcherFlickIntent {
            landing = max(landing, (position + 0.001).rounded(.down) + 1)
        } else if velocity > switcherFlickIntent {
            landing = min(landing, (position - 0.001).rounded(.up) - 1)
        }
        let index = clampIndex(Int(landing))
        start(target: CGFloat(index), velocity: Double(cardsPerSecond))
    }

    // MARK: Physics

    /// Begin (or redirect) a settle toward `target`, carrying `velocity`.
    private func start(target: CGFloat, velocity: Double) {
        self.target = target
        self.velocity = velocity
        guard link == nil else { return }
        let proxy = DisplayLinkProxy { [weak self] link in self?.step(link) }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Stop any settle where it is.
    func stop() {
        link?.invalidate()
        link = nil
        target = nil
        velocity = 0
    }

    /// One display-link step of the spring: semi-implicit Euler in sub-steps, so a
    /// dropped frame cannot destabilise it.
    private func step(_ link: CADisplayLink) {
        guard let target else {
            stop()
            return
        }
        let k = switcherSnapStiffness
        let c = 2 * switcherSnapDamping * k.squareRoot()
        var x = Double(position)
        var v = velocity
        let dt = min(link.targetTimestamp - link.timestamp, 1.0 / 30.0)
        let steps = 4
        let h = max(dt, 1.0 / 240.0) / Double(steps)
        for _ in 0..<steps {
            v += (-k * (x - Double(target)) - c * v) * h
            x += v * h
        }
        // Never past an end: the projection already aims inside the row, and an
        // overdamped spring crosses its target at most once.
        let maxIndex = Double(max(0, count - 1))
        if x < 0 || x > maxIndex {
            x = min(max(x, 0), maxIndex)
            v = 0
        }
        velocity = v
        if abs(x - Double(target)) < 0.0005, abs(v) < 0.01 {
            setPosition(target)
            stop()
        } else {
            setPosition(CGFloat(x))
        }
    }

    /// Write the position, and the centred index when it changes.
    private func setPosition(_ value: CGFloat) {
        position = value
        let rounded = clampIndex(Int(value.rounded()))
        if rounded != centeredIndex { centeredIndex = rounded }
    }

    private func clampIndex(_ index: Int) -> Int {
        min(max(index, 0), max(0, count - 1))
    }

    deinit {
        link?.invalidate()
    }
}

/// The display link's target. `CADisplayLink` retains its target, so pointing it
/// at ``SwitcherMotion`` directly would keep the model alive for as long as a
/// settle ran; this forwards through a weak reference instead.
private final class DisplayLinkProxy: NSObject {
    private let onTick: (CADisplayLink) -> Void

    /// - Parameter onTick: called once per frame with the link.
    init(_ onTick: @escaping (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}
