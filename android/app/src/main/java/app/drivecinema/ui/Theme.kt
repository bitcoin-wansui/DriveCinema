package app.drivecinema.ui

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

/** The same dark canvas and orange accent as the iOS app. */
object CinemaColors {
    val orange = Color(0xFFFF7A12)
    val canvas = Color(0xFF0C0C0F)
    val surface = Color(0xFF1B1B20)
    val raised = Color(0xFF26262C)
    val muted = Color(0xFFAAA8AE)
}

@Composable
fun DriveCinemaTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = darkColorScheme(
            primary = CinemaColors.orange,
            onPrimary = Color.White,
            secondary = CinemaColors.orange,
            background = CinemaColors.canvas,
            onBackground = Color(0xFFF6F5F3),
            surface = CinemaColors.canvas,
            onSurface = Color(0xFFF6F5F3),
            surfaceVariant = CinemaColors.surface,
            onSurfaceVariant = CinemaColors.muted,
            surfaceContainer = CinemaColors.surface,
            surfaceContainerHigh = CinemaColors.raised,
        ),
        content = content,
    )
}
