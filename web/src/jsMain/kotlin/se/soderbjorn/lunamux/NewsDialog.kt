/**
 * "News & Updates" dialog for the Lunamux desktop (Electron) renderer.
 *
 * Opened from the top-bar bell and from "Check for Updates…" in the app menu. The
 * app's own version is on the left: the newest there is, with the buttons to
 * download and install it, or the one that is running. The news is on the right.
 * The design is Omnivern's.
 *
 * It is drawn again whenever [NewsUpdatesBackingViewModel] or [MacUpdater]
 * changes, each half only when what it shows has. Closing it marks the news as
 * seen.
 *
 * Reuses the modal overlay of [showAboutDialog] (`.pane-modal-overlay` +
 * `.pane-modal`; closed by its cross, the backdrop, or Escape).
 *
 * @see startNewsUpdatesChecker
 * @see UpdateBanner
 */
package se.soderbjorn.lunamux

import kotlinx.browser.document
import kotlinx.browser.window
import org.w3c.dom.HTMLElement
import org.w3c.dom.events.Event
import org.w3c.dom.events.KeyboardEvent
import se.soderbjorn.lunamux.client.news.NewsItem
import se.soderbjorn.lunamux.client.newsupdates.MacUpdate
import se.soderbjorn.lunamux.client.newsupdates.NewsUpdatesBackingViewModel

/** The dialog. There is at most one. */
internal object NewsDialog {
    private var overlay: HTMLElement? = null
    private var appHalf: HTMLElement? = null
    private var newsHalf: HTMLElement? = null

    /** What each half shows now, to tell whether it has to be drawn again. */
    private var appDrawn: String? = null
    private var newsDrawn: String? = null

    /** News that is on its way out: it slides away first. */
    private val leaving = mutableSetOf<String>()

    /** Where the keyboard was before the dialog opened. */
    private var focusBefore: HTMLElement? = null

    /** Whether it is on the screen. The line at the top is not, meanwhile. */
    val isOpen: Boolean get() = overlay != null

    private val onKey: (Event) -> Unit = { ev -> if ((ev as KeyboardEvent).key == "Escape") close() }

    /** Open it, unless it is open. Does nothing before [startNewsUpdatesChecker]. */
    fun open() {
        if (isOpen || newsUpdatesViewModel == null) return
        focusBefore = document.activeElement as? HTMLElement
        val over = element("div", "pane-modal-overlay")
        over.id = "news-dialog"
        val card = element("div", "pane-modal news-dialog")
        card.setAttribute("role", "dialog")
        card.setAttribute("aria-modal", "true")
        card.setAttribute("aria-label", "News & Updates")
        card.setAttribute("tabindex", "-1")

        val head = element("div", "news-head")
        head.appendChild(element("h2", "news-head-title", "News & Updates"))
        head.appendChild(crossButton("Close") { close() })
        card.appendChild(head)

        val halves = element("div", "news-halves")
        val app = element("div", "news-app")
        app.setAttribute("role", "group")
        app.setAttribute("aria-label", "Update")
        val news = element("div", "news-list")
        news.setAttribute("role", "region")
        news.setAttribute("aria-label", "News")
        news.setAttribute("tabindex", "0")
        halves.appendChild(app)
        halves.appendChild(news)
        card.appendChild(halves)
        over.appendChild(card)
        over.addEventListener("click", { ev -> if (ev.target === over) close() })
        document.addEventListener("keydown", onKey)

        overlay = over
        appHalf = app
        newsHalf = news
        appDrawn = null
        newsDrawn = null
        redrawNewsUpdates()
        document.body?.appendChild(over)
        card.focus()
    }

    /** Close it. What was in it has now been seen. */
    fun close() {
        val over = overlay ?: return
        overlay = null
        appHalf = null
        newsHalf = null
        document.removeEventListener("keydown", onKey)
        over.remove()
        newsUpdatesViewModel?.markSeen()
        redrawNewsUpdates()
        focusBefore?.focus()
    }

    /** Draw what has changed. Called by [redrawNewsUpdates]. */
    fun redraw() {
        val model = newsUpdatesViewModel ?: return
        val state = model.stateFlow.value
        val app = appHalf ?: return
        val news = newsHalf ?: return

        val update = MacUpdater.update
        // All but how far the download has come: that is only moved.
        val appKey = listOf(
            state.name, state.under, state.available?.hashCode(), update.step, update.why, model.checkedText(state), state.restorable, UpdateBanner.isHushed,
        ).joinToString("|")
        if (appKey != appDrawn) {
            appDrawn = appKey
            redrawInside(app) { drawApp(app, model, state) }
        } else {
            state.available?.let { showProgress(app, it) }
        }

        val newsKey = "${state.newsItems.hashCode()} ${state.seen.hashCode()} ${leaving.hashCode()}"
        if (newsKey != newsDrawn) {
            newsDrawn = newsKey
            redrawInside(news) { drawNews(news, model, state) }
        }
    }

    /** Empties [half] and fills it with [draw], and gives the keyboard back to the button that had it. */
    private fun redrawInside(half: HTMLElement, draw: () -> Unit) {
        val held = (document.activeElement as? HTMLElement)?.takeIf { half.contains(it) && it !== half }
        val name = held?.let { it.getAttribute("aria-label") ?: it.textContent }
        val scrolled = half.scrollTop
        half.innerHTML = ""
        draw()
        half.scrollTop = scrolled
        if (name == null) return
        val buttons = half.querySelectorAll("button")
        val again = (0 until buttons.length).map { buttons.item(it) as HTMLElement }
            .firstOrNull { (it.getAttribute("aria-label") ?: it.textContent) == name }
        (again ?: half.closest(".news-dialog") as? HTMLElement)?.focus()
    }

    /** The left half: the version there is, or the one that is running. */
    private fun drawApp(half: HTMLElement, model: NewsUpdatesBackingViewModel, state: NewsUpdatesBackingViewModel.State) {
        val update = MacUpdater.update
        val version = state.available
        val head = element("div", "news-app-head")
        head.appendChild(element("img", "news-app-icon").also { it.setAttribute("src", "app-icon.png"); it.setAttribute("alt", "") })
        val says = element("div", "news-app-says")
        says.setAttribute("role", "status")
        says.appendChild(element("div", "news-app-name", state.name))
        says.appendChild(element("div", "news-app-under", version?.let(update::under) ?: state.under))
        head.appendChild(says)
        half.appendChild(head)

        if (version != null) {
            val buttons = element("div", "news-app-buttons")
            if (update.step == MacUpdate.Step.DOWNLOADING) {
                val progress = element("div", "news-app-progress")
                progress.appendChild(progressBar(version))
                progress.appendChild(crossButton("Cancel download") { MacUpdater.cancel() })
                buttons.appendChild(progress)
                version.notes?.let { url -> buttons.appendChild(actionButton("What's new") { openExternalUrl(url) }) }
            } else {
                updateButtons(version).forEach { buttons.appendChild(it) }
            }
            half.appendChild(buttons)
        }

        if (state.restorable || UpdateBanner.isHushed) {
            half.appendChild(element("button", "news-restore", "Restore dismissed").also { button ->
                button.addEventListener("click", {
                    UpdateBanner.unhush()
                    model.restoreAll()
                    redrawNewsUpdates()
                })
            })
        }
        val foot = element("div", "news-app-foot")
        foot.appendChild(element("span", "news-checked", model.checkedText(state)).also { it.setAttribute("role", "status") })
        if (state.checkNowAvailable) {
            val check = iconButton(ICON_CHECK, "Check now") {
                UpdateBanner.unhush()
                model.requestCheckNow()
            }
            if (state.checkInProgress) check.classList.add("turns")
            foot.appendChild(check)
        }
        half.appendChild(foot)
    }

    /** The right half. What the website says is text and nothing else: `textContent` never reads it as HTML. */
    private fun drawNews(half: HTMLElement, model: NewsUpdatesBackingViewModel, state: NewsUpdatesBackingViewModel.State) {
        if (state.newsItems.isEmpty()) half.appendChild(element("div", "news-none", "No news right now"))
        for (item in state.newsItems) {
            val row = element("div", "news-item" + if (item.id in leaving) " leaves" else "")
            row.setAttribute("data-news-id", item.id)
            if (item.id in leaving) row.setAttribute("inert", "")
            val inside = element("div", "news-item-in")
            inside.appendChild(crossButton("Dismiss", spoken = "Dismiss: ${item.title}") { leave(item) }.also { it.classList.add("news-dismiss") })
            val date = model.dateText(item)
            val fresh = state.isNew(item)
            if (date != null || fresh) {
                val line = element("div", "news-date")
                if (date != null) line.appendChild(element("span", "", date))
                if (fresh) line.appendChild(element("span", "news-fresh", "New"))
                inside.appendChild(line)
            }
            inside.appendChild(element("h3", "news-title", item.title))
            inside.appendChild(element("div", "news-body", item.body))
            val url = item.url
            if (!url.isNullOrBlank()) {
                val more = element("button", "news-more", "Learn more")
                more.setAttribute("aria-label", "Learn more: ${item.title}")
                more.insertAdjacentHTML("beforeend", ICON_AWAY)
                more.addEventListener("click", { openExternalUrl(url) })
                inside.appendChild(more)
            }
            row.appendChild(inside)
            half.appendChild(row)
        }
    }

    /** It slides away and what is under it moves up, and then it is dismissed. */
    private fun leave(item: NewsItem) {
        val model = newsUpdatesViewModel ?: return
        if (item.id in leaving) return
        if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return model.dismissNews(item.id)
        leaving += item.id
        redraw()
        window.setTimeout({ model.dismissNews(item.id) }, LEAVES_MS)
        // Until it is out of the list, so that it is not seen again in between.
        window.setTimeout({ leaving -= item.id; redraw() }, LEAVES_MS + 400)
    }

    /** As long as `news-leaves` in styles.css. */
    private const val LEAVES_MS = 340

    private const val ICON_CHECK =
        """<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 11a8 8 0 1 0-2.3 6.3"/><path d="M20 4v7h-7"/></svg>"""
    private const val ICON_AWAY =
        """<svg viewBox="0 0 24 24" width="13" height="13" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 17L17 7M9 7h8v8"/></svg>"""
}
