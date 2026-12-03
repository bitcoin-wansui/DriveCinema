package app.drivecinema

import android.content.Context
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import app.drivecinema.ui.AppViewModel
import app.drivecinema.ui.DriveCinemaRoot
import app.drivecinema.ui.DriveCinemaTheme

class MainActivity : ComponentActivity() {
    private val vm: AppViewModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // Google's consent screen for Drive access.
        val consent = registerForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { result -> vm.onConsentResult(result.data) }
        setContent {
            DriveCinemaTheme {
                DriveCinemaRoot(vm) { vm.connect(consent::launch) }
            }
        }
    }
}

object BuildInfo {
    fun versionName(context: Context): String =
        runCatching { context.packageManager.getPackageInfo(context.packageName, 0).versionName }.getOrNull().orEmpty()
}
