/**
 * External-link helper for the Lunamux desktop (Electron) renderer: the bridge
 * News & Updates uses to open web pages in the user's default browser.
 *
 * @see NewsDialog
 * @see UpdateBanner
 */
package se.soderbjorn.lunamux

import kotlinx.browser.window

/**
 * Open [url] in the user's default browser via the Electron `openExternalUrl`
 * IPC bridge, falling back to `window.open` if the bridge is unavailable.
 *
 * Called by the "Download", "What's new" and "Learn more" links of
 * [NewsDialog] and [UpdateBanner].
 *
 * @param url the absolute http(s) URL to open externally.
 */
internal fun openExternalUrl(url: String) {
    val electronApi = window.asDynamic().electronApi
    if (electronApi?.openExternalUrl != null) {
        electronApi.openExternalUrl(url)
    } else {
        window.open(url, "_blank")
    }
}
