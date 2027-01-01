/**
 * The line at the top of the window about a new version of the app: that there is
 * one, how its download is going, and that it is ready. It floats just under the
 * top bar of the desktop (Electron) renderer, so that nobody misses it, and its
 * cross hides it. It also holds the buttons it shares with [NewsDialog].
 *
 * @see MacUpdater
 */
package se.soderbjorn.lunamux

import kotlinx.browser.document
import org.w3c.dom.HTMLElement
import se.soderbjorn.lunamux.client.newsupdates.MacUpdate
import se.soderbjorn.lunamux.client.update.PlatformVersionInfo

/** Draws the line. */
internal object UpdateBanner {
    /**
     * The build and step the line is not to mention again, until the app is
     * started again, somebody checks, or "Restore dismissed". A version that is
     * only available is dismissed for good instead.
     */
    private var hushed: Pair<Long, MacUpdate.Step>? = null

    /** What is on the screen, except for how far a download has come. */
    private var drawn: String? = null

    /** Whether the cross has hidden something that "Restore dismissed" brings back. */
    val isHushed: Boolean get() = hushed != null

    /** Let it speak again. Called when somebody checks, or restores what was dismissed. */
    fun unhush() { hushed = null }

    /** Draw it, change it or take it away. Called by [redrawNewsUpdates]. */
    fun redraw() {
        val state = newsUpdatesViewModel?.stateFlow?.value ?: return
        val update = MacUpdater.update
        // A dismissed version is quiet, but its download was asked for.
        val version = (if (update.step == MacUpdate.Step.NONE) state.available.takeIf { state.updateAvailable } else state.available)
            ?.takeUnless { NewsDialog.isOpen || hushed == it.latestVersionCode to update.step }
        val old = document.getElementById(ID) as? HTMLElement
        if (version == null) {
            drawn = null
            old?.remove()
            return
        }
        val key = "${version.hashCode()} ${update.step} ${update.why}"
        if (old != null && key == drawn) return showProgress(old, version)
        drawn = key

        val bar = element("div", "update-banner")
        bar.id = ID
        bar.appendChild(element("span", "update-banner-says", update.line(version)).also { it.setAttribute("role", "status") })
        if (update.step == MacUpdate.Step.DOWNLOADING) {
            bar.appendChild(progressBar(version))
            // Room for the last number from the start, so that the line does not grow on the way.
            val soFar = element("span", "update-so-far", update.soFar)
            soFar.style.minWidth = "${update.copy(got = update.size).soFar.length}ch"
            bar.appendChild(soFar)
        }
        // The one that matters is last here, beside the cross.
        updateButtons(version).reversed().forEach { bar.appendChild(it) }
        if (update.step != MacUpdate.Step.RESTARTING) {
            bar.appendChild(crossButton("Dismiss") {
                if (update.step == MacUpdate.Step.NONE) newsUpdatesViewModel?.dismissUpdate()
                else hushed = version.latestVersionCode to update.step
                redrawNewsUpdates()
            })
        }
        if (old != null) old.replaceWith(bar) else document.body?.appendChild(bar)
    }

    private const val ID = "update-banner"
}

/**
 * The buttons for where the update is now, the one that matters first. Used by
 * [UpdateBanner] and [NewsDialog].
 *
 * @param version the version there is.
 * @return new buttons, none while it restarts.
 */
internal fun updateButtons(version: PlatformVersionInfo): List<HTMLElement> {
    val notes = version.notes?.let { url -> actionButton("What's new") { openExternalUrl(url) } }
    // An app that cannot replace itself leads to the page instead.
    val download = if (MacUpdater.supported && version.download != null) actionButton("Download", primary = true) { MacUpdater.download() }
    else actionButton("Download", primary = true) { openExternalUrl(version.url) }
    return when (MacUpdater.update.step) {
        MacUpdate.Step.NONE -> listOfNotNull(download, notes)
        MacUpdate.Step.DOWNLOADING -> listOf(actionButton("Cancel") { MacUpdater.cancel() })
        MacUpdate.Step.READY -> listOfNotNull(actionButton("Restart to update", primary = true) { MacUpdater.restart() }, notes)
        MacUpdate.Step.RESTARTING -> emptyList()
        MacUpdate.Step.FAILED -> listOf(
            actionButton("Try again", primary = true) {
                if (MacUpdater.update.restartFailed) MacUpdater.restart() else MacUpdater.download()
            },
            actionButton("Download from the website") { openExternalUrl(version.url) },
        )
    }
}

/**
 * How much of the download has come. [showProgress] moves it.
 *
 * @param version the version there is.
 * @return the bar.
 */
internal fun progressBar(version: PlatformVersionInfo): HTMLElement {
    val bar = element("div", "update-bar")
    bar.setAttribute("role", "progressbar")
    bar.setAttribute("aria-label", MacUpdater.update.line(version))
    bar.appendChild(element("div", "update-bar-fill"))
    showProgress(bar, version)
    return bar
}

/**
 * Move the progress inside [root] to where the download is, without drawing the
 * buttons again: that would take a button away from under a press.
 *
 * @param root the line, the dialog's left half, or the bar itself.
 * @param version the version there is.
 */
internal fun showProgress(root: HTMLElement, version: PlatformVersionInfo) {
    val update = MacUpdater.update
    val bar = (if (root.classList.contains("update-bar")) root else root.querySelector(".update-bar")) as? HTMLElement ?: return
    bar.setAttribute("aria-valuenow", update.percent.toString())
    (bar.firstElementChild as? HTMLElement)?.style?.width = "${update.percent}%"
    root.querySelector(".update-so-far")?.textContent = update.soFar
    root.querySelector(".news-app-under")?.textContent = update.under(version)
}

/**
 * A button with words on it.
 *
 * @param label the words.
 * @param primary whether it is the one that matters.
 * @param press what it does.
 * @return the button.
 */
internal fun actionButton(label: String, primary: Boolean = false, press: () -> Unit): HTMLElement =
    element("button", "news-button" + if (primary) " primary" else "", label).also { it.addEventListener("click", { press() }) }

/**
 * A small cross.
 *
 * @param label what it does, for a pointer that rests on it and for a screen reader.
 * @param spoken what a screen reader says instead, when [label] is not enough.
 * @param press what it does.
 * @return the button.
 */
internal fun crossButton(label: String, spoken: String = label, press: () -> Unit): HTMLElement =
    iconButton("""<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18"/></svg>""", label, spoken, press)

/**
 * A button with a picture on it.
 *
 * @param svg the picture, from this source code and never from the website.
 * @param label see [crossButton].
 * @param spoken see [crossButton].
 * @param press what it does.
 * @return the button.
 */
internal fun iconButton(svg: String, label: String, spoken: String = label, press: () -> Unit): HTMLElement {
    val button = element("button", "news-icon-button")
    button.innerHTML = svg
    button.title = label
    button.setAttribute("aria-label", spoken)
    button.addEventListener("click", { press() })
    return button
}
