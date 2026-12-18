package dev.oxakromax.vistobueno.security

import android.app.NotificationManager
import android.content.Context
import android.os.Build
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class SecurityChannel(
    context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val secureStore = SecureStore(context)
    private val hardware = HardwareKeyStore(context)
    private val channel = MethodChannel(messenger, CHANNEL)
    private val appContext = context.applicationContext

    fun attachActivity(activity: FragmentActivity?) {
        hardware.attachActivity(activity)
    }

    private fun canUseFullScreenIntent(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            return true
        }
        val manager = appContext.getSystemService(NotificationManager::class.java)
        return manager?.canUseFullScreenIntent() ?: true
    }

    fun register() {
        channel.setMethodCallHandler(this)
    }

    fun unregister() {
        hardware.cancelApproval()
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

            "canUseFullScreenIntent" -> {
                result.success(canUseFullScreenIntent())
            }

            "ensurePhoneKey" -> {
                val createIfMissing = call.argument<Boolean>("createIfMissing") ?: false
                try {
                    result.success(hardware.ensurePhoneKey(createIfMissing))
                } catch (error: HardwareKeyException) {
                    result.error(error.code, null, null)
                } catch (_: Exception) {
                    result.error("unavailable", null, null)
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

            "confirmBiometric" -> {
                val prompt = call.argument<String>("prompt") ?: ""
                hardware.confirmBiometric(prompt, result)
            }

            "getAutoKeySpki" -> {
                val mailbox = call.argument<String>("mailbox")
                if (mailbox == null || mailbox.isEmpty()) {
                    result.error("error", null, null)
                } else {
                    try {
                        result.success(hardware.getAutoKeySpki(mailbox))
                    } catch (error: HardwareKeyException) {
                        result.error(error.code, null, null)
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                }
            }

            "ensureAutoKey" -> {
                val mailbox = call.argument<String>("mailbox")
                if (mailbox == null || mailbox.isEmpty()) {
                    result.error("error", null, null)
                } else {
                    try {
                        result.success(hardware.ensureAutoKey(mailbox))
                    } catch (error: HardwareKeyException) {
                        result.error(error.code, null, null)
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                }
            }

            "deleteAutoKey" -> {
                val mailbox = call.argument<String>("mailbox")
                if (mailbox == null || mailbox.isEmpty()) {
                    result.error("error", null, null)
                } else {
                    try {
                        hardware.deleteAutoKey(mailbox)
                        result.success(null)
                    } catch (error: HardwareKeyException) {
                        result.error(error.code, null, null)
                    } catch (_: Exception) {
                        result.error("keyDeleteFailed", null, null)
                    }
                }
            }

            "signWithAutoKey" -> {
                val mailbox = call.argument<String>("mailbox")
                val data = call.argument<ByteArray>("data")
                if (mailbox == null || mailbox.isEmpty() || data == null) {
                    result.error("error", null, null)
                } else {
                    try {
                        result.success(hardware.signWithAutoKey(mailbox, data))
                    } catch (error: HardwareKeyException) {
                        result.error(error.code, null, null)
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                }
            }

            "beginApproval" -> {
                val title = call.argument<String>("title")
                val subtitle = call.argument<String>("subtitle")
                val description = call.argument<String>("description")
                if (title == null || subtitle == null || description == null) {
                    result.success(mapOf("ok" to false, "code" to "error"))
                } else {
                    hardware.beginApproval(title, subtitle, description, result)
                }
            }

            "completeApproval" -> {
                val data = call.argument<ByteArray>("data")
                if (data == null) {
                    result.success(mapOf("ok" to false, "code" to "error"))
                } else {
                    hardware.completeApproval(data, result)
                }
            }

            "cancelApproval" -> {
                hardware.cancelApproval()
                result.success(null)
            }

            "encryptCredential" -> {
                val value = call.argument<ByteArray>("value")
                val aad = call.argument<ByteArray>("aad")
                val prompt = call.argument<String>("prompt") ?: ""
                val createIfMissing = call.argument<Boolean>("createIfMissing") ?: false
                if (value == null || aad == null) {
                    result.error("error", null, null)
                } else {
                    hardware.encryptCredential(value, aad, prompt, createIfMissing, result)
                }
            }

            "decryptCredential" -> {
                val ciphertext = call.argument<String>("ciphertext")
                val aad = call.argument<ByteArray>("aad")
                val prompt = call.argument<String>("prompt") ?: ""
                if (ciphertext == null || aad == null) {
                    result.error("error", null, null)
                } else {
                    hardware.decryptCredential(ciphertext, aad, prompt, result)
                }
            }

            "reencryptCredential" -> {
                val ciphertext = call.argument<String>("ciphertext")
                val oldAad = call.argument<ByteArray>("oldAad")
                val newAad = call.argument<ByteArray>("newAad")
                val prompt = call.argument<String>("prompt") ?: ""
                if (ciphertext == null || oldAad == null || newAad == null) {
                    result.error("error", null, null)
                } else {
                    hardware.reencryptCredential(
                        ciphertext,
                        oldAad,
                        newAad,
                        prompt,
                        result,
                    )
                }
            }

            "encryptAutoRule" -> {
                val value = call.argument<ByteArray>("value")
                val aad = call.argument<ByteArray>("aad")
                if (value == null || aad == null) {
                    result.error("error", null, null)
                } else {
                    hardware.encryptAutoRule(value, aad, result)
                }
            }

            "decryptAutoRule" -> {
                val ciphertext = call.argument<String>("ciphertext")
                val aad = call.argument<ByteArray>("aad")
                if (ciphertext == null || aad == null) {
                    result.error("error", null, null)
                } else {
                    hardware.decryptAutoRule(ciphertext, aad, result)
                }
            }

            "reencryptAutoRule" -> {
                val ciphertext = call.argument<String>("ciphertext")
                val oldAad = call.argument<ByteArray>("oldAad")
                val newAad = call.argument<ByteArray>("newAad")
                if (ciphertext == null || oldAad == null || newAad == null) {
                    result.error("error", null, null)
                } else {
                    hardware.reencryptAutoRule(ciphertext, oldAad, newAad, result)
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
                } catch (_: SecureStorePermanentException) {
                    result.error("secureStorePermanent", null, null)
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
