/* AppUpdates.kt
 * The main process's half of News & Updates.
 *
 *  - Reads `versions.json` and `news.json` from the website for the renderer,
 *    because a page cannot say in its own words who asks, and the website
 *    counts by that. The packaged Mac app also says which install it is: a
 *    random id made on this Mac (see [AppUpdates.installId]).
 *  - Downloads and installs a new version of the Mac app, through
 *    `electron/updates.js`.
 *  - Makes sure the background server never outlives the version it came with,
 *    since that server is also what the window's page is loaded from.
 *
 * The renderer's half is `NewsUpdatesDialog.kt` in :web, through the bridge in
 * `electron/preload.js`.
 */
package se.soderbjorn.lunamux.electron

import kotlin.js.Promise
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.await
import kotlinx.coroutines.delay
import kotlinx.coroutines.promise

/**
 * Installs new versions of the app and reads the website's files. One per
 * process; [install] is called once by [main].
 *
 * @see TRIAL
 */
internal object AppUpdates {
    /** Where the website's files are, and where a build may be downloaded from besides GitHub. */
    private const val SITE = "https://lunamux.dev/"

    /** Every release is a file on Lunamux's own GitHub repository. */
    private const val RELEASES = "/soderbjorn/lunamux/releases/download/"

    /** The only files the renderer can ask for. */
    private val SITE_FILES = setOf("versions.json", "news.json")

    /** Larger than this is no file of ours. */
    private const val LARGEST_FILE = 262_144

    /** How long the server is given to stop, and macOS to restart the app. */
    private const val PATIENCE_MS = 20_000

    /**
     * A site on this Mac that stands in for the real one: the rehearsal's, or
     * the one named by `LUNAMUX_NEWS_FROM` when running from the source tree.
     */
    private val ownSite: String? =
        (TRIAL?.site as? String) ?: (process.env.LUNAMUX_NEWS_FROM as? String)?.takeIf { it.isNotEmpty() && !app.isPackaged }

    /**
     * Whether the app can replace itself. Only a packaged Mac app can; the
     * renderer links to the website otherwise. Forwarded to the renderer by
     * [createWindow] as `--lunamux-self-update`.
     */
    val supported: Boolean = app.isPackaged && process.platform == "darwin" && !IS_DEV_LAUNCH && INSTANCE == null

    private val scope: CoroutineScope = MainScope()

    /** What `electron/updates.js` returned: `{ look, download, cancel, hand, back, state }`. */
    private var updater: dynamic = null

    /** True from the moment a restart is agreed to until it has failed, so that a second press does nothing. */
    private var restarting = false

    /**
     * Creates the updater and registers the IPC handlers behind the bridge in
     * `electron/preload.js`. Called once by [main], after `userData` is set.
     */
    fun install() {
        if (supported) updater = createUpdater()

        ipcMain.handle("fetch-site-file") { _, file ->
            val name = file as? String
            if (name in SITE_FILES) scope.promise { fetchSiteFile(name!!) } else null
        }
        ipcMain.handle("update-look") { _, build -> updater?.look(build) }
        ipcMain.handle("update-download") { _, build ->
            // Not awaited: how it goes is told through `update-state`.
            updater?.download(build)
            Unit
        }
        ipcMain.handle("update-cancel") { _, _ ->
            updater?.cancel()
            Unit
        }
        ipcMain.handle("update-restart") { _, agreed -> scope.promise { restart(agreed == true) } }
    }

    private fun createUpdater(): dynamic {
        // Relative to this bundle's place, electron/resources/main/.
        val create: dynamic = js("require('../../updates.js')")
        val options: dynamic = js("({})")
        options.autoUpdater = autoUpdater
        options.folder = NodePath.join(app.getPath("userData"), "update")
        options.own = readBundleVersion().toIntOrNull() ?: 0
        options.from = { url: dynamic -> mayDownloadFrom(url) }
        options.bundle = app.getAppPath()
        options.changed = { state: dynamic ->
            mainWindow?.takeIf { !it.isDestroyed() }?.webContents?.send("update-state", state)
        }
        return create(options)
    }

    /**
     * Whether a build may be downloaded from [url]: Lunamux's releases on
     * GitHub, its website, or, in a rehearsal, the server on this Mac.
     */
    private fun mayDownloadFrom(url: dynamic): Boolean {
        val site = ownSite
        return (url.origin == "https://github.com" && (url.pathname as String).startsWith(RELEASES)) ||
            url.origin == "https://lunamux.dev" ||
            (site != null && url.hostname == "127.0.0.1" && site.startsWith("${url.origin}/"))
    }

    // ── The website's files ──────────────────────────────────────────

    /**
     * @param name one of [SITE_FILES]
     * @return its text, or `null` when it could not be had
     */
    private suspend fun fetchSiteFile(name: String): String? = try {
        val headers: dynamic = js("({})")
        val agent = if (process.platform == "darwin") "Lunamux-Mac" else "Lunamux-Desktop"
        headers["User-Agent"] = "$agent/${app.getVersion()} (${readBundleVersion()})"
        // With one of the two files only, so that one check is counted once.
        if (name == "versions.json") installHeader()?.let { headers["Lunamux-Install"] = it }
        val options: dynamic = js("({ cache: 'no-store', signal: AbortSignal.timeout(10000) })")
        options.headers = headers
        val answer = js("fetch")((ownSite ?: SITE) + name, options).unsafeCast<Promise<dynamic>>().await()
        val text = if (answer.ok == true) answer.text().unsafeCast<Promise<String>>().await() else null
        text?.takeIf { it.length <= LARGEST_FILE }
    } catch (_: Throwable) {
        null
    }

    /**
     * What the website counts installs by: the id, and the main version of
     * macOS. Only from the real, packaged Mac app: a run from the source tree
     * would be counted as a new person.
     */
    private fun installHeader(): String? {
        if (!supported || (TRIAL != null && ownSite == null)) return null
        val id = installId() ?: return null
        val system = (process.asDynamic().getSystemVersion() as? String)?.substringBefore('.')?.toIntOrNull()
        return id + (system?.let { "; os=$it" } ?: "")
    }

    /**
     * The random id of this install: 32 hexadecimal digits, made from nothing
     * on first use and kept in `userData/install-id`. It says nothing about the
     * person or the Mac, and the phones and the browser have none.
     *
     * @return the id, or `null` when it could not be kept, since one that
     *   changes every day would be counted as many installs
     */
    private fun installId(): String? = try {
        val path = NodePath.join(app.getPath("userData"), "install-id")
        val kept = if (NodeFs.existsSync(path)) NodeFs.readFileSync(path, "utf8").trim() else ""
        if (Regex("[0-9a-f]{32}").matches(kept)) kept
        else {
            val made = js("require('crypto').randomBytes(16).toString('hex')") as String
            NodeFs.writeFileSync(path, made)
            made
        }
    } catch (_: Throwable) {
        null
    }

    // ── The restart ──────────────────────────────────────────────────

    /**
     * Restarts into the downloaded version.
     *
     * The server goes first, and all the way: it runs from inside the app that
     * is about to be replaced, and the new version would load its page from one
     * that was left. When it will not stop, nothing is installed.
     *
     * @param agreed whether the person has said yes to ending the terminals
     * @return how many terminals it would end when that has to be asked first,
     *   `-1` when the server could not say, or `0` when there is nothing to ask
     */
    private suspend fun restart(agreed: Boolean): Int {
        val up = updater ?: return 0
        if (restarting || quitConfirmed) return 0
        val listening = isPortListening(SERVER_PORT).await()
        if (!agreed && listening) {
            val terminals = serverStatus()?.terminals ?: -1
            if (terminals != 0) return terminals
        }
        restarting = true
        try {
            if (up.hand().unsafeCast<Promise<Boolean>>().await() != true) return 0
            if (listening && !stopServer()) {
                up.back("server")
                return 0
            }
            quitConfirmed = true
            console.log("Update: restarting")
            // Still here after a while: macOS did not do it, and this window has no server any more.
            js("setTimeout")({
                app.asDynamic().relaunch()
                app.asDynamic().exit()
            }, PATIENCE_MS)
            autoUpdater.quitAndInstall()
            return 0
        } finally {
            restarting = false
        }
    }

    /**
     * Asks the server to save everything and stop, and waits until its port is
     * free.
     *
     * @return whether it is gone
     */
    private suspend fun stopServer(): Boolean {
        postShutdown(10_000).await()
        repeat(PATIENCE_MS / 200) {
            if (!isPortListening(SERVER_PORT).await()) return true
            delay(200)
        }
        return false
    }

    // ── A server from another version ────────────────────────────────

    /**
     * What `GET /admin/status` answered.
     *
     * @property terminals how many are running, or `null` when the server is
     *   from before it could say.
     * @property build the build of the app that started it, or `null` when no app did.
     */
    private class ServerStatus(val terminals: Int?, val build: String?)

    /**
     * Asks the running server about itself.
     *
     * @return its answer; one with no [ServerStatus.terminals] from a server
     *   that is older than the question; `null` when there was no answer
     */
    private suspend fun serverStatus(): ServerStatus? {
        val body = Promise<String?> { resolve, _ ->
            val options: dynamic = js("({ host: '127.0.0.1', path: '/admin/status', timeout: 5000, rejectUnauthorized: false })")
            options.port = SERVER_PORT
            val request: dynamic = js("require('https')").get(options) { response: dynamic ->
                var text = ""
                response.setEncoding("utf8")
                response.on("data") { chunk: String -> text += chunk }
                response.on("end") { _: dynamic -> resolve(text) }
                response.on("error") { _: dynamic -> resolve(null) }
            }
            request.on("timeout") { _: dynamic -> request.destroy() }
            request.on("error") { _: dynamic -> resolve(null) }
            Unit
        }.await() ?: return null
        return try {
            val said = JSON.parse<dynamic>(body)
            ServerStatus((said.terminals as? Int), said.build as? String)
        } catch (_: Throwable) {
            // The page that an older server answers every unknown address with.
            ServerStatus(null, null)
        }
    }

    /**
     * Offers to replace a server that another version of the app left running.
     *
     * A new version that was installed by hand finds the old server still
     * there, and its window would show that server's old page. Called by
     * [ensureServerThenCreateWindow] when the port is already taken.
     *
     * @return a promise of whether a server is still listening: `false` once the
     *   old one is gone, so that the caller starts its own
     */
    fun replaceOldServer(): Promise<Boolean> = scope.promise {
        if (!app.isPackaged) return@promise true
        val status = serverStatus() ?: return@promise true
        // A server that no app started, such as one run from the source tree, is left alone.
        if (status.terminals != null && (status.build == null || status.build == readBundleVersion())) return@promise true
        val options: dynamic = js("({ type: 'question', buttons: ['Restart Server', 'Not Now'], defaultId: 0, cancelId: 1 })")
        options.message = "Restart Lunamux's background server?"
        options.detail = "The server from another version of Lunamux is still running, so this window would show that version. " +
            when (val terminals = status.terminals) {
                0 -> "No terminals are open."
                1 -> "A terminal is open. What is running in it will stop."
                null -> "What is running in your terminals will stop. Your layout and scrollback are kept."
                else -> "$terminals terminals are open. What is running in them will stop. Your layout and scrollback are kept."
            }
        if (dialog.showMessageBoxSync(null, options) != 0) return@promise true
        !stopServer()
    }
}
