/**
 * The desktop renderer's half of installing a new version of the Mac app.
 *
 * [MacUpdater] is the only thing here that talks to `electron/updates.js`, by way
 * of `window.electronApi` and the Electron main process. It keeps the latest state
 * that came from there as a [MacUpdate], and asks before a restart that would end
 * terminals. [NewsDialog] and [UpdateBanner] draw it and call it.
 *
 * @see startNewsUpdatesChecker
 */
package se.soderbjorn.lunamux

import kotlinx.browser.document
import kotlinx.browser.window
import org.w3c.dom.HTMLButtonElement
import org.w3c.dom.HTMLElement
import org.w3c.dom.events.Event
import org.w3c.dom.events.KeyboardEvent
import se.soderbjorn.lunamux.client.newsupdates.MacUpdate

/** Downloads and installs a new version, and says how far that has got. */
internal object MacUpdater {
    /** The preload bridge, when this app can replace itself; `null` in a browser, on Linux and Windows, and from the source tree. */
    private var bridge: dynamic = null

    /** What `updates.js` said last. */
    var update: MacUpdate = MacUpdate()
        private set

    /** Whether the app can install a version itself, and not only link to it. */
    val supported: Boolean get() = bridge != null

    /**
     * Connect to the Electron main process. Called once by
     * [startNewsUpdatesChecker].
     *
     * Also puts `lunamuxShowUpdate(state)` on `window`, to look at each step
     * without an update: `lunamuxShowUpdate({ step: "downloading", got: 1.18e8,
     * size: 2.41e8 })`, and `{ step: "ready", ends: 3 }` for the question.
     */
    fun start() {
        val api = window.asDynamic().electronApi
        if (api?.selfUpdate == true) {
            bridge = api
            api.onUpdateState({ state: dynamic -> changed(state) })
        }
        window.asDynamic().lunamuxShowUpdate = { state: dynamic ->
            changed(state)
            (state.ends as? Number)?.let { ask(it.toInt()) }
        }
    }

    private fun changed(state: dynamic) {
        fun number(of: dynamic) = (of as? Number)?.toLong() ?: 0
        val before = update.step
        update = MacUpdate(
            MacUpdate.step(state.step as? String), number(state.code), number(state.got), number(state.size), state.why as? String,
        )
        // The restart was called off after the server had gone, or is about to begin.
        if (before != update.step) updateAggregateStatus()
        redrawNewsUpdates()
    }

    /** The version there is, as `updates.js` wants it, or `null` when it has nothing to download. */
    private fun build(): dynamic {
        val newest = newsUpdatesViewModel?.stateFlow?.value?.available ?: return null
        val file = newest.download ?: return null
        val said = js("({})")
        said.code = newest.latestVersionCode.toDouble()
        said.url = file.url
        said.size = file.size.toDouble()
        said.sha256 = file.sha256
        return said
    }

    /** Tell the updater which version is the newest, so that one downloaded earlier is ready at once. Called after each check. */
    fun look() {
        bridge?.updateLook(build())
    }

    /** Start the download. Called by the "Download" and "Try again" buttons. */
    fun download() {
        val build = build() ?: return
        bridge?.updateDownload(build)
    }

    /** Stop the download that is under way. Called by its cross and "Cancel". */
    fun cancel() {
        bridge?.updateCancel()
    }

    /**
     * Restart into the downloaded version, after asking when that ends terminals.
     * Called by "Restart to update".
     *
     * @param agreed whether that has been asked already.
     */
    fun restart(agreed: Boolean = false) {
        bridge?.updateRestart(agreed)?.then { terminals: dynamic ->
            val count = (terminals as? Number)?.toInt() ?: 0
            if (count != 0) ask(count)
        }
    }

    /**
     * Ask about the one thing a restart ends that cannot be had back.
     *
     * @param terminals how many are open, or a negative number when that is not known.
     */
    private fun ask(terminals: Int) {
        if (document.getElementById(ASK_ID) != null) return
        val before = document.activeElement as? HTMLElement
        val backdrop = element("div", "dt-modal-backdrop")
        backdrop.id = ASK_ID
        val card = element("div", "dt-modal")
        card.setAttribute("role", "alertdialog")
        card.setAttribute("aria-modal", "true")
        card.setAttribute("aria-labelledby", "$ASK_ID-title")
        card.appendChild(element("h2", "dt-modal-title", "Restart to update?").also { it.id = "$ASK_ID-title" })
        card.appendChild(element("p", "dt-modal-message", MacUpdate.askNote(terminals)))
        val buttons = element("div", "dt-modal-buttons")
        val cancel = element("button", "dt-modal-btn dt-modal-btn-cancel", "Cancel") as HTMLButtonElement
        val restart = element("button", "dt-modal-btn dt-modal-btn-confirm", "Restart") as HTMLButtonElement
        buttons.appendChild(cancel)
        buttons.appendChild(restart)
        card.appendChild(buttons)
        backdrop.appendChild(card)

        var onKey: ((Event) -> Unit)? = null
        fun close() {
            backdrop.remove()
            document.removeEventListener("keydown", onKey, true)
            before?.focus()
        }
        // Before the dialog under it, which Escape would close as well.
        onKey = { ev: Event ->
            if ((ev as KeyboardEvent).key == "Escape") {
                ev.stopPropagation()
                close()
            }
        }
        cancel.addEventListener("click", { close() })
        restart.addEventListener("click", { close(); restart(agreed = true) })
        backdrop.addEventListener("click", { ev -> if (ev.target === backdrop) close() })
        document.addEventListener("keydown", onKey, true)
        document.body?.appendChild(backdrop)
        restart.focus()
    }

    private const val ASK_ID = "update-ask-dialog"
}

/**
 * A new element. Shared by the files of News & Updates.
 *
 * @param tag the element's name.
 * @param className its class or classes.
 * @param text its text, which is never read as HTML.
 * @return the element, in no document yet.
 */
internal fun element(tag: String, className: String, text: String? = null): HTMLElement {
    val el = document.createElement(tag) as HTMLElement
    el.className = className
    if (tag == "button") el.setAttribute("type", "button")
    if (text != null) el.textContent = text
    return el
}
