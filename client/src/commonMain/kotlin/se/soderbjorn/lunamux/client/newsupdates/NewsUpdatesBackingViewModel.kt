/**
 * Shared backing view-model for the cross-platform "News & Updates" feature.
 *
 * One [NewsUpdatesBackingViewModel] is constructed by each platform's app
 * bootstrap (Android's `NewsUpdatesController`, iOS's `NewsUpdatesViewModel`
 * Swift wrapper, and the macOS Electron renderer's JS bootstrap). Following the
 * project's `*BackingViewModel` convention it owns *all* of the logic so the
 * platforms never drift: periodic scheduling, fetching both the `versions.json`
 * update manifest and the `news.json` manifest from the main website, comparing the
 * running build against the published one, filtering news to the active and
 * not-yet-dismissed items, and exposing the merged result as a single immutable
 * [State] over a [StateFlow]. Platform UIs only render that state, with the words
 * from [State.name], [State.under], [checkedText] and [dateText]. They call
 * [dismissNews] when the user dismisses a news item, [dismissUpdate] for the line
 * at the top of the Mac app, [markSeen] when the screen is closed, and
 * [restoreAll] when they tap "Restore dismissed".
 *
 * The screen is the one from Omnivern: the app's own version, and beside or
 * under it the news. On the Mac it also installs the version: see [MacUpdate].
 *
 * Persistence is via the shared [LocalRepository] (the single `local_state.json`
 * blob), holding what was dismissed and seen, the last-check timestamp and the two
 * files as they were last read, among the app's other local state. [State] is
 * always derived from it, so an update still shows after a restart that needs no
 * new check, and [restoreAll] needs no network. A failed check changes nothing,
 * and is told only to somebody who asked for it.
 *
 * Debug logging follows the project `println("Tag: …")` convention so the check
 * cadence and outcome are visible in Logcat (Android), Xcode/Console (iOS), and
 * DevTools (Electron).
 *
 * @see LocalRepository
 * @see VersionManifest
 * @see NewsManifest
 */
package se.soderbjorn.lunamux.client.newsupdates

import io.ktor.client.HttpClient
import io.ktor.client.request.get
import io.ktor.client.statement.bodyAsText
import io.ktor.http.isSuccess
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.datetime.Clock
import kotlinx.datetime.Instant
import kotlinx.datetime.LocalDate
import kotlinx.datetime.TimeZone
import kotlinx.datetime.toLocalDateTime
import kotlinx.serialization.encodeToString
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.json.Json
import se.soderbjorn.lunamux.client.CHECK_ON_EVERY_STARTUP
import se.soderbjorn.lunamux.client.SAMPLE_NEWS_MANIFEST
import se.soderbjorn.lunamux.client.SAMPLE_VERSION_MANIFEST
import se.soderbjorn.lunamux.client.USE_SAMPLE_DATA
import se.soderbjorn.lunamux.client.news.NewsItem
import se.soderbjorn.lunamux.client.news.NewsManifest
import se.soderbjorn.lunamux.client.storage.LocalRepository
import se.soderbjorn.lunamux.client.storage.LocalState
import se.soderbjorn.lunamux.client.update.PlatformVersionInfo
import se.soderbjorn.lunamux.client.update.VersionManifest
import se.soderbjorn.lunamux.client.update.createPlainHttpClient

/** The URL of the published version manifest, hosted on the main website. */
const val DEFAULT_MANIFEST_URL: String =
    "https://lunamux.dev/versions.json"

/** The URL of the published news manifest, hosted on the main website. */
const val DEFAULT_NEWS_URL: String =
    "https://lunamux.dev/news.json"

/**
 * How often to re-check for news/updates after the on-startup check. Daily —
 * the checker also checks once on startup (gated by the persisted last-check
 * time; see [NewsUpdatesBackingViewModel.start]), so this governs the cadence
 * of subsequent checks while the app stays running.
 */
const val CHECK_INTERVAL_MILLIS: Long = 24L * 60L * 60L * 1000L

/** How often the running app looks at the clock to see whether a check is due. */
private const val DUE_POLL_MILLIS: Long = 60L * 60L * 1000L

/**
 * Construct a [NewsUpdatesBackingViewModel] with the production defaults for its
 * scope, manifest URLs, HTTP client, and interval.
 *
 * Kotlin default-argument constructors do not bridge to Swift/ObjC (every
 * parameter becomes required), so the iOS app calls this factory — reachable as
 * `NewsUpdatesBackingViewModelKt.createNewsUpdatesBackingViewModel(...)` — to
 * build the view-model with only the values it must supply. Android and the JS
 * renderer call the constructor directly with Kotlin defaults.
 *
 * @param repository the shared [LocalRepository] owning persistence of the
 *   dismissed-id set and the last-check timestamp (in `local_state.json`).
 * @param platformId the [se.soderbjorn.lunamux.client.update.UpdatePlatform]
 *   identifier (`"android"`, `"ios"`, or `"mac"`); selects the manifest entry.
 * @param currentVersionCode the running build's monotonic version code.
 * @param currentVersionName the running build's human-readable version.
 * @return a not-yet-started [NewsUpdatesBackingViewModel]; the caller must call
 *   [NewsUpdatesBackingViewModel.start].
 */
fun createNewsUpdatesBackingViewModel(
    repository: LocalRepository,
    platformId: String,
    currentVersionCode: Long,
    currentVersionName: String,
): NewsUpdatesBackingViewModel = NewsUpdatesBackingViewModel(
    repository = repository,
    platformId = platformId,
    currentVersionCode = currentVersionCode,
    currentVersionName = currentVersionName,
)

/**
 * Owns the periodic news/update check and exposes its merged result as a
 * [StateFlow].
 *
 * @param repository the shared [LocalRepository] backing persistence of the
 *   dismissed-id set and last-check timestamp in `local_state.json`.
 * @param platformId the platform identifier selecting which `versions.json`
 *   entry is consulted.
 * @param currentVersionCode the running build's monotonic version code, the
 *   comparison baseline against the manifest's `latestVersionCode`.
 * @param currentVersionName the running build's human-readable version, shown
 *   when there is nothing newer (not used in the comparison).
 * @param scope coroutine scope the check loop runs in; defaults to a background
 *   [SupervisorJob] scope so a failed check never tears down siblings.
 * @param manifestUrl the version manifest URL; overridable for testing.
 * @param newsUrl the news manifest URL; overridable for testing.
 * @param httpClient the (un-pinned) client used to fetch the manifests; defaults
 *   to a fresh [createPlainHttpClient].
 * @param checkIntervalMillis the re-check interval; defaults to
 *   [CHECK_INTERVAL_MILLIS] and is overridable for testing.
 * @param siteFile reads `versions.json` or `news.json` some other way than with
 *   [httpClient], returning `null` when it could not be had. The Mac app's
 *   window passes one that has the Electron main process fetch it.
 * @param now the clock, in epoch milliseconds; overridable for testing.
 * @param timeZone the person's time zone; overridable for testing.
 */
class NewsUpdatesBackingViewModel(
    private val repository: LocalRepository,
    private val platformId: String,
    private val currentVersionCode: Long,
    private val currentVersionName: String,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default),
    private val manifestUrl: String = DEFAULT_MANIFEST_URL,
    private val newsUrl: String = DEFAULT_NEWS_URL,
    private val httpClient: HttpClient = createPlainHttpClient(),
    private val checkIntervalMillis: Long = CHECK_INTERVAL_MILLIS,
    private val siteFile: (suspend (String) -> String?)? = null,
    private val now: () -> Long = { Clock.System.now().toEpochMilliseconds() },
    private val timeZone: () -> TimeZone = { TimeZone.currentSystemDefault() },
) {
    private val _stateFlow = MutableStateFlow(State(runningVersionName = currentVersionName))

    /** The current news/update state, observed by every platform UI. */
    val stateFlow: StateFlow<State> = _stateFlow.asStateFlow()

    // allowComments / allowTrailingComma let the published versions.json and
    // news.json carry `//` and `/* */` comments (e.g. to temporarily "comment
    // out" an item) and tolerate a trailing comma without failing the whole
    // parse. ignoreUnknownKeys keeps forward-compatibility with future fields.
    @OptIn(ExperimentalSerializationApi::class)
    private val json = Json {
        ignoreUnknownKeys = true
        allowComments = true
        allowTrailingComma = true
    }

    private var started = false

    /** At most one check at a time: a tap may meet the daily one. */
    private val oneCheck = Mutex()

    /**
     * Immutable snapshot of the merged news/update feature, rendered by each
     * platform.
     *
     * @property updateAvailable true when the manifest reports a newer build for
     *   this platform than the one running; contributes to [hasContent].
     * @property latestVersionName the newer version's display name; `null` when
     *   no update is available.
     * @property infoUrl the download URL opened from the "New update" section;
     *   `null` when no update is available.
     * @property newsItems the active, not-yet-dismissed news items in manifest
     *   order, listed in the "News" section.
     * @property lastCheckEpochMillis epoch-millis time of the last completed
     *   check, or `null` if none ever has.
     * @property checkInProgress true while a check is running (see [checkNow]);
     *   drives the "Check now" button's disabled / "Checking…" state on every
     *   platform. Reactive, so all three UIs reflect it identically.
     * @property available the newer build, also when the user has dismissed it:
     *   the screen goes on offering it, and only the bell and the Mac's line at
     *   the top are quiet about it.
     * @property runningVersionName the version of this app.
     * @property restorable whether something was dismissed that is still published.
     * @property seen what was there when the screen was closed last: see [markSeen].
     * @property failed whether the last check the user asked for got no answer.
     * @property known whether the website has ever said which build is the newest.
     */
    data class State(
        val updateAvailable: Boolean = false,
        val latestVersionName: String? = null,
        val infoUrl: String? = null,
        val newsItems: List<NewsItem> = emptyList(),
        val lastCheckEpochMillis: Long? = null,
        val checkInProgress: Boolean = false,
        val available: PlatformVersionInfo? = null,
        val runningVersionName: String = "",
        val restorable: Boolean = false,
        val seen: Set<String> = emptySet(),
        val failed: Boolean = false,
        val known: Boolean = false,
    ) {
        /**
         * Whether the bell is lit: there is an update that was not dismissed, or
         * news that nobody has looked at.
         */
        val hasContent: Boolean get() = updateAvailable || newsItems.any { isNew(it) }

        /**
         * Whether the bell pulses: something of that is new since the screen was
         * closed last. The Mac's bell pulses for as long as it is lit.
         */
        val hasNews: Boolean
            get() = newsItems.any { isNew(it) } || updateAvailable && available?.let { updateKey(it.latestVersionCode) } !in seen

        /** The headline: the newest version there is, or this one. */
        val name: String get() = "Lunamux ${available?.latestVersionName ?: runningVersionName}"

        /** The line under [name]. While the Mac downloads: [MacUpdate.under]. */
        val under: String
            get() = when {
                available != null -> "New version"
                failed || !known -> "This is the version you have"
                else -> "You have the newest version"
            }

        /**
         * @param item one of [newsItems]
         * @return whether it carries the "New" mark: it was not there when the
         *   screen was closed last
         */
        fun isNew(item: NewsItem): Boolean = item.id !in seen

        /**
         * Whether the "News & Updates" screen should render the "Check now"
         * button. This is the single place the [CHECK_NOW_BUTTON_ENABLED] feature
         * flag is consulted: every platform binds to this, so the gating decision
         * is made once here rather than duplicated in each UI.
         */
        val checkNowAvailable: Boolean get() = CHECK_NOW_BUTTON_ENABLED
    }

    /**
     * Show what was read last, and check at most once per [checkIntervalMillis]
     * (daily), across launches, for as long as the app runs. Idempotent: repeated
     * calls after the first are ignored, so platforms can safely call it on every
     * screen appearance.
     *
     * It goes by the clock and not by one long wait, which stands still while a
     * computer or a phone sleeps.
     *
     * Called once by each platform's app bootstrap.
     */
    fun start() {
        if (started) return
        started = true
        scope.launch {
            if (CHECK_ON_EVERY_STARTUP) checkNow()
            while (true) {
                checkIfDue()
                delay(DUE_POLL_MILLIS)
            }
        }
    }

    /**
     * Show what was read last, and check when that was an interval ago or more.
     * Called hourly by [start]; exposed so that a test can await it.
     */
    @Throws(CancellationException::class, Exception::class)
    suspend fun checkIfDue() {
        val kept = repository.ensureLoaded()
        show(kept)
        val last = kept.lastCheckEpochMillis
        // A clock that was put back would otherwise stop it for good. A version from
        // before the files were kept has a time but nothing to show.
        val due = last == null || kept.versionsJson == null || now() - last !in 0 until checkIntervalMillis
        if (due) checkNow()
    }

    /**
     * Read both files once and show what they say. Never throws. When neither
     * could be read, nothing changes and the next hourly look tries again.
     *
     * [State.checkInProgress] is `true` meanwhile. A check requested while one is
     * already in flight is ignored.
     *
     * Platform UIs should call [requestCheckNow] instead.
     *
     * @param asked whether the user asked for it, and so is told when it failed.
     */
    @Throws(CancellationException::class, Exception::class)
    suspend fun checkNow(asked: Boolean = false) {
        if (!oneCheck.tryLock()) return
        try {
            _stateFlow.update { it.copy(checkInProgress = true, failed = false) }
            val versions = readFile(VERSIONS_FILE, manifestUrl)?.takeIf { parseVersions(it) != null }
            val news = readFile(NEWS_FILE, newsUrl)?.takeIf { parseNews(it) != null }
            val got = versions != null || news != null
            println("NewsUpdates: checked for platform=$platformId; versions=${versions != null} news=${news != null}")
            if (got) {
                change {
                    it.copy(
                        lastCheckEpochMillis = now(),
                        versionsJson = versions ?: it.versionsJson,
                        newsJson = news ?: it.newsJson,
                    )
                }
            }
            _stateFlow.update { it.copy(failed = asked && !got) }
        } finally {
            _stateFlow.update { it.copy(checkInProgress = false) }
            oneCheck.unlock()
        }
    }

    /**
     * Check now, as a fire-and-forget action on the view-model's own [scope].
     * Somebody who asks is told, also of a version they had dismissed.
     *
     * Called by each platform's "News & Updates" screen when the user presses
     * "Check now", and by the Mac's "Check for Updates…" menu item.
     */
    fun requestCheckNow() {
        scope.launch {
            change { it.copy(dismissedUpdateVersionCode = null) }
            checkNow(asked = true)
        }
    }

    /**
     * Dismiss a news item for good, on this device.
     *
     * Called by each platform's "News & Updates" screen.
     *
     * @param id the [NewsItem.id] to dismiss.
     */
    fun dismissNews(id: String) {
        scope.launch { change { it.copy(dismissedNewsIds = it.dismissedNewsIds + id) } }
    }

    /**
     * Stop calling attention to the update there is. The screen goes on offering
     * it; a still newer version calls again.
     *
     * Called by the cross on the line at the top of the Mac app.
     */
    fun dismissUpdate() {
        val code = _stateFlow.value.available?.latestVersionCode ?: return
        scope.launch { change { it.copy(dismissedUpdateVersionCode = code) } }
    }

    /**
     * Remember that all there is now has been looked at. What is gone from the
     * website is forgotten.
     *
     * Called by each platform's "News & Updates" screen as it closes.
     */
    fun markSeen() {
        scope.launch {
            change { kept ->
                val news = kept.newsJson?.let(::parseNews)?.items.orEmpty().filter { it.active }.map { it.id }
                val update = kept.versionsJson?.let(::newerBuild)?.let { updateKey(it.latestVersionCode) }
                kept.copy(seenNews = (news + listOfNotNull(update)).toSet())
            }
        }
    }

    /**
     * Show again everything the user has dismissed: news items, and an update.
     *
     * Called by each platform's "News & Updates" screen, from "Restore dismissed".
     */
    fun restoreAll() {
        scope.launch { change { it.copy(dismissedNewsIds = emptySet(), dismissedUpdateVersionCode = null) } }
    }

    // ── Words ────────────────────────────────────────────────────────

    /**
     * When it was checked last, by the person's own clock: "Checked at 21:34",
     * or "Checked 22 December" on another day.
     *
     * @param state the state being drawn.
     * @return the line at the bottom of the screen.
     */
    fun checkedText(state: State): String {
        if (state.checkInProgress) return "Checking…"
        if (state.failed) return "Could not check"
        val at = Instant.fromEpochMilliseconds(state.lastCheckEpochMillis ?: return "Not checked yet").toLocalDateTime(timeZone())
        if (at.date != today()) return "Checked ${inWords(at.date)}"
        return "Checked at ${at.hour.toString().padStart(2, '0')}:${at.minute.toString().padStart(2, '0')}"
    }

    /**
     * The date of [item] as a person says it: "22 December", or "Today".
     *
     * @param item the news item being drawn.
     * @return the words, the date as published when it is no ISO date, or `null`
     *   when it has none.
     */
    fun dateText(item: NewsItem): String? {
        val said = item.date ?: return null
        val date = runCatching { LocalDate.parse(said) }.getOrNull() ?: return said
        return if (date == today()) "Today" else inWords(date)
    }

    /** "22 December", with the year when it is another one. */
    private fun inWords(date: LocalDate): String =
        "${date.dayOfMonth} ${MONTHS[date.monthNumber - 1]}" + if (date.year == today().year) "" else " ${date.year}"

    private fun today(): LocalDate = Instant.fromEpochMilliseconds(now()).toLocalDateTime(timeZone()).date

    // ── What is kept, and what is shown ──────────────────────────────

    /** Persist [transform] and show the result. */
    private suspend fun change(transform: (LocalState) -> LocalState) = show(repository.updateNewsState(transform))

    /** Derive [State] from what is kept. */
    private fun show(kept: LocalState) {
        val newer = kept.versionsJson?.let(::newerBuild)
        val offered = newer?.takeIf { it.latestVersionCode != kept.dismissedUpdateVersionCode }
        val news = kept.newsJson?.let(::parseNews)?.items.orEmpty().filter { it.active }
        _stateFlow.update {
            it.copy(
                updateAvailable = offered != null,
                latestVersionName = offered?.latestVersionName,
                infoUrl = offered?.url,
                newsItems = news.filter { item -> item.id !in kept.dismissedNewsIds },
                lastCheckEpochMillis = kept.lastCheckEpochMillis,
                available = newer,
                restorable = newer != null && offered == null || news.any { item -> item.id in kept.dismissedNewsIds },
                seen = kept.seenNews,
                known = kept.versionsJson != null,
            )
        }
    }

    /** This platform's build in [text], when it is newer than the running one. */
    private fun newerBuild(text: String): PlatformVersionInfo? =
        parseVersions(text)?.platforms?.get(platformId)?.takeIf { it.latestVersionCode > currentVersionCode }

    /** `null` when [text] is no such file, or one of a later format than this build knows. */
    private fun parseVersions(text: String): VersionManifest? =
        runCatching { json.decodeFromString<VersionManifest>(text) }.getOrNull()
            ?.takeIf { it.schemaVersion <= VersionManifest.SUPPORTED_SCHEMA_VERSION }

    /** `null` when [text] is no such file, or one of a later format than this build knows. */
    private fun parseNews(text: String): NewsManifest? =
        runCatching { json.decodeFromString<NewsManifest>(text) }.getOrNull()
            ?.takeIf { it.schemaVersion <= NewsManifest.SUPPORTED_SCHEMA_VERSION }

    /** The text of one of the website's two files, or `null` when it could not be had. */
    private suspend fun readFile(name: String, url: String): String? {
        if (USE_SAMPLE_DATA) {
            return if (name == VERSIONS_FILE) json.encodeToString(SAMPLE_VERSION_MANIFEST) else json.encodeToString(SAMPLE_NEWS_MANIFEST)
        }
        return try {
            siteFile?.let { return it(name) }
            val response = httpClient.get(url)
            if (response.status.isSuccess()) response.bodyAsText() else null
        } catch (stopped: CancellationException) {
            throw stopped
        } catch (t: Throwable) {
            println("NewsUpdates: $name could not be read: ${t.message ?: t::class.simpleName}")
            null
        }
    }

    private companion object {
        const val VERSIONS_FILE = "versions.json"
        const val NEWS_FILE = "news.json"

        val MONTHS = listOf(
            "January", "February", "March", "April", "May", "June",
            "July", "August", "September", "October", "November", "December",
        )

        /** A new version among [LocalState.seenNews]. No news item is called this. */
        fun updateKey(code: Long): String = "update:$code"
    }
}
