package dev.oxakromax.vistobueno

import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class SecurityChannel(
    activity: FragmentActivity,
    flutterEngine: FlutterEngine,
) : MethodChannel.MethodCallHandler {
    private val secureStore = SecureStore(activity)
    private val hardware = HardwareKeyStore(activity)
    private val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)

    fun register() {
        channel.setMethodCallHandler(this)
    }

    fun unregister() {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "securityStatus" -> {
                try {
                    result.success(hardware.status())
                } catch (_: Exception) {
                    result.error("unavailable", null, null)
                }
            }

            "ensurePhoneKey" -> {
                try {
                    result.success(hardware.ensurePhoneKey())
                } catch (error: HardwareKeyException) {
                    result.error(error.code, null, null)
                } catch (_: Exception) {
                    result.error("noHardware", null, null)
                }
            }

            "deletePhoneKey" -> {
                try {
                    hardware.deletePhoneKey()
                    result.success(null)
                } catch (_: Exception) {
                    result.error("keyDeleteFailed", null, null)
                }
            }

            "signApproval" -> {
                val data = call.argument<ByteArray>("data")
                val summary = call.argument<String>("summary")
                if (data == null || summary == null) {
                    result.success(mapOf("ok" to false, "code" to "error"))
                } else {
                    hardware.signApproval(data, summary, result)
                }
            }

            "deviceName" -> result.success(hardware.deviceName())

            "secureRead" -> {
                val key = call.argument<String>("key")
                if (key == null) {
                    result.error("secureStore", null, null)
                    return
                }
                try {
                    result.success(secureStore.read(key))
                } catch (_: Exception) {
                    result.error("secureStore", null, null)
                }
            }

            "secureWrite" -> {
                val key = call.argument<String>("key")
                val value = call.argument<String>("value")
                if (key == null || value == null) {
                    result.error("secureStore", null, null)
                    return
                }
                try {
                    secureStore.write(key, value)
                    result.success(null)
                } catch (_: Exception) {
                    result.error("secureStore", null, null)
                }
            }

            "secureDelete" -> {
                val key = call.argument<String>("key")
                if (key == null) {
                    result.error("secureStore", null, null)
                    return
                }
                try {
                    secureStore.delete(key)
                    result.success(null)
                } catch (_: Exception) {
                    result.error("secureStore", null, null)
                }
            }

            else -> result.notImplemented()
        }
    }

    companion object {
        private const val CHANNEL = "dev.oxakromax.vistobueno/security"
    }
}
