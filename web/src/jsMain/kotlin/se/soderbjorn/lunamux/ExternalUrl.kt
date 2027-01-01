/**
 * External-link helper for the Lunamux desktop (Electron) renderer: the bridge
 * News & Updates and the links in terminals use to open web pages in the user's
 * default browser.
 *
 * @see NewsDialog
 * @see UpdateBanner
 * @see terminalLinkHandler
 */
package se.soderbjorn.lunamux

import kotlinx.browser.window

/**
 * Open [url] in the user's default browser via the Electron `openExternalUrl`
 * IPC bridge, falling back to `window.open` if the bridge is unavailable.
 *
 * Called by the "Download", "What's new" and "Learn more" links of
 * [NewsDialog] and [UpdateBanner], and by [terminalLinkHandler] when the user
 * Cmd-clicks a link in a terminal.
 *
 * @param url the absolute http(s) URL to open externally.
 */
internal fun openExternalUrl(url: String) {
    val electronApi = window.asDynamic().electronApi
    if (electronApi?.openExternalUrl != null) {
        electronApi.openExternalUrl(url)
    } else {
        // `noopener` so the opened page cannot reach back into Lunamux
        // through `window.opener` — terminal links carry program-chosen URLs.
        window.open(url, "_blank", "noopener,noreferrer")
    }
}
