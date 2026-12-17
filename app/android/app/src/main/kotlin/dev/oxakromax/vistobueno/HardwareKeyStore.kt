package dev.oxakromax.vistobueno

import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodChannel
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean

class HardwareKeyException(val code: String) : Exception(code)

/**
 * Clave phSig EC P-256 en Android Keystore, con protección hardware (StrongBox
 * o TEE), autenticación biométrica fuerte por uso y firma mediante
 * BiometricPrompt + CryptoObject.
 */
class HardwareKeyStore(private val activity: FragmentActivity) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val mainExecutor: Executor = ContextCompat.getMainExecutor(activity)

    private fun keyStore(): KeyStore =
        KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    fun status(): Map<String, Any> {
        val store = keyStore()
        val hasKey = store.containsAlias(ALIAS)
        var changed = false
        if (hasKey) {
            val key = try {
                store.getKey(ALIAS, null) as? PrivateKey
            } catch (_: Exception) {
                null
            }
            if (key == null) {
                changed = true
            } else {
                val level = try {
                    securityLevel(key)
                } catch (_: Exception) {
                    KeyProperties.SECURITY_LEVEL_SOFTWARE
                }
                if (!isHardwareLevel(level)) {
                    changed = true
                } else if (isInvalidated(key)) {
                    changed = true
                }
            }
        }
        if (changed) {
            return mapOf("biometric" to "changed", "hasKey" to hasKey)
        }
        val available = BiometricManager.from(activity)
            .canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) ==
            BiometricManager.BIOMETRIC_SUCCESS
        return mapOf(
            "biometric" to if (available) "available" else "unavailable",
            "hasKey" to hasKey,
        )
    }

    fun ensurePhoneKey(): Map<String, Any> {
        val store = keyStore()
        if (store.containsAlias(ALIAS)) {
            val existing = try {
                store.getKey(ALIAS, null) as? PrivateKey
            } catch (_: Exception) {
                null
            }
            if (existing != null) {
                val level = try {
                    securityLevel(existing)
                } catch (_: Exception) {
                    KeyProperties.SECURITY_LEVEL_SOFTWARE
                }
                if (isHardwareLevel(level) && !isInvalidated(existing)) {
                    val spki = store.getCertificate(ALIAS)?.publicKey?.encoded
                    if (spki != null && spki.isNotEmpty()) {
                        return mapOf(
                            "spki" to spki,
                            "level" to levelName(level),
                        )
                    }
                }
            }
            try {
                store.deleteEntry(ALIAS)
            } catch (_: Exception) {
                // Se intenta regenerar de todos modos.
            }
        }

        val canUseStrongBox = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            activity.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
        if (canUseStrongBox) {
            try {
                return generateKey(strongBox = true)
            } catch (_: Exception) {
                deleteKey()
            }
        }
        try {
            return generateKey(strongBox = false)
        } catch (_: Exception) {
            deleteKey()
            throw HardwareKeyException("noHardware")
        }
    }

    fun deletePhoneKey() {
        deleteKey()
    }

    fun deviceName(): String {
        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        return when {
            manufacturer.isEmpty() -> model.ifEmpty { "Celular Android" }
            model.isEmpty() -> manufacturer
            model.startsWith(manufacturer, ignoreCase = true) -> model
            else -> "$manufacturer $model"
        }
    }

    fun signApproval(
        data: ByteArray,
        summary: String,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        val store = keyStore()
        val privateKey = try {
            store.getKey(ALIAS, null) as? PrivateKey
        } catch (_: Exception) {
            null
        } ?: run {
            once.finish(failure("no_key"))
            return
        }
        val level = try {
            securityLevel(privateKey)
        } catch (_: Exception) {
            once.finish(failure("changed"))
            return
        }
        if (!isHardwareLevel(level)) {
            once.finish(failure("changed"))
            return
        }
        val signature = try {
            Signature.getInstance(SIGNATURE_ALGORITHM).apply {
                initSign(privateKey)
            }
        } catch (_: KeyPermanentlyInvalidatedException) {
            once.finish(failure("changed"))
            return
        } catch (_: Exception) {
            once.finish(failure("error"))
            return
        }

        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(
                authResult: BiometricPrompt.AuthenticationResult,
            ) {
                val authorized = authResult.cryptoObject?.signature
                if (authorized == null) {
                    once.finish(failure("error"))
                    return
                }
                try {
                    authorized.update(data)
                    val signed = authorized.sign()
                    if (signed == null || signed.isEmpty()) {
                        once.finish(failure("error"))
                    } else {
                        once.finish(
                            mapOf(
                                "ok" to true,
                                "signature" to signed,
                            ),
                        )
                    }
                } catch (_: KeyPermanentlyInvalidatedException) {
                    once.finish(failure("changed"))
                } catch (_: Exception) {
                    once.finish(failure("error"))
                }
            }

            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                once.finish(failure(mapError(errorCode)))
            }

            override fun onAuthenticationFailed() {
                // El diálogo sigue abierto; no se responde aún.
            }
        }

        val prompt = BiometricPrompt(activity, mainExecutor, callback)
        val summaryLine = summary.replace('\n', ' ').trim()
            .ifEmpty { "Confirma con tu huella" }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle("Aprobar solicitud")
            .setSubtitle(summaryLine)
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            .setNegativeButtonText("Cancelar")
            .build()
        try {
            mainHandler.post {
                try {
                    prompt.authenticate(info, BiometricPrompt.CryptoObject(signature))
                } catch (_: Exception) {
                    once.finish(failure("error"))
                }
            }
        } catch (_: Exception) {
            once.finish(failure("error"))
        }
    }

    private fun generateKey(strongBox: Boolean): Map<String, Any> {
        val generator = KeyPairGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_EC,
            ANDROID_KEYSTORE,
        )
        val builder = KeyGenParameterSpec.Builder(
            ALIAS,
            KeyProperties.PURPOSE_SIGN,
        )
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setUserAuthenticationParameters(
                0,
                KeyProperties.AUTH_BIOMETRIC_STRONG,
            )
        } else {
            @Suppress("DEPRECATION")
            builder.setUserAuthenticationValidityDurationSeconds(-1)
        }
        if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            builder.setIsStrongBoxBacked(true)
        }
        generator.initialize(builder.build())
        val pair = generator.generateKeyPair()
        val privateKey = pair.private as PrivateKey
        val level = try {
            securityLevel(privateKey)
        } catch (_: Exception) {
            KeyProperties.SECURITY_LEVEL_SOFTWARE
        }
        if (!isHardwareLevel(level)) {
            deleteKey()
            throw HardwareKeyException("noHardware")
        }
        return mapOf(
            "spki" to pair.public.encoded,
            "level" to levelName(level),
        )
    }

    private fun deleteKey() {
        try {
            val store = keyStore()
            if (store.containsAlias(ALIAS)) {
                store.deleteEntry(ALIAS)
            }
        } catch (_: Exception) {
            // Nada que borrar.
        }
    }

    private fun securityLevel(privateKey: PrivateKey): Int {
        val keyInfo = KeyFactory.getInstance(
            privateKey.algorithm,
            ANDROID_KEYSTORE,
        ).getKeySpec(privateKey, KeyInfo::class.java) as KeyInfo
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return keyInfo.securityLevel
        }
        @Suppress("DEPRECATION")
        return if (keyInfo.isInsideSecureHardware) {
            KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT
        } else {
            KeyProperties.SECURITY_LEVEL_SOFTWARE
        }
    }

    private fun isHardwareLevel(level: Int): Boolean {
        return level == KeyProperties.SECURITY_LEVEL_STRONGBOX ||
            level == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT
    }

    private fun levelName(level: Int): String {
        return if (level == KeyProperties.SECURITY_LEVEL_STRONGBOX) "strongbox" else "tee"
    }

    private fun isInvalidated(privateKey: PrivateKey): Boolean {
        return try {
            Signature.getInstance(SIGNATURE_ALGORITHM).initSign(privateKey)
            false
        } catch (_: KeyPermanentlyInvalidatedException) {
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun mapError(errorCode: Int): String {
        return when (errorCode) {
            BiometricPrompt.ERROR_NEGATIVE_BUTTON,
            BiometricPrompt.ERROR_USER_CANCELED,
            BiometricPrompt.ERROR_CANCELED -> "cancelled"

            BiometricPrompt.ERROR_LOCKOUT,
            BiometricPrompt.ERROR_LOCKOUT_PERMANENT -> "locked"

            BiometricPrompt.ERROR_NO_BIOMETRICS,
            BiometricPrompt.ERROR_HW_UNAVAILABLE,
            BiometricPrompt.ERROR_HW_NOT_PRESENT,
            BiometricPrompt.ERROR_SECURITY_UPDATE_REQUIRED -> "unavailable"

            else -> "error"
        }
    }

    private fun failure(code: String): Map<String, Any> =
        mapOf("ok" to false, "code" to code)

    private class OnceResult(
        private val delegate: MethodChannel.Result,
    ) {
        private val replied = AtomicBoolean(false)

        fun finish(value: Any?) {
            if (replied.compareAndSet(false, true)) {
                Handler(Looper.getMainLooper()).post {
                    delegate.success(value)
                }
            }
        }
    }

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ALIAS = "vistobueno_phSig_v1"
        private const val SIGNATURE_ALGORITHM = "SHA256withECDSA"
    }
}
