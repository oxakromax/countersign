package dev.slimes.countersign

import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterFragmentActivity() {
    private var updateChannel: UpdateChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE,
        )
        window.setHideOverlayWindows(true)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // El canal de seguridad lo registra el plugin local countersign_security
        // mediante GeneratedPluginRegistrant, también en el motor de fondo.
        // El canal de actualizaciones solo existe aquí, nunca en el isolate de fondo.
        updateChannel?.unregister()
        updateChannel = UpdateChannel(this, flutterEngine.dartExecutor.binaryMessenger).also { it.register() }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        updateChannel?.unregister()
        updateChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
