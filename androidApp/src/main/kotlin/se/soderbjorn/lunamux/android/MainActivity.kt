/**
 * Android activity entry point for the Lunamux app.
 *
 * Defines the Material 3 dark and light color schemes used throughout the app and
 * hosts the single [MainActivity] that bootstraps Jetpack Compose rendering with
 * edge-to-edge display support. The activity delegates all UI to [LunamuxApp].
 *
 * @see se.soderbjorn.lunamux.android.ui.LunamuxApp
 */
package se.soderbjorn.lunamux.android

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import se.soderbjorn.lunamux.PairingPayload
import se.soderbjorn.lunamux.android.ui.LunamuxApp
import se.soderbjorn.lunamux.client.storage.LocalStoreContext

/** Dark Material 3 colour scheme using amber as the primary accent and green as secondary. */
internal val LunamuxDarkColorScheme = darkColorScheme(
    primary = Color(0xFFF4B869),        // Amber accent
    onPrimary = Color(0xFF1C1C1E),
    primaryContainer = Color(0xFF5A4A2A),
    onPrimaryContainer = Color(0xFFF4B869),
    secondary = Color(0xFF65DA82),       // Brand green
    onSecondary = Color(0xFF1C1C1E),
    secondaryContainer = Color(0xFF2A4A30),
    onSecondaryContainer = Color(0xFF65DA82),
    surface = Color(0xFF2C2C2E),
    onSurface = Color(0xFFF5F5F5),
    surfaceVariant = Color(0xFF3A3A3C),
    onSurfaceVariant = Color(0xFF8E8E93),
    background = Color(0xFF1C1C1E),
    onBackground = Color(0xFFF5F5F5),
    error = Color(0xFFFF6961),
    onError = Color(0xFF1C1C1E),
)

/** Light Material 3 colour scheme, mirroring the dark variant with adjusted contrast. */
internal val LunamuxLightColorScheme = lightColorScheme(
    primary = Color(0xFFD4943D),        // Darker amber for light
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFFFF0D6),
    onPrimaryContainer = Color(0xFF5A4A2A),
    secondary = Color(0xFF3DAA55),       // Darker green for light
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFD6F5DD),
    onSecondaryContainer = Color(0xFF2A4A30),
    surface = Color(0xFFFFFFFF),
    onSurface = Color(0xFF1C1C1E),
    surfaceVariant = Color(0xFFECECF1),
    onSurfaceVariant = Color(0xFF6E6E73),
    background = Color(0xFFF5F5F7),
    onBackground = Color(0xFF1C1C1E),
    error = Color(0xFFD32F2F),
    onError = Color(0xFFFFFFFF),
)

/**
 * Single-activity entry point for the Lunamux Android app.
 *
 * Enables edge-to-edge rendering, applies the adaptive dark/light Material 3
 * theme, and sets [LunamuxApp] as the root composable inside a full-screen
 * [Surface].
 */
class MainActivity : ComponentActivity() {
    /** @param savedInstanceState standard Android saved-state bundle (unused). */
    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        // Provide the process-wide application context to the shared LocalStore
        // (the Android `actual` reads it lazily on first file access).
        LocalStoreContext.appContext = applicationContext
        capturePairingUri(intent)
        setContent {
            val colorScheme = if (isSystemInDarkTheme()) LunamuxDarkColorScheme else LunamuxLightColorScheme
            MaterialTheme(colorScheme = colorScheme) {
                Surface(
                    // LunamuxApp keeps clear of the system bars itself, once it knows the theme they stand on.
                    modifier = Modifier.fillMaxSize(),
                    color = MaterialTheme.colorScheme.background,
                ) {
                    LunamuxApp(applicationContext = applicationContext)
                }
            }
        }
    }

    /**
     * Deep-link entry while the app is already running: with
     * `launchMode="singleTask"`, scanning a pairing QR with the system camera
     * routes here instead of relaunching the activity.
     *
     * @param intent the new intent, possibly a `lunamux://pair` VIEW link.
     */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        capturePairingUri(intent)
    }

    /**
     * Post a `lunamux://pair` VIEW link into [PendingPairingUri], where
     * the hosts screen picks it up. Anything else is ignored.
     *
     * @param intent the launching or newly-delivered intent.
     */
    private fun capturePairingUri(intent: Intent?) {
        if (intent?.action != Intent.ACTION_VIEW) return
        // Ignore the original launch intent when Android redelivers it from the
        // Recents screen (or any relaunch of the historical task): re-running a
        // long-since-handled pairing would rewrite the host entry with a spent
        // token and start a connect the user never asked for.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        val uri = intent.dataString ?: return
        if (uri.startsWith(PairingPayload.URI_PREFIX.removeSuffix("?"))) {
            PendingPairingUri.post(uri)
        }
    }
}
