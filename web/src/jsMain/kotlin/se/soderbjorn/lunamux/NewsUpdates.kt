/**
 * "News & Updates" wiring for the Lunamux desktop (Electron) renderer.
 *
 * The macOS desktop build shares the web frontend. This file owns the single
 * shared [NewsUpdatesBackingViewModel] for the desktop, which reads what the
 * website says about versions and news, and [MacUpdater], which installs a new
 * version through the Electron main process. Whatever changes is drawn in three
 * places: the top-bar bell (`tt-topbar-news`, built by
 * `LunamuxToolkitBootstrap.buildNewsTopbarAction`; see [refreshNewsTopbarIcon]),
 * the dialog the bell opens ([NewsDialog]), and the line at the top of the
 * window ([UpdateBanner]).
 *
 * Only the Electron build calls [startNewsUpdatesChecker] (gated on
 * `isElectronClient` in `main.kt`): a plain browser tab always has the newest
 * page and has no bell. Persistence is via the shared [LocalRepository] (the
 * single `local_state.json` blob under the app's `userData`), the same unified
 * store the mobile clients use.
 *
 * @see se.soderbjorn.lunamux.client.newsupdates.NewsUpdatesBackingViewModel
 */
package se.soderbjorn.lunamux

import kotlin.js.Promise
import kotlinx.browser.document
import kotlinx.browser.window
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.await
import kotlinx.coroutines.launch
import se.soderbjorn.lunamux.client.newsupdates.MacUpdate
import se.soderbjorn.lunamux.client.newsupdates.NewsUpdatesBackingViewModel
import se.soderbjorn.lunamux.client.storage.LocalRepository
import se.soderbjorn.lunamux.client.storage.LocalStore
import se.soderbjorn.lunamux.client.storage.SecureStore
import se.soderbjorn.lunamux.client.update.UpdatePlatform

/**
 * The live shared news/update view-model, retained module-side so the top-bar
 * bell's click handler can open [NewsDialog].
 *
 * `null` until [startNewsUpdatesChecker] runs (i.e. on any Electron build,
 * including demo); the bell's click handler is a no-op while it is `null`.
 */
internal var newsUpdatesViewModel: NewsUpdatesBackingViewModel? = null

/**
 * Construct and start the shared desktop news/update checker and the updater, and
 * draw their state whenever it changes.
 *
 * Called once from `main.kt`'s `start()` inside the `isElectronClient` branch,
 * for both real and demo builds. Reads the running build's version code/name from
 * the Electron preload's `electronApi` (as the About dialog does); falls back to
 * `0` so a missing value is offered whatever there is.
 */
@OptIn(DelicateCoroutinesApi::class)
fun startNewsUpdatesChecker() {
    val electronApi = window.asDynamic().electronApi
    val versionName = (electronApi?.appVersionName as? String)?.takeIf { it.isNotBlank() } ?: "0"
    val versionCode = (electronApi?.appVersionCode as? String)?.toLongOrNull() ?: 0L

    val viewModel = NewsUpdatesBackingViewModel(
        repository = LocalRepository(LocalStore(), SecureStore()),
        platformId = UpdatePlatform.MAC,
        currentVersionCode = versionCode,
        currentVersionName = versionName,
        // The Electron main process reads the website, so that it can say who asks.
        siteFile = if (electronApi?.fetchSiteFile == null) null else { file ->
            electronApi.fetchSiteFile(file).unsafeCast<Promise<String?>>().await()
        },
    )
    newsUpdatesViewModel = viewModel
    MacUpdater.start()
    if (electronApi?.onCheckForUpdates != null) {
        electronApi.onCheckForUpdates({
            NewsDialog.open()
            viewModel.requestCheckNow()
        })
    }
    viewModel.start()
    GlobalScope.launch {
        viewModel.stateFlow.collect { state ->
            if (!state.checkInProgress && state.known) MacUpdater.look()
            redrawNewsUpdates()
        }
    }
}

/**
 * Draw the bell, the dialog and the line at the top again. Called when the
 * view-model, [MacUpdater] or [NewsDialog] has changed.
 */
internal fun redrawNewsUpdates() {
    val state = newsUpdatesViewModel?.stateFlow?.value ?: return
    refreshNewsTopbarIcon(state)
    NewsDialog.redraw()
    UpdateBanner.redraw()
}

/**
 * Reflect the current news/update state onto the top-bar bell's appearance.
 *
 * The bell button (`tt-topbar-news`) is always visible and clickable, so News &
 * Updates is reachable at any time. This drives two body-level flags (rather than
 * mutating the toolkit-owned button, so the state survives the toolkit's topbar
 * rerenders). They go together on the Mac: the bell is lit and pulses for a new
 * version, and for news until it has been looked at, and is grey otherwise.
 *
 * @param state the latest news/update state.
 */
internal fun refreshNewsTopbarIcon(state: NewsUpdatesBackingViewModel.State) {
    val body = document.body ?: return
    val lit = state.hasContent || MacUpdater.update.step != MacUpdate.Step.NONE
    for (flag in listOf("data-tt-news", "data-tt-news-pulse")) {
        if (lit) body.setAttribute(flag, "1") else body.removeAttribute(flag)
    }
}
