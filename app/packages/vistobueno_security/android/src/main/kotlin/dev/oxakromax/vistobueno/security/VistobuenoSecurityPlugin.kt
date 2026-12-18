package dev.oxakromax.vistobueno.security

import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding

/**
 * Registra el canal nativo de seguridad en todos los motores Flutter, incluido
 * el isolate de fondo de FCM. Las operaciones de biometría solo están
 * disponibles cuando hay una actividad enlazada; las de fondo (almacén,
 * reglas automáticas y phAuto) funcionan sin actividad.
 */
class VistobuenoSecurityPlugin : FlutterPlugin, ActivityAware {
    private var channel: SecurityChannel? = null
    private var activity: FragmentActivity? = null

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        val securityChannel = SecurityChannel(
            flutterPluginBinding.applicationContext,
            flutterPluginBinding.binaryMessenger,
        )
        channel = securityChannel
        securityChannel.register()
        securityChannel.attachActivity(activity)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.unregister()
        channel = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        val fragmentActivity = binding.activity as? FragmentActivity
        activity = fragmentActivity
        channel?.attachActivity(fragmentActivity)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
        channel?.attachActivity(null)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        val fragmentActivity = binding.activity as? FragmentActivity
        activity = fragmentActivity
        channel?.attachActivity(fragmentActivity)
    }

    override fun onDetachedFromActivity() {
        activity = null
        channel?.attachActivity(null)
    }
}
