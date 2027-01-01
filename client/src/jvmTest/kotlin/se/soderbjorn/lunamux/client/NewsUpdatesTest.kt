/**
 * Tests of News & Updates: when it checks, what it shows and remembers, and its
 * words. The website is a map, the clock a variable, and `local_state.json` lives
 * in a temporary home folder.
 */
package se.soderbjorn.lunamux.client

import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.datetime.TimeZone
import se.soderbjorn.lunamux.client.news.NewsItem
import se.soderbjorn.lunamux.client.newsupdates.MacUpdate
import se.soderbjorn.lunamux.client.newsupdates.NewsUpdatesBackingViewModel
import se.soderbjorn.lunamux.client.storage.LocalRepository
import se.soderbjorn.lunamux.client.storage.LocalStore
import se.soderbjorn.lunamux.client.storage.SecureStore
import se.soderbjorn.lunamux.client.update.PlatformVersionInfo
import se.soderbjorn.lunamux.client.update.VersionDownload
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** @see NewsUpdatesBackingViewModel */
class NewsUpdatesTest {
    private val home = Files.createTempDirectory("lunamux-news").toFile()
    private val realHome = System.getProperty("user.home")
    private val site = mutableMapOf<String, String?>()
    private var asked = 0
    /** 22 December 2026, 20:34 in UTC. */
    private var clock = 1_797_971_640_000L

    @BeforeTest fun ownHome() { System.setProperty("user.home", home.path) }

    @AfterTest fun clean() { System.setProperty("user.home", realHome); home.deleteRecursively() }

    private fun app(code: Long = 15) = NewsUpdatesBackingViewModel(
        repository = LocalRepository(LocalStore(), SecureStore()),
        platformId = "mac",
        currentVersionCode = code,
        currentVersionName = "1.$code",
        // Unconfined and a store on disk: what a press starts is done when the test looks, after [settle].
        scope = CoroutineScope(Dispatchers.Unconfined),
        siteFile = { asked++; site[it] },
        now = { clock },
        timeZone = { TimeZone.of("Europe/Stockholm") },
    )

    private fun versions(code: Int, extra: String = "") =
        """{"schemaVersion":1,"platforms":{"mac":{"latestVersionCode":$code,"latestVersionName":"1.$code","url":"https://lunamux.dev/#/download"$extra}}}"""

    private fun news(vararg ids: String) =
        """{"schemaVersion":1,"items":[${ids.joinToString { """{"id":"$it","active":${!it.startsWith("old")},"title":"T","body":"B"}""" }}]}"""

    /** Waits for what [act] started, which goes by way of the disk. */
    private suspend fun NewsUpdatesBackingViewModel.after(act: NewsUpdatesBackingViewModel.() -> Unit, until: (NewsUpdatesBackingViewModel.State) -> Boolean): NewsUpdatesBackingViewModel.State {
        act()
        repeat(200) { if (until(stateFlow.value)) return stateFlow.value; kotlinx.coroutines.delay(10) }
        error("never came: ${stateFlow.value}")
    }

    @Test
    fun oneCheckADayAndWhatItFoundOutlivesARestart() = runBlocking {
        site["versions.json"] = versions(16)
        app().checkIfDue()
        assertEquals(2, asked)
        val again = app()
        again.checkIfDue()
        assertEquals(2, asked)
        assertEquals("1.16", again.stateFlow.value.latestVersionName)
        val updated = app(code = 16)
        updated.checkIfDue()
        assertFalse(updated.stateFlow.value.updateAvailable, "it is installed now")
        assertEquals("You have the newest version", updated.stateFlow.value.under)
        clock += 24 * 3_600_000L
        updated.checkIfDue()
        assertEquals(4, asked)
    }

    @Test
    fun aFileFromVersion110HasATimeButNothingToShowAndIsReadAgain() = runBlocking {
        File(home, ".termtastic").mkdirs()
        File(home, ".termtastic/local_state.json").writeText("""{"lastCheckEpochMillis":${clock - 1000},"dismissedNewsIds":["a"]}""")
        site["versions.json"] = versions(16)
        site["news.json"] = news("a", "b")
        val app = app()
        app.checkIfDue()
        assertEquals("1.16", app.stateFlow.value.latestVersionName)
        assertEquals(listOf("b"), app.stateFlow.value.newsItems.map { it.id })
    }

    @Test
    fun aDismissedUpdateIsQuietButStillOfferedAndTheNextOneCalls() = runBlocking {
        site["versions.json"] = versions(16)
        val app = app()
        app.checkIfDue()
        assertTrue(app.stateFlow.value.hasContent && app.stateFlow.value.hasNews)
        val quiet = app.after({ dismissUpdate() }) { !it.updateAvailable }
        assertFalse(quiet.hasContent)
        assertEquals(16, quiet.available?.latestVersionCode)
        assertTrue(quiet.restorable)
        site["versions.json"] = versions(17)
        app.checkNow()
        assertTrue(app.stateFlow.value.updateAvailable)
        app.after({ dismissUpdate() }) { !it.updateAvailable }
        app.after({ requestCheckNow() }) { it.updateAvailable }
        Unit
    }

    @Test
    fun newsIsNewUntilTheScreenWasClosed() = runBlocking {
        site["versions.json"] = versions(15)
        site["news.json"] = news("a", "old", "b")
        val app = app()
        app.checkIfDue()
        assertEquals(listOf("a", "b"), app.stateFlow.value.newsItems.map { it.id })
        assertTrue(app.stateFlow.value.hasNews)
        val seen = app.after({ markSeen() }) { it.seen.isNotEmpty() }
        assertFalse(seen.hasContent || seen.hasNews)
        assertEquals(2, seen.newsItems.size, "and it is still there to read")
        app.after({ dismissNews("a") }) { it.newsItems.size == 1 && it.restorable }
        app.after({ restoreAll() }) { it.newsItems.size == 2 && !it.restorable }
        Unit
    }

    @Test
    fun aFailedCheckChangesNothingAndIsToldOnlyToWhoAsked() = runBlocking {
        site["versions.json"] = versions(16)
        val app = app()
        app.checkIfDue()
        site["versions.json"] = """{"schemaVersion":2,"platforms":{}}"""
        clock += 25 * 3_600_000L
        app.checkIfDue()
        assertEquals("1.16", app.stateFlow.value.latestVersionName)
        assertFalse(app.stateFlow.value.failed)
        app.checkNow(asked = true)
        assertEquals("Could not check", app.checkedText(app.stateFlow.value))
    }

    @Test
    fun timesAndDatesAreThePersonsOwn() = runBlocking {
        site["versions.json"] = versions(15)
        val app = app()
        assertEquals("Not checked yet", app.checkedText(app.stateFlow.value))
        assertEquals("This is the version you have", app.stateFlow.value.under)
        app.checkIfDue()
        assertEquals("Checked at 21:34", app.checkedText(app.stateFlow.value))
        clock += 3 * 3_600_000L
        assertEquals("Checked 22 December", app.checkedText(app.stateFlow.value), "it is past midnight here")
        fun date(said: String?) = app.dateText(NewsItem("x", true, said, "T", "B"))
        assertEquals("Today", date("2026-12-23"))
        assertEquals("3 November", date("2026-11-03"))
        assertEquals("3 November 2025", date("2025-11-03"))
        assertEquals("soon", date("soon"))
        assertNull(date(null))
    }

    @Test
    fun theFileSaysWhereToDownloadAndTheButtonWhereItLeads() = runBlocking {
        site["versions.json"] = versions(16, ""","notes":"https://lunamux.dev/#/versions-macos","download":{"url":"https://x/y.zip","size":241400000,"sha256":"ab"}""")
        val app = app()
        app.checkIfDue()
        val version = app.stateFlow.value.available!!
        assertEquals("https://lunamux.dev/#/versions-macos", version.notes)
        assertEquals("New version, 241 MB", MacUpdate().under(version))
        assertEquals("Lunamux 1.16 is available (241 MB).", MacUpdate().line(version))
        assertEquals("Download", version.updateLabel)
        assertEquals("Update in the App Store", version.copy(url = "https://apps.apple.com/app/id6780234087").updateLabel)
        assertEquals("Update in Google Play", version.copy(url = "https://play.google.com/store/apps/details?id=x").updateLabel)
    }

    @Test
    fun theMacsStepsHaveWords() {
        val version = PlatformVersionInfo(16, "1.11.0", "https://lunamux.dev/", download = VersionDownload("u", 1, "s"))
        val half = MacUpdate(MacUpdate.step("downloading"), 16, 118_000_000, 241_000_000)
        assertEquals("118 of 241 MB", half.under(version))
        assertEquals(48, half.percent)
        assertEquals(MacUpdate.Step.NONE, MacUpdate.step("something new"))
        assertTrue(MacUpdate(MacUpdate.Step.FAILED, why = "server").restartFailed)
        assertEquals("A terminal is open. What is running in it will stop. Your layout and scrollback are kept.", MacUpdate.askNote(1))
        assertTrue(MacUpdate.askNote(-1).startsWith("What is running in your terminals"))
    }
}
