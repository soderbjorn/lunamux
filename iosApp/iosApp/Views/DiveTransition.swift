/// The "dive" between an overview pane and its full-screen terminal — the iOS
/// counterpart of Android's `DiveTransition.kt`.
///
/// Tapping a terminal pane in the switcher should feel like diving into it: the
/// pane grows into the terminal screen, and the reverse plays on the way back.
/// Android builds that from a Compose shared-bounds flight. iOS has the platform's
/// own version of exactly that idiom — the iOS 18 zoom navigation transition,
/// which grows the pushed screen out of a source view and shrinks it back into
/// it on pop, interactive back-swipe included — so the dive uses it rather than a
/// hand-built flight. On iOS 17 both modifiers are no-ops and the terminal pushes
/// with the standard slide.
///
/// Two things from the Android work carry over because the zoom needs them just
/// as much: the terminal paints the session's last known screen until its own
/// output lands (otherwise the zoom grows an empty box), and leaving a terminal
/// snapshots its screen into that cache, so the pane it shrinks back into shows
/// what the user was just looking at. Both live in `TerminalScreen` and
/// `MiniTerminalRegistry`.
///
/// Each source is keyed by its *pane* (leaf) id, not its session id: linked
/// panes share a session, and two sources with one id would be ambiguous.
///
/// - SeeAlso: `OverviewView`
/// - SeeAlso: `TerminalScreen`
import SwiftUI

/// The namespace the dive's source panes and destination share, provided by
/// `RootNavigationView` around its `NavigationStack`; `nil` outside it, where the
/// modifiers below do nothing.
private struct DiveNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    /// The dive transition's namespace, or `nil` when none is provided.
    var diveNamespace: Namespace.ID? {
        get { self[DiveNamespaceKey.self] }
        set { self[DiveNamespaceKey.self] = newValue }
    }
}

extension View {
    /// Mark this view as the place a terminal dive grows out of (and shrinks back
    /// into). Attached by the overview to each terminal pane's content box — the
    /// box, not the whole mini card, because the other end is the terminal's
    /// content and a rect that also holds a title bar lands visibly off.
    ///
    /// - Parameters:
    ///   - id: the pane's leaf id, matching ``diveDestination(id:in:)``.
    ///   - namespace: the shared namespace, or `nil` to do nothing.
    /// - Returns: this view, registered as a source on iOS 18 and later.
    @ViewBuilder
    func diveSource(id: String, in namespace: Namespace.ID?) -> some View {
        if #available(iOS 18.0, *), let namespace {
            matchedTransitionSource(id: id, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: 6))
            }
        } else {
            self
        }
    }

    /// Push this destination with a zoom out of the source registered under
    /// `id`, or with the standard slide when there is no source (a terminal
    /// opened from the list, or iOS 17).
    ///
    /// - Parameters:
    ///   - id: the pane's leaf id the dive started from, or `nil`.
    ///   - namespace: the shared namespace, or `nil` to do nothing.
    /// - Returns: this view, with the zoom transition on iOS 18 and later.
    @ViewBuilder
    func diveDestination(id: String?, in namespace: Namespace.ID?) -> some View {
        if #available(iOS 18.0, *), let namespace, let id {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }
}
