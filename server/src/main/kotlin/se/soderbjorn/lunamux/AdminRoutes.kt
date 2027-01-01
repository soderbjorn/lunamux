/**
 * `/admin/...` routes for graceful server lifecycle control from the
 * Electron host process.
 *
 * The bundled server is intentionally long-lived — terminal sessions
 * survive Electron UI restarts. To install a new Lunamux version,
 * however, the server must stop so the .app bundle's `server.jar` can
 * be replaced. This file exposes a localhost-only HTTP endpoint that lets
 * Electron trigger that stop, with the same final-flush guarantees as the
 * JVM shutdown hook in [main], and one that tells it beforehand how many
 * terminals the stop would end and which build of the app started the server.
 *
 * @see Application.module
 * @see ServerInitializer
 */
package se.soderbjorn.lunamux

import io.ktor.http.ContentType
import io.ktor.http.HttpStatusCode
import io.ktor.server.plugins.origin
import io.ktor.server.response.respond
import io.ktor.server.response.respondText
import io.ktor.server.routing.Route
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import org.slf4j.LoggerFactory
import se.soderbjorn.lunamux.persistence.SettingsRepository
import kotlin.system.exitProcess

private val LOG = LoggerFactory.getLogger("AdminRoutes")

/**
 * Returns true for any loopback host the Ktor request can report. We
 * accept the IPv4 and IPv6 short and long forms so a request that
 * arrives on the IPv6 loopback isn't rejected.
 *
 * @param host the raw remote address string from the request origin
 * @return whether [host] is a localhost address
 */
private fun isLocalhost(host: String?): Boolean =
    host == "127.0.0.1" ||
        host == "::1" ||
        host == "0:0:0:0:0:0:0:1" ||
        host.equals("localhost", ignoreCase = true)

/**
 * The body of `GET /admin/status`: `{"terminals":3,"build":"16"}`.
 *
 * Read by `serverStatus()` in the Electron main process, which asks before a
 * restart that would end terminals, and which compares `build` with its own to
 * notice a server left behind by an earlier version. A server from before this
 * endpoint existed answers with the web page instead, which is not JSON.
 *
 * @param terminals how many terminal sessions have a live process
 * @param build     the build number the desktop app passed as `-Dlunamux.appBuild`,
 *   or `null`/anything else than digits when it was started some other way
 * @return the JSON text
 */
internal fun adminStatusJson(terminals: Int, build: String?): String {
    val said = build?.takeIf { it.isNotEmpty() && it.all(Char::isDigit) }
    return """{"terminals":$terminals,"build":${said?.let { "\"$it\"" } ?: "null"}}"""
}

/**
 * Mount the `/admin/...` REST endpoints on this [Route].
 *
 * Currently exposes:
 *  - `POST /admin/shutdown` — synchronously flushes the same state the
 *    JVM shutdown hook flushes (window config and scrollback for every
 *    live leaf), responds `200 OK`, then triggers `exitProcess(0)` from
 *    a short-delayed daemon thread so Netty has time to finish writing
 *    the response before the JVM dies.
 *
 *  - `GET /admin/status` — how many terminals are running and which build
 *    of the desktop app started this server, as JSON (see [adminStatusJson]).
 *
 * Both routes are gated on the request originating from the
 * loopback interface. The server binds to `0.0.0.0` (so the "allow
 * connections from other sources than localhost" setting can be flipped
 * at runtime) but `/admin/...` is never answered across the network —
 * only the embedding Electron host process can ask and stop it.
 *
 * Called by [Application.module] from `Application.kt`.
 *
 * @param settingsRepo    the SQLite-backed settings store, shared with the rest of the server
 * @param scrollbackSaver the periodic scrollback flusher returned by [installScrollbackSaver]
 *
 * @see ScrollbackSaver.saveAll
 * @see SettingsRepository.saveWindowConfig
 */
internal fun Route.adminRoutes(
    settingsRepo: SettingsRepository,
    scrollbackSaver: ScrollbackSaver,
) {
    get("/admin/status") {
        if (!isLocalhost(call.request.origin.remoteAddress)) {
            call.respond(HttpStatusCode.Forbidden)
            return@get
        }
        val running = TerminalSessions.list().count { (_, session) -> session.isProcessAlive() }
        call.respondText(
            adminStatusJson(running, System.getProperty("lunamux.appBuild")),
            ContentType.Application.Json,
        )
    }
    post("/admin/shutdown") {
        val origin = call.request.origin
        // remoteAddress, not remoteHost: remoteHost reverse-DNS-resolves the
        // peer, which blocks ~5 s for LAN addresses without PTR records. The
        // raw IP is also the safer input for a loopback policy check.
        if (!isLocalhost(origin.remoteAddress)) {
            LOG.warn("Refusing /admin/shutdown from non-loopback origin: ${origin.remoteAddress}")
            call.respond(HttpStatusCode.Forbidden)
            return@post
        }
        // Synchronous flush before the 200 response: returning OK is
        // the contract Electron relies on to know that all unsaved
        // window config and scrollback have hit disk. The JVM shutdown
        // hook flushes again on exit (idempotent), but waiting for it
        // would mean returning 200 before the data is durable.
        runCatching {
            settingsRepo.saveWindowConfig(WindowState.config.value.withBlankSessionIds())
            scrollbackSaver.saveAll(force = true)
        }.onFailure {
            LOG.error("Final flush failed during /admin/shutdown", it)
        }
        LOG.info("/admin/shutdown accepted; scheduling JVM exit")
        call.respond(HttpStatusCode.OK)
        // Daemon thread with a small delay so Netty can flush the
        // response bytes before exitProcess tears the JVM down. 200 ms
        // is well above any localhost loopback round-trip yet still
        // imperceptible to the user.
        Thread {
            Thread.sleep(200)
            exitProcess(0)
        }.also { it.isDaemon = true; it.name = "admin-shutdown" }.start()
    }
}
