/**
 * "News & Updates" screen for the Lunamux Android app.
 *
 * Reached from the always-visible bell icon in the Hosts/Sessions collapsing top
 * bars. At the top is a band with the app's own version: the newest there is, with
 * a button to the store it comes from and one about what is new, or the one that is
 * running. Under it is the news, as one list; an item is dismissed with its cross or
 * a swipe to either side. A bar at the bottom says when it was checked last, checks
 * again, and brings back what was dismissed. The design is Omnivern's, in this app's
 * own top bar.
 *
 * All state and words come from the app-wide
 * [se.soderbjorn.lunamux.android.net.NewsUpdatesController]'s shared view-model.
 *
 * @see se.soderbjorn.lunamux.client.newsupdates.NewsUpdatesBackingViewModel
 * @see HostsScreen
 * @see TreeScreen
 */
package se.soderbjorn.lunamux.android.ui

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.OpenInNew
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeTopAppBar
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import se.soderbjorn.lunamux.android.R
import se.soderbjorn.lunamux.android.net.NewsUpdatesController
import se.soderbjorn.lunamux.client.news.NewsItem
import se.soderbjorn.lunamux.client.newsupdates.NewsUpdatesBackingViewModel

/**
 * Render the "News & Updates" screen. Leaving it marks what was there as seen, which
 * stops the bell from pulsing.
 *
 * @param onBack invoked when the toolbar back arrow is tapped (pops the nav
 *   stack back to the originating Hosts/Sessions screen).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NewsUpdatesScreen(onBack: () -> Unit) {
    val context = LocalContext.current
    val uriHandler = LocalUriHandler.current
    val viewModel = remember { NewsUpdatesController.ensureStarted(context) }
    val state by viewModel.stateFlow.collectAsState()
    // The browser or the store that a link opens may be missing on this device.
    val open: (String) -> Unit = { url -> runCatching { uriHandler.openUri(url) } }

    DisposableEffect(Unit) { onDispose { viewModel.markSeen() } }

    val scrollBehavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

    Scaffold(
        modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
        containerColor = SidebarBackground,
        topBar = {
            LargeTopAppBar(
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(
                            Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = "Back",
                            tint = SidebarTextSecondary,
                        )
                    }
                },
                // Brightest token so the screen heading reads as crisp white on
                // dark themes, matching the web "News & Updates" modal title.
                title = { Text("News & Updates", color = SidebarTextBright) },
                colors = TopAppBarDefaults.largeTopAppBarColors(
                    containerColor = SidebarBackground,
                    scrolledContainerColor = SidebarBackground,
                    titleContentColor = SidebarTextBright,
                ),
                scrollBehavior = scrollBehavior,
            )
        },
        bottomBar = { CheckedBar(viewModel, state) },
    ) { paddingValues ->
        LazyColumn(Modifier.fillMaxSize().padding(paddingValues)) {
            item(key = "version") { VersionBand(state, open) }
            if (state.newsItems.isEmpty()) {
                item(key = "none") {
                    Text(
                        "No news right now",
                        color = SidebarTextSecondary,
                        fontSize = 15.sp,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth().padding(vertical = 36.dp),
                    )
                }
            }
            items(state.newsItems, key = { "news:${it.id}" }) { item ->
                val dismissState = rememberSwipeToDismissBoxState(
                    confirmValueChange = { value ->
                        val away = value != SwipeToDismissBoxValue.Settled
                        if (away) viewModel.dismissNews(item.id)
                        away
                    },
                )
                SwipeToDismissBox(
                    state = dismissState,
                    backgroundContent = {},
                    // What is under it moves up, also when the cross was tapped.
                    modifier = Modifier.animateItem(),
                ) {
                    NewsEntry(
                        item = item,
                        date = viewModel.dateText(item),
                        isNew = state.isNew(item),
                        isFirst = item.id == state.newsItems.first().id,
                        open = open,
                        dismiss = { viewModel.dismissNews(item.id) },
                    )
                }
            }
        }
    }
}

/**
 * The band across the screen with the version there is, or the one that is running.
 *
 * @param state the current screen state.
 * @param open opens a web page or a store.
 */
@Composable
private fun VersionBand(state: NewsUpdatesBackingViewModel.State, open: (String) -> Unit) {
    val version = state.available
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(SidebarSurface)
            .padding(horizontal = 20.dp, vertical = 18.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Image(painterResource(R.drawable.app_mark), contentDescription = null, modifier = Modifier.size(56.dp))
            Column(Modifier.weight(1f).padding(start = 14.dp)) {
                Text(state.name, color = SidebarTextPrimary, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                Text(state.under, color = SidebarTextSecondary, fontSize = 14.sp)
            }
            version?.notes?.let { notes ->
                TextButton(onClick = { open(notes) }, contentPadding = PaddingValues(start = 8.dp)) {
                    Text("What's new", color = SidebarAccent, fontWeight = FontWeight.SemiBold)
                }
            }
        }
        if (version != null) {
            Button(
                onClick = { open(version.url) },
                modifier = Modifier.fillMaxWidth().heightIn(min = 50.dp),
                shape = RoundedCornerShape(12.dp),
                colors = ButtonDefaults.buttonColors(containerColor = SidebarAccent, contentColor = SidebarBackground),
            ) {
                Text(version.updateLabel, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                Icon(
                    Icons.AutoMirrored.Filled.OpenInNew,
                    contentDescription = null,
                    modifier = Modifier.padding(start = 8.dp).size(17.dp),
                )
            }
        }
    }
}

/**
 * The bar at the bottom: when it was checked last, "Check now", and "Restore
 * dismissed" while there is something to restore.
 *
 * @param viewModel the shared news/update view-model.
 * @param state the current screen state.
 */
@Composable
private fun CheckedBar(viewModel: NewsUpdatesBackingViewModel, state: NewsUpdatesBackingViewModel.State) {
    Column(Modifier.background(SidebarBackground).navigationBarsPadding()) {
        HorizontalDivider(color = SidebarBorder)
        Row(
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(start = 20.dp, end = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(viewModel.checkedText(state), color = SidebarTextSecondary, fontSize = 13.sp)
            if (state.checkNowAvailable) {
                IconButton(onClick = { viewModel.requestCheckNow() }, enabled = !state.checkInProgress) {
                    Icon(
                        Icons.Filled.Refresh,
                        contentDescription = "Check now",
                        tint = SidebarTextSecondary,
                        modifier = Modifier.size(18.dp).turning(state.checkInProgress),
                    )
                }
            }
            Spacer(Modifier.weight(1f))
            if (state.restorable) {
                TextButton(onClick = { viewModel.restoreAll() }) {
                    Text("Restore dismissed", color = SidebarTextSecondary, fontSize = 13.sp)
                }
            }
        }
    }
}

/** Turns what it is on, once a second, while [now]. */
@Composable
private fun Modifier.turning(now: Boolean): Modifier {
    if (!now) return this
    val angle by rememberInfiniteTransition(label = "news-check").animateFloat(
        initialValue = 0f,
        targetValue = 360f,
        animationSpec = infiniteRepeatable(tween(durationMillis = 1000, easing = LinearEasing)),
        label = "news-check-angle",
    )
    return graphicsLayer { rotationZ = angle }
}

/**
 * One news item: its date, a "New" mark until the screen has been left once, title,
 * plain-text body, and a "Learn more" link when it has one.
 *
 * @param item the news item to render.
 * @param date its date in words, or `null` when it has none.
 * @param isNew whether it carries the "New" mark.
 * @param isFirst whether it is the topmost, which has no line above it.
 * @param open opens a web page.
 * @param dismiss invoked when its cross is tapped.
 */
@Composable
private fun NewsEntry(
    item: NewsItem,
    date: String?,
    isNew: Boolean,
    isFirst: Boolean,
    open: (String) -> Unit,
    dismiss: () -> Unit,
) {
    val url = item.url?.takeIf { it.isNotBlank() }
    Column(Modifier.fillMaxWidth().background(SidebarBackground).padding(horizontal = 20.dp)) {
        if (!isFirst) HorizontalDivider(color = SidebarBorder)
        Row(Modifier.padding(top = 18.dp, bottom = if (url == null) 18.dp else 8.dp)) {
            Column(Modifier.weight(1f)) {
                if (date != null || isNew) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        if (date != null) Text(date, color = SidebarTextSecondary, fontSize = 13.sp)
                        if (isNew) {
                            Box(Modifier.background(SidebarAccent.copy(alpha = 0.22f), CircleShape).padding(horizontal = 8.dp)) {
                                Text("New", color = SidebarTextPrimary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                            }
                        }
                    }
                }
                Text(
                    item.title,
                    color = SidebarTextPrimary,
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(top = 2.dp, bottom = 4.dp),
                )
                Text(item.body, color = SidebarTextPrimary.copy(alpha = 0.8f), fontSize = 15.sp, lineHeight = 22.sp)
                if (url != null) {
                    TextButton(onClick = { open(url) }, contentPadding = PaddingValues(end = 8.dp)) {
                        Text("Learn more", color = SidebarAccent, fontWeight = FontWeight.SemiBold)
                        Icon(
                            Icons.AutoMirrored.Filled.OpenInNew,
                            contentDescription = null,
                            tint = SidebarAccent,
                            modifier = Modifier.padding(start = 4.dp).size(15.dp),
                        )
                    }
                }
            }
            IconButton(onClick = dismiss, modifier = Modifier.offset(x = 12.dp, y = (-12).dp)) {
                Icon(
                    Icons.Filled.Close,
                    contentDescription = "Dismiss: ${item.title}",
                    tint = SidebarTextSecondary,
                    modifier = Modifier.size(16.dp),
                )
            }
        }
    }
}
