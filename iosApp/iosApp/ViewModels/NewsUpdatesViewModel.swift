import Foundation
import Observation
import UIKit
import Client

/// A single news item, flattened from the KMP `NewsItem` into a SwiftUI-friendly
/// `Identifiable` value (so `ForEach` / `.swipeActions` work directly).
struct NewsItemLocal: Identifiable {
    let id: String
    let date: String?
    let title: String
    let body: String
    let url: URL?
    /// Whether it carries the "New" mark: it was not there when the screen was left last.
    let isNew: Bool

    /// - Parameters:
    ///   - item: the published item.
    ///   - date: its date in words, from the shared view-model.
    ///   - isNew: see the property.
    init(from item: Client.NewsItem, date: String?, isNew: Bool) {
        id = item.id
        self.date = date
        self.isNew = isNew
        title = item.title
        body = item.body
        url = item.url.flatMap { URL(string: $0) }
    }
}

/// SwiftUI-facing wrapper around the shared KMP `NewsUpdatesBackingViewModel`.
///
/// All of the logic — periodic scheduling, fetching `versions.json` + `news.json`,
/// comparing the running build, filtering dismissed news, and JSON-file
/// persistence — lives in the shared `client` module so iOS and Android never
/// drift. This wrapper owns the single app-wide instance (`shared`), bridges the
/// KMP `stateFlow` into `@Observable` properties the toolbar bell and the
/// "News & Updates" screen bind to, dismisses and restores news items, and marks
/// what has been seen. All words come from the shared view-model.
///
/// Mirrors the Android `NewsUpdatesController`, which holds the same shared
/// view-model behind a process-wide singleton.
@Observable
final class NewsUpdatesViewModel {
    /// App-wide instance. One shared checker runs a single periodic loop; the
    /// bell icon on the hosts/sessions screens and the News & Updates screen
    /// observe this.
    @MainActor static let shared = NewsUpdatesViewModel()

    /// The headline: the newest version there is, or the one that is running.
    private(set) var name: String = ""

    /// The line under `name`.
    private(set) var under: String = ""

    /// Whether there is a newer version, which `updateURL` leads to.
    private(set) var hasNewVersion: Bool = false

    /// Where the newer version is: the App Store, or the website.
    private(set) var updateURL: URL?

    /// What the button to `updateURL` says, for example "Update in the App Store".
    private(set) var updateLabel: String = ""

    /// The page about what is new in the newer version.
    private(set) var notesURL: URL?

    /// When it was checked last, in words.
    private(set) var checkedText: String = ""

    /// Whether something was dismissed that "Restore dismissed" brings back.
    private(set) var restorable: Bool = false

    /// The active, not-yet-dismissed news items, newest first as published.
    private(set) var newsItems: [NewsItemLocal] = []

    /// Whether the "Check now" button should be shown — the shared view-model's
    /// decision (mirrors `State.checkNowAvailable`, the single place the feature
    /// flag is read), not this layer's.
    private(set) var checkNowAvailable: Bool = false

    /// Whether a check is currently running; drives the "Check now" button's
    /// "Checking…" label and disabled state. Mirrors `State.checkInProgress`.
    private(set) var checkInProgress: Bool = false

    /// Whether the toolbar bell should pulse: there is news or a version that was
    /// not there when the screen was left last.
    private(set) var hasNews: Bool = false

    private let kmp: Client.NewsUpdatesBackingViewModel
    private let flowObserver = Client.FlowObserver()

    private init() {
        let info = Bundle.main.infoDictionary
        let versionName = (info?["CFBundleShortVersionString"] as? String) ?? "0"
        // CFBundleVersion is the monotonic build number — the comparison baseline
        // against the manifest's `latestVersionCode`.
        let versionCode = Int64((info?["CFBundleVersion"] as? String) ?? "0") ?? 0

        // "ios" matches Client.UpdatePlatform.IOS — passed as a literal to avoid
        // relying on Kotlin `object` constant name-mangling across the bridge.
        kmp = Client.NewsUpdatesBackingViewModelKt.createNewsUpdatesBackingViewModel(
            repository: AppRepository.shared,
            platformId: "ios",
            currentVersionCode: versionCode,
            currentVersionName: versionName
        )

        flowObserver.observe(flow: kmp.stateFlow) { [weak self] value in
            guard let state = value as? Client.NewsUpdatesBackingViewModel.State else { return }
            guard let self else { return }
            let kmp = self.kmp
            let version = state.available
            let items = state.newsItems.map {
                NewsItemLocal(from: $0, date: kmp.dateText(item: $0), isNew: state.isNew(item: $0))
            }
            let checkedText = kmp.checkedText(state: state)
            DispatchQueue.main.async {
                self.name = state.name
                self.under = state.under
                self.hasNewVersion = version != nil
                self.updateURL = version.flatMap { URL(string: $0.url) }
                self.updateLabel = version?.updateLabel ?? ""
                self.notesURL = version?.notes.flatMap { URL(string: $0) }
                self.checkedText = checkedText
                self.restorable = state.restorable
                self.newsItems = items
                self.hasNews = state.hasNews
                self.checkNowAvailable = state.checkNowAvailable
                self.checkInProgress = state.checkInProgress
            }
        }
    }

    deinit {
        flowObserver.clear()
    }

    /// Start the periodic check loop. Idempotent on the shared KMP view-model,
    /// so it is safe to call on every screen appearance.
    func start() {
        kmp.start()
    }

    /// Dismiss a news item: removes it from `newsItems` (reactively, via the
    /// StateFlow) and persists the dismissal so it never reappears.
    ///
    /// - Parameter id: the `NewsItem.id` to dismiss.
    func dismissNews(id: String) {
        kmp.dismissNews(id: id)
    }

    /// Remember that all there is now has been looked at, so that the bell stops
    /// pulsing and the "New" marks go. Called as the screen is left.
    func markSeen() {
        kmp.markSeen()
    }

    /// Restore everything the user has dismissed — all news items and any
    /// dismissed update — so they reappear (reactively, via the StateFlow).
    func restoreAll() {
        kmp.restoreAll()
    }

    /// Trigger an out-of-band check: fetch the version + news manifests right now
    /// rather than waiting for the once-per-day periodic loop. Fire-and-forget —
    /// the shared view-model runs it on its own coroutine scope and drives
    /// `checkInProgress` / the refreshed content back through the StateFlow, so
    /// this layer needs no `async` handling of its own. Gated at the call site by
    /// `checkNowAvailable`.
    func requestCheckNow() {
        kmp.requestCheckNow()
    }
}
