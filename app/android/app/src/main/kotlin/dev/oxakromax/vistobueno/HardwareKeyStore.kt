package dev.oxakromax.vistobueno

import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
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
import java.security.UnrecoverableKeyException
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec

class HardwareKeyException(val code: String) : Exception(code)

/**
 * Claves de Android Keystore y biometría:
 * - phSig EC P-256 (firma de aprobaciones) con protección hardware, StrongBox o
 *   TEE, autenticación fuerte en cada uso e invalidación al cambiar huellas.
 * - Clave AES-256-GCM propia para credenciales guardadas, no exportable, con
 *   autenticación fuerte reciente (10 s) e invalidación al cambiar huellas.
 */
class HardwareKeyStore(private val activity: FragmentActivity) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val mainExecutor: Executor = ContextCompat.getMainExecutor(activity)

    @Volatile
    private var activeSignature: Signature? = null

    @Volatile
    private var approvalInProgress: Boolean = false

    private fun keyStore(): KeyStore =
        KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    private fun biometricAvailable(): Boolean {
        return BiometricManager.from(activity)
            .canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) ==
            BiometricManager.BIOMETRIC_SUCCESS
    }

    private fun unavailableStatus(): Map<String, Any> = mapOf(
        "biometric" to "unavailable",
        "hasKey" to true,
    )

    private fun changedStatus(hasKey: Boolean): Map<String, Any> = mapOf(
        "biometric" to "changed",
        "hasKey" to hasKey,
    )

    fun status(): Map<String, Any> {
        // Nunca se toca la llave mientras hay una aprobación en curso.
        if (approvalInProgress || activeSignature != null) {
            return mapOf("biometric" to "available", "hasKey" to true)
        }
        val store = try {
            keyStore()
        } catch (_: Exception) {
            return unavailableStatus()
        }
        val hasKey = try {
            store.containsAlias(ALIAS)
        } catch (_: Exception) {
            return unavailableStatus()
        }
        if (!hasKey) {
            return mapOf(
                "biometric" to if (biometricAvailable()) "available" else "unavailable",
                "hasKey" to false,
            )
        }
        val key = try {
            store.getKey(ALIAS, null)
        } catch (_: KeyPermanentlyInvalidatedException) {
            return changedStatus(true)
        } catch (_: UnrecoverableKeyException) {
            return changedStatus(true)
        } catch (_: Exception) {
            return unavailableStatus()
        }
        if (key == null) {
            // El alias desapareció después de una consulta que funcionó.
            return changedStatus(true)
        }
        if (key !is PrivateKey) {
            return unavailableStatus()
        }
        val level = try {
            securityLevel(key)
        } catch (_: KeyPermanentlyInvalidatedException) {
            return changedStatus(true)
        } catch (_: UnrecoverableKeyException) {
            return changedStatus(true)
        } catch (_: Exception) {
            return unavailableStatus()
        }
        if (!isHardwareLevel(level)) {
            return unavailableStatus()
        }
        val invalidated = try {
            Signature.getInstance(SIGNATURE_ALGORITHM).initSign(key)
            false
        } catch (_: KeyPermanentlyInvalidatedException) {
            true
        } catch (_: UnrecoverableKeyException) {
            true
        } catch (_: Exception) {
            return unavailableStatus()
        }
        if (invalidated) {
            return changedStatus(true)
        }
        return mapOf(
            "biometric" to if (biometricAvailable()) "available" else "unavailable",
            "hasKey" to true,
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

        // Sin phSig válido no hay credenciales usables: se estrena clave de credenciales.
        deleteCredentialKey()
        cancelApproval()

        val canUseStrongBox = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            activity.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
        if (canUseStrongBox) {
            try {
                return generateKey(strongBox = true)
            } catch (_: Exception) {
                deleteKey(ALIAS)
            }
        }
        try {
            return generateKey(strongBox = false)
        } catch (_: Exception) {
            deleteKey(ALIAS)
            throw HardwareKeyException("noHardware")
        }
    }

    fun deletePhoneKey() {
        cancelApproval()
        deleteKey(ALIAS)
        deleteCredentialKey()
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

    /**
     * Paso 1 de la aprobación: initSign → BiometricPrompt con
     * CryptoObject(Signature). Deja la firma autorizada en memoria hasta que
     * Dart descifre credenciales, cifre la respuesta y pida completeApproval.
     */
    fun beginApproval(summary: String, result: MethodChannel.Result) {
        val once = OnceResult(result)
        if (approvalInProgress) {
            once.finish(failure("unavailable"))
            return
        }
        activeSignature = null
        val store = try {
            keyStore()
        } catch (_: Exception) {
            once.finish(failure("unavailable"))
            return
        }
        val hasKey = try {
            store.containsAlias(ALIAS)
        } catch (_: Exception) {
            once.finish(failure("unavailable"))
            return
        }
        if (!hasKey) {
            once.finish(failure("no_key"))
            return
        }
        val privateKey = try {
            store.getKey(ALIAS, null)
        } catch (_: KeyPermanentlyInvalidatedException) {
            once.finish(failure("changed"))
            return
        } catch (_: UnrecoverableKeyException) {
            once.finish(failure("changed"))
            return
        } catch (_: Exception) {
            once.finish(failure("unavailable"))
            return
        }
        if (privateKey == null) {
            once.finish(failure("no_key"))
            return
        }
        if (privateKey !is PrivateKey) {
            once.finish(failure("changed"))
            return
        }
        val level = try {
            securityLevel(privateKey)
        } catch (_: KeyPermanentlyInvalidatedException) {
            once.finish(failure("changed"))
            return
        } catch (_: UnrecoverableKeyException) {
            once.finish(failure("changed"))
            return
        } catch (_: Exception) {
            once.finish(failure("unavailable"))
            return
        }
        if (!isHardwareLevel(level)) {
            once.finish(failure("unavailable"))
            return
        }
        val signature = try {
            Signature.getInstance(SIGNATURE_ALGORITHM).apply {
                initSign(privateKey)
            }
        } catch (_: KeyPermanentlyInvalidatedException) {
            once.finish(failure("changed"))
            return
        } catch (_: UnrecoverableKeyException) {
            once.finish(failure("changed"))
            return
        } catch (_: Exception) {
            once.finish(failure("unavailable"))
            return
        }
        approvalInProgress = true

        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(
                authResult: BiometricPrompt.AuthenticationResult,
            ) {
                val authorized = authResult.cryptoObject?.signature
                if (authorized == null) {
                    approvalInProgress = false
                    once.finish(failure("error"))
                    return
                }
                activeSignature = authorized
                once.finish(mapOf("ok" to true))
            }

            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                activeSignature = null
                approvalInProgress = false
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
                    activeSignature = null
                    approvalInProgress = false
                    once.finish(failure("error"))
                }
            }
        } catch (_: Exception) {
            activeSignature = null
            approvalInProgress = false
            once.finish(failure("error"))
        }
    }

    fun completeApproval(data: ByteArray, result: MethodChannel.Result) {
        val once = OnceResult(result)
        val signature = activeSignature
        activeSignature = null
        approvalInProgress = false
        if (signature == null) {
            once.finish(failure("no_auth"))
            return
        }
        try {
            signature.update(data)
            val signed = signature.sign()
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

    fun cancelApproval() {
        activeSignature = null
        approvalInProgress = false
    }

    fun encryptCredential(
        value: ByteArray,
        aad: ByteArray,
        prompt: String,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        runWithCredentialAuth(prompt, once, {
            encryptWithCredentialKey(value, aad, createIfMissing = true)
        }, { cipherText ->
            once.success(cipherText)
        })
    }

    fun decryptCredential(
        ciphertext: String,
        aad: ByteArray,
        prompt: String,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        runWithCredentialAuth(prompt, once, {
            decryptWithCredentialKey(ciphertext, aad)
        }, { clear ->
            once.success(clear)
        })
    }

    fun reencryptCredential(
        ciphertext: String,
        oldAad: ByteArray,
        newAad: ByteArray,
        prompt: String,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        runWithCredentialAuth(prompt, once, {
            val clear = decryptWithCredentialKey(ciphertext, oldAad)
            try {
                encryptWithCredentialKey(clear, newAad, createIfMissing = false)
            } finally {
                clear.fill(0)
            }
        }, { newCipherText ->
            once.success(newCipherText)
        })
    }

    private fun <T> runWithCredentialAuth(
        prompt: String,
        once: OnceResult,
        operation: () -> T,
        onSuccess: (T) -> Unit,
    ) {
        try {
            onSuccess(operation())
            return
        } catch (_: UserNotAuthenticatedException) {
            // La clave de credenciales no tiene una huella reciente: segunda huella.
        } catch (error: HardwareKeyException) {
            once.error(error.code)
            return
        } catch (_: KeyPermanentlyInvalidatedException) {
            once.error("changed")
            return
        } catch (_: UnrecoverableKeyException) {
            once.error("changed")
            return
        } catch (_: Exception) {
            once.error("error")
            return
        }
        promptCredentialAuth(prompt, once) {
            try {
                onSuccess(operation())
            } catch (error: HardwareKeyException) {
                once.error(error.code)
            } catch (_: KeyPermanentlyInvalidatedException) {
                once.error("changed")
            } catch (_: UnrecoverableKeyException) {
                once.error("changed")
            } catch (_: UserNotAuthenticatedException) {
                once.error("unavailable")
            } catch (_: Exception) {
                once.error("error")
            }
        }
    }

    private fun promptCredentialAuth(
        prompt: String,
        once: OnceResult,
        onAuthenticated: () -> Unit,
    ) {
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(
                authResult: BiometricPrompt.AuthenticationResult,
            ) {
                onAuthenticated()
            }

            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                once.error(mapError(errorCode))
            }

            override fun onAuthenticationFailed() {
                // El diálogo sigue abierto.
            }
        }
        val biometricPrompt = BiometricPrompt(activity, mainExecutor, callback)
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(prompt.ifBlank { "Credencial guardada" })
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            .setNegativeButtonText("Cancelar")
            .build()
        mainHandler.post {
            try {
                biometricPrompt.authenticate(info)
            } catch (_: Exception) {
                once.error("error")
            }
        }
    }

    private fun encryptWithCredentialKey(
        value: ByteArray,
        aad: ByteArray,
        createIfMissing: Boolean,
    ): String {
        val cipher = Cipher.getInstance(AES_TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, credentialKey(createIfMissing))
        cipher.updateAAD(aad)
        val iv = cipher.iv
        val cipherText = cipher.doFinal(value)
        return Base64.encodeToString(iv, Base64.NO_WRAP) +
            "." +
            Base64.encodeToString(cipherText, Base64.NO_WRAP)
    }

    private fun decryptWithCredentialKey(ciphertext: String, aad: ByteArray): ByteArray {
        val parts = ciphertext.split(".")
        if (parts.size != 2) {
            throw IllegalArgumentException("bad cipher")
        }
        val iv = Base64.decode(parts[0], Base64.NO_WRAP)
        val encrypted = Base64.decode(parts[1], Base64.NO_WRAP)
        if (iv.size != 12 || encrypted.isEmpty()) {
            throw IllegalArgumentException("bad cipher")
        }
        val cipher = Cipher.getInstance(AES_TRANSFORMATION)
        cipher.init(
            Cipher.DECRYPT_MODE,
            credentialKey(createIfMissing = false),
            GCMParameterSpec(128, iv),
        )
        cipher.updateAAD(aad)
        return cipher.doFinal(encrypted)
    }

    private fun credentialKey(createIfMissing: Boolean): SecretKey {
        val store = try {
            keyStore()
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        val existing = try {
            store.getKey(CREDENTIAL_ALIAS, null)
        } catch (_: KeyPermanentlyInvalidatedException) {
            throw HardwareKeyException("changed")
        } catch (_: UnrecoverableKeyException) {
            throw HardwareKeyException("changed")
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (existing is SecretKey) {
            val level = try {
                secretKeySecurityLevel(existing)
            } catch (_: KeyPermanentlyInvalidatedException) {
                throw HardwareKeyException("changed")
            } catch (_: UnrecoverableKeyException) {
                throw HardwareKeyException("changed")
            } catch (_: Exception) {
                throw HardwareKeyException("unavailable")
            }
            if (!isHardwareLevel(level)) {
                deleteCredentialKey()
                throw HardwareKeyException(if (createIfMissing) "noHardware" else "changed")
            }
            return existing
        }
        if (!createIfMissing) {
            throw HardwareKeyException("changed")
        }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE,
        )
        val builder = KeyGenParameterSpec.Builder(
            CREDENTIAL_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
            .setRandomizedEncryptionRequired(true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setUserAuthenticationParameters(
                10,
                KeyProperties.AUTH_BIOMETRIC_STRONG,
            )
        } else {
            @Suppress("DEPRECATION")
            builder.setUserAuthenticationValidityDurationSeconds(10)
        }
        generator.init(builder.build())
        val generated = generator.generateKey()
        val level = try {
            secretKeySecurityLevel(generated)
        } catch (_: Exception) {
            KeyProperties.SECURITY_LEVEL_SOFTWARE
        }
        if (!isHardwareLevel(level)) {
            deleteCredentialKey()
            throw HardwareKeyException("noHardware")
        }
        return generated
    }

    private fun secretKeySecurityLevel(key: SecretKey): Int {
        val factory = SecretKeyFactory.getInstance(
            key.algorithm,
            ANDROID_KEYSTORE,
        )
        val keyInfo = factory.getKeySpec(key, KeyInfo::class.java) as KeyInfo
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

    private fun deleteCredentialKey() {
        deleteKey(CREDENTIAL_ALIAS)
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
            deleteKey(ALIAS)
            throw HardwareKeyException("noHardware")
        }
        return mapOf(
            "spki" to pair.public.encoded,
            "level" to levelName(level),
        )
    }

    private fun deleteKey(alias: String) {
        try {
            val store = keyStore()
            if (store.containsAlias(alias)) {
                store.deleteEntry(alias)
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

        fun success(value: Any?) = finish(value)

        fun error(code: String) {
            if (replied.compareAndSet(false, true)) {
                Handler(Looper.getMainLooper()).post {
                    delegate.error(code, null, null)
                }
            }
        }
    }

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ALIAS = "vistobueno_phSig_v1"
        private const val CREDENTIAL_ALIAS = "vistobueno_credentials_v1"
        private const val SIGNATURE_ALGORITHM = "SHA256withECDSA"
        private const val AES_TRANSFORMATION = "AES/GCM/NoPadding"
    }
}
