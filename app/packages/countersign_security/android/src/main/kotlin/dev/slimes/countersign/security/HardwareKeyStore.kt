package dev.slimes.countersign.security

import android.content.Context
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
import java.security.MessageDigest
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
 * - phAuto EC P-256 por emparejamiento, sin biometría, para responder con
 *   ES256A mientras haya reglas automáticas vigentes.
 * - Clave AES-256-GCM propia para credenciales guardadas, no exportable, con
 *   autenticación fuerte reciente (10 s) e invalidación al cambiar huellas.
 * - Clave AES-256-GCM propia para las copias de reglas automáticas, sin
 *   autenticación, ligadas al AAD de cada credencial.
 */
class HardwareKeyStore(private val context: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val mainExecutor: Executor = ContextCompat.getMainExecutor(context)

    @Volatile
    private var activity: FragmentActivity? = null

    @Volatile
    private var activeSignature: Signature? = null

    @Volatile
    private var approvalInProgress: Boolean = false

    private var activePrompt: BiometricPrompt? = null

    fun attachActivity(value: FragmentActivity?) {
        activity = value
        if (value == null) {
            cancelApproval()
        }
    }

    private fun keyStore(): KeyStore =
        KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    private fun isPermanentlyInvalidated(error: Throwable): Boolean {
        var current: Throwable? = error
        val seen = HashSet<Throwable>()
        while (current != null && seen.add(current)) {
            if (current is KeyPermanentlyInvalidatedException) {
                return true
            }
            current = current.cause
        }
        return false
    }

    private fun stateSaved(): Boolean =
        activity?.supportFragmentManager?.isStateSaved ?: false

    private fun biometricAvailable(): Boolean {
        return BiometricManager.from(context)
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
        } catch (error: Exception) {
            return if (isPermanentlyInvalidated(error)) changedStatus(true) else unavailableStatus()
        }
        if (key == null || key !is PrivateKey) {
            return unavailableStatus()
        }
        val level = try {
            securityLevel(key)
        } catch (error: Exception) {
            return if (isPermanentlyInvalidated(error)) changedStatus(true) else unavailableStatus()
        }
        if (!isHardwareLevel(level)) {
            return unavailableStatus()
        }
        try {
            Signature.getInstance(SIGNATURE_ALGORITHM).initSign(key)
        } catch (error: Exception) {
            if (isPermanentlyInvalidated(error)) {
                return changedStatus(true)
            }
            return unavailableStatus()
        }
        return mapOf(
            "biometric" to if (biometricAvailable()) "available" else "unavailable",
            "hasKey" to true,
        )
    }

    /**
     * Con [createIfMissing] en false nunca crea una llave: si hay emparejamientos
     * y Android dice que no existe, puede ser un error pasajero, y crearla
     * reemplazaría la que esos emparejamientos usan.
     */
    fun ensurePhoneKey(createIfMissing: Boolean): Map<String, Any> {
        val store = try {
            keyStore()
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        val hasExisting = try {
            store.containsAlias(ALIAS)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (hasExisting) {
            val existing = try {
                store.getKey(ALIAS, null)
            } catch (error: Exception) {
                throw HardwareKeyException(
                    if (isPermanentlyInvalidated(error)) "changed" else "unavailable",
                )
            }
            if (existing == null || existing !is PrivateKey) {
                throw HardwareKeyException("unavailable")
            }
            val level = try {
                securityLevel(existing)
            } catch (error: Exception) {
                throw HardwareKeyException(
                    if (isPermanentlyInvalidated(error)) "changed" else "unavailable",
                )
            }
            if (!isHardwareLevel(level)) {
                throw HardwareKeyException("noHardware")
            }
            try {
                Signature.getInstance(SIGNATURE_ALGORITHM).initSign(existing)
            } catch (error: Exception) {
                throw HardwareKeyException(
                    if (isPermanentlyInvalidated(error)) "changed" else "unavailable",
                )
            }
            val spki = try {
                store.getCertificate(ALIAS)?.publicKey?.encoded
            } catch (_: Exception) {
                null
            }
            if (spki == null || spki.isEmpty()) {
                throw HardwareKeyException("unavailable")
            }
            return mapOf(
                "spki" to spki,
                "level" to levelName(level),
            )
        }
        if (!createIfMissing) {
            throw HardwareKeyException("unavailable")
        }

        val canUseStrongBox = context.packageManager.hasSystemFeature(
            PackageManager.FEATURE_STRONGBOX_KEYSTORE,
        )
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
        val phoneDeleted = deleteKey(ALIAS)
        val credentialDeleted = deleteKey(CREDENTIAL_ALIAS)
        val autoRuleDeleted = deleteKey(AUTO_RULE_ALIAS)
        val autoKeysDeleted = deleteAllAutoKeys()
        if (!phoneDeleted || !credentialDeleted || !autoRuleDeleted || !autoKeysDeleted) {
            throw HardwareKeyException("keyDeleteFailed")
        }
    }

    // ------------------------------------------------------------------
    // phAuto: ECDSA P-256 sin biometría, una por emparejamiento.
    // ------------------------------------------------------------------

    private fun autoKeyAlias(mailbox: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(mailbox.toByteArray(Charsets.UTF_8))
        val encoded = Base64.encodeToString(
            digest,
            Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING,
        )
        return AUTO_KEY_PREFIX + encoded
    }

    fun getAutoKeySpki(mailbox: String): ByteArray? {
        val alias = autoKeyAlias(mailbox)
        val store = try {
            keyStore()
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        val exists = try {
            store.containsAlias(alias)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (!exists) {
            return null
        }
        val key = try {
            store.getKey(alias, null)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (key == null || key !is PrivateKey) {
            throw HardwareKeyException("unavailable")
        }
        val level = try {
            securityLevel(key)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (!isHardwareLevel(level)) {
            throw HardwareKeyException("noHardware")
        }
        val spki = try {
            store.getCertificate(alias)?.publicKey?.encoded
        } catch (_: Exception) {
            null
        }
        if (spki == null || spki.isEmpty()) {
            throw HardwareKeyException("unavailable")
        }
        return spki
    }

    fun ensureAutoKey(mailbox: String): ByteArray {
        val existing = getAutoKeySpki(mailbox)
        if (existing != null) {
            return existing
        }
        val alias = autoKeyAlias(mailbox)
        val canUseStrongBox = context.packageManager.hasSystemFeature(
            PackageManager.FEATURE_STRONGBOX_KEYSTORE,
        )
        if (canUseStrongBox) {
            try {
                return generateAutoKey(alias, strongBox = true)
            } catch (_: Exception) {
                deleteKey(alias)
            }
        }
        try {
            return generateAutoKey(alias, strongBox = false)
        } catch (error: HardwareKeyException) {
            deleteKey(alias)
            throw error
        } catch (_: Exception) {
            deleteKey(alias)
            throw HardwareKeyException("noHardware")
        }
    }

    private fun generateAutoKey(alias: String, strongBox: Boolean): ByteArray {
        val generator = KeyPairGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_EC,
            ANDROID_KEYSTORE,
        )
        val builder = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_SIGN,
        )
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(false)
        if (strongBox) {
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
            deleteKey(alias)
            throw HardwareKeyException("noHardware")
        }
        return pair.public.encoded
    }

    fun deleteAutoKey(mailbox: String) {
        if (!deleteKey(autoKeyAlias(mailbox))) {
            throw HardwareKeyException("keyDeleteFailed")
        }
    }

    fun signWithAutoKey(mailbox: String, data: ByteArray): ByteArray {
        val alias = autoKeyAlias(mailbox)
        val store = try {
            keyStore()
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        val exists = try {
            store.containsAlias(alias)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (!exists) {
            throw HardwareKeyException("unavailable")
        }
        val key = try {
            store.getKey(alias, null)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (key == null || key !is PrivateKey) {
            throw HardwareKeyException("unavailable")
        }
        return try {
            val signature = Signature.getInstance(SIGNATURE_ALGORITHM)
            signature.initSign(key)
            signature.update(data)
            val signed = signature.sign()
            if (signed == null || signed.isEmpty()) {
                throw HardwareKeyException("error")
            }
            signed
        } catch (error: HardwareKeyException) {
            throw error
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
    }

    private fun deleteAllAutoKeys(): Boolean {
        return try {
            val store = keyStore()
            val aliases = store.aliases().toList()
                .filter { it.startsWith(AUTO_KEY_PREFIX) }
            var ok = true
            for (alias in aliases) {
                if (!deleteKey(alias)) {
                    ok = false
                }
            }
            ok && !store.aliases().toList().any { it.startsWith(AUTO_KEY_PREFIX) }
        } catch (_: Exception) {
            false
        }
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
    fun beginApproval(
        title: String,
        subtitle: String,
        description: String,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        val currentActivity = activity
        if (currentActivity == null || stateSaved()) {
            activeSignature = null
            approvalInProgress = false
            once.finish(failure(if (currentActivity == null) "unavailable" else "cancelled"))
            return
        }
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
            once.finish(failure("unavailable"))
            return
        }
        val privateKey = try {
            store.getKey(ALIAS, null)
        } catch (error: Exception) {
            once.finish(
                failure(if (isPermanentlyInvalidated(error)) "changed" else "unavailable"),
            )
            return
        }
        if (privateKey == null) {
            once.finish(failure("unavailable"))
            return
        }
        if (privateKey !is PrivateKey) {
            once.finish(failure("unavailable"))
            return
        }
        val level = try {
            securityLevel(privateKey)
        } catch (error: Exception) {
            once.finish(
                failure(if (isPermanentlyInvalidated(error)) "changed" else "unavailable"),
            )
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
        } catch (error: Exception) {
            once.finish(
                failure(if (isPermanentlyInvalidated(error)) "changed" else "unavailable"),
            )
            return
        }
        approvalInProgress = true

        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(
                authResult: BiometricPrompt.AuthenticationResult,
            ) {
                activePrompt = null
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
                activePrompt = null
                activeSignature = null
                approvalInProgress = false
                once.finish(failure(mapError(errorCode)))
            }

            override fun onAuthenticationFailed() {
                // El diálogo sigue abierto; no se responde aún.
            }
        }

        val prompt = BiometricPrompt(currentActivity, mainExecutor, callback)
        val infoBuilder = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title.ifBlank { "Countersign" })
            .setSubtitle(subtitle.ifBlank { "—" })
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            .setNegativeButtonText(currentActivity.getString(android.R.string.cancel))
        if (description.isNotBlank()) {
            infoBuilder.setDescription(description)
        }
        val info = infoBuilder.build()
        try {
            mainHandler.post {
                if (stateSaved() || activity !== currentActivity) {
                    activePrompt = null
                    activeSignature = null
                    approvalInProgress = false
                    once.finish(failure("cancelled"))
                    return@post
                }
                try {
                    activePrompt = prompt
                    prompt.authenticate(info, BiometricPrompt.CryptoObject(signature))
                } catch (_: Exception) {
                    activePrompt = null
                    activeSignature = null
                    approvalInProgress = false
                    once.finish(failure(if (stateSaved()) "cancelled" else "error"))
                }
            }
        } catch (_: Exception) {
            activePrompt = null
            activeSignature = null
            approvalInProgress = false
            once.finish(failure(if (stateSaved()) "cancelled" else "error"))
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
        } catch (error: Exception) {
            if (isPermanentlyInvalidated(error)) {
                once.finish(failure("changed"))
            } else {
                once.finish(failure("unavailable"))
            }
        }
    }

    fun cancelApproval() {
        val prompt = activePrompt
        activePrompt = null
        activeSignature = null
        approvalInProgress = false
        if (prompt != null) {
            mainHandler.post {
                try {
                    prompt.cancelAuthentication()
                } catch (_: Exception) {
                    // El diálogo ya no estaba activo.
                }
            }
        }
    }

    /**
     * Confirmación biométrica explícita para activar una regla automática.
     * No usa CryptoObject: la autenticación reciente habilita la clave de
     * credenciales durante 10 s para descifrarla una sola vez.
     */
    fun confirmBiometric(prompt: String, result: MethodChannel.Result) {
        val once = OnceResult(result)
        val currentActivity = activity
        if (currentActivity == null) {
            once.finish(failure("unavailable"))
            return
        }
        if (stateSaved()) {
            once.finish(failure("cancelled"))
            return
        }
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(
                authResult: BiometricPrompt.AuthenticationResult,
            ) {
                once.finish(mapOf("ok" to true))
            }

            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                once.finish(failure(mapError(errorCode)))
            }

            override fun onAuthenticationFailed() {
                // El diálogo sigue abierto.
            }
        }
        val biometricPrompt = BiometricPrompt(currentActivity, mainExecutor, callback)
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(prompt.ifBlank { "Countersign" })
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            .setNegativeButtonText(currentActivity.getString(android.R.string.cancel))
            .build()
        mainHandler.post {
            if (stateSaved() || activity !== currentActivity) {
                once.finish(failure("cancelled"))
                return@post
            }
            try {
                biometricPrompt.authenticate(info)
            } catch (_: Exception) {
                once.finish(failure(if (stateSaved()) "cancelled" else "error"))
            }
        }
    }

    fun encryptCredential(
        value: ByteArray,
        aad: ByteArray,
        prompt: String,
        createIfMissing: Boolean,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        runWithCredentialAuth(prompt, once, {
            encryptWithCredentialKey(value, aad, createIfMissing)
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

    fun encryptAutoRule(value: ByteArray, aad: ByteArray, result: MethodChannel.Result) {
        val once = OnceResult(result)
        try {
            once.success(encryptWithAesKey(autoRuleKey(createIfMissing = true), value, aad))
        } catch (error: HardwareKeyException) {
            once.error(error.code)
        } catch (_: Exception) {
            once.error("error")
        }
    }

    fun decryptAutoRule(ciphertext: String, aad: ByteArray, result: MethodChannel.Result) {
        val once = OnceResult(result)
        try {
            once.success(decryptWithAesKey(autoRuleKey(createIfMissing = false), ciphertext, aad))
        } catch (error: HardwareKeyException) {
            once.error(error.code)
        } catch (_: Exception) {
            once.error("error")
        }
    }

    fun reencryptAutoRule(
        ciphertext: String,
        oldAad: ByteArray,
        newAad: ByteArray,
        result: MethodChannel.Result,
    ) {
        val once = OnceResult(result)
        val clear = try {
            decryptWithAesKey(autoRuleKey(createIfMissing = false), ciphertext, oldAad)
        } catch (error: HardwareKeyException) {
            once.error(error.code)
            return
        } catch (_: Exception) {
            once.error("error")
            return
        }
        try {
            try {
                once.success(
                    encryptWithAesKey(autoRuleKey(createIfMissing = false), clear, newAad),
                )
            } catch (error: HardwareKeyException) {
                once.error(error.code)
            } catch (_: Exception) {
                once.error("error")
            }
        } finally {
            clear.fill(0)
        }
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
        } catch (error: Exception) {
            if (isPermanentlyInvalidated(error)) {
                once.error("changed")
            } else if (error is UnrecoverableKeyException) {
                once.error("unavailable")
            } else {
                once.error("error")
            }
            return
        }
        promptCredentialAuth(prompt, once) {
            try {
                onSuccess(operation())
            } catch (error: HardwareKeyException) {
                once.error(error.code)
            } catch (error: Exception) {
                if (isPermanentlyInvalidated(error)) {
                    once.error("changed")
                } else if (error is UserNotAuthenticatedException ||
                    error is UnrecoverableKeyException
                ) {
                    once.error("unavailable")
                } else {
                    once.error("error")
                }
            }
        }
    }

    private fun promptCredentialAuth(
        prompt: String,
        once: OnceResult,
        onAuthenticated: () -> Unit,
    ) {
        val currentActivity = activity
        if (currentActivity == null || stateSaved()) {
            once.error(if (currentActivity == null) "unavailable" else "cancelled")
            return
        }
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
        val biometricPrompt = BiometricPrompt(currentActivity, mainExecutor, callback)
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(prompt.ifBlank { "Countersign" })
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            .setNegativeButtonText(currentActivity.getString(android.R.string.cancel))
            .build()
        mainHandler.post {
            if (stateSaved() || activity !== currentActivity) {
                once.error("cancelled")
                return@post
            }
            try {
                biometricPrompt.authenticate(info)
            } catch (_: Exception) {
                once.error(if (stateSaved()) "cancelled" else "error")
            }
        }
    }

    private fun encryptWithCredentialKey(
        value: ByteArray,
        aad: ByteArray,
        createIfMissing: Boolean,
    ): String = encryptWithAesKey(credentialKey(createIfMissing), value, aad)

    private fun decryptWithCredentialKey(ciphertext: String, aad: ByteArray): ByteArray =
        decryptWithAesKey(credentialKey(createIfMissing = false), ciphertext, aad)

    private fun encryptWithAesKey(
        key: SecretKey,
        value: ByteArray,
        aad: ByteArray,
    ): String {
        val cipher = Cipher.getInstance(AES_TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD(aad)
        val iv = cipher.iv
        val cipherText = cipher.doFinal(value)
        return Base64.encodeToString(iv, Base64.NO_WRAP) +
            "." +
            Base64.encodeToString(cipherText, Base64.NO_WRAP)
    }

    private fun decryptWithAesKey(
        key: SecretKey,
        ciphertext: String,
        aad: ByteArray,
    ): ByteArray {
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
            key,
            GCMParameterSpec(128, iv),
        )
        cipher.updateAAD(aad)
        return cipher.doFinal(encrypted)
    }

    private fun credentialKey(createIfMissing: Boolean): SecretKey {
        return aesKey(
            alias = CREDENTIAL_ALIAS,
            createIfMissing = createIfMissing,
            requireAuthentication = true,
        )
    }

    private fun autoRuleKey(createIfMissing: Boolean): SecretKey {
        return aesKey(
            alias = AUTO_RULE_ALIAS,
            createIfMissing = createIfMissing,
            requireAuthentication = false,
        )
    }

    private fun aesKey(
        alias: String,
        createIfMissing: Boolean,
        requireAuthentication: Boolean,
    ): SecretKey {
        val store = try {
            keyStore()
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        val hasAlias = try {
            store.containsAlias(alias)
        } catch (_: Exception) {
            throw HardwareKeyException("unavailable")
        }
        if (hasAlias) {
            val existing = try {
                store.getKey(alias, null)
            } catch (error: Exception) {
                throw HardwareKeyException(
                    if (isPermanentlyInvalidated(error)) "changed" else "unavailable",
                )
            }
            if (existing is SecretKey) {
                val level = try {
                    secretKeySecurityLevel(existing)
                } catch (error: Exception) {
                    throw HardwareKeyException(
                        if (isPermanentlyInvalidated(error)) "changed" else "unavailable",
                    )
                }
                if (!isHardwareLevel(level)) {
                    throw HardwareKeyException(
                        if (createIfMissing) "noHardware" else "unavailable",
                    )
                }
                return existing
            }
            throw HardwareKeyException("unavailable")
        }
        if (!createIfMissing) {
            throw HardwareKeyException("unavailable")
        }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE,
        )
        val builder = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(requireAuthentication)
            .setRandomizedEncryptionRequired(true)
        if (requireAuthentication) {
            builder
                .setInvalidatedByBiometricEnrollment(true)
                .setUserAuthenticationParameters(
                    10,
                    KeyProperties.AUTH_BIOMETRIC_STRONG,
                )
        }
        generator.init(builder.build())
        val generated = generator.generateKey()
        val level = try {
            secretKeySecurityLevel(generated)
        } catch (_: Exception) {
            KeyProperties.SECURITY_LEVEL_SOFTWARE
        }
        if (!isHardwareLevel(level)) {
            deleteKey(alias)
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
        return keyInfo.securityLevel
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
            .setUserAuthenticationParameters(
                0,
                KeyProperties.AUTH_BIOMETRIC_STRONG,
            )
        if (strongBox) {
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

    private fun deleteKey(alias: String): Boolean {
        return try {
            val store = keyStore()
            if (store.containsAlias(alias)) {
                store.deleteEntry(alias)
            }
            !store.containsAlias(alias)
        } catch (_: Exception) {
            false
        }
    }

    private fun securityLevel(privateKey: PrivateKey): Int {
        val keyInfo = KeyFactory.getInstance(
            privateKey.algorithm,
            ANDROID_KEYSTORE,
        ).getKeySpec(privateKey, KeyInfo::class.java) as KeyInfo
        return keyInfo.securityLevel
    }

    private fun isHardwareLevel(level: Int): Boolean {
        return level == KeyProperties.SECURITY_LEVEL_STRONGBOX ||
            level == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT
    }

    private fun levelName(level: Int): String {
        return if (level == KeyProperties.SECURITY_LEVEL_STRONGBOX) "strongbox" else "tee"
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
        private const val ALIAS = "countersign_phSig_v1"
        private const val CREDENTIAL_ALIAS = "countersign_credentials_v1"
        private const val AUTO_RULE_ALIAS = "countersign_auto_rules_v1"
        private const val AUTO_KEY_PREFIX = "countersign_phAuto_v1_"
        private const val SIGNATURE_ALGORITHM = "SHA256withECDSA"
        private const val AES_TRANSFORMATION = "AES/GCM/NoPadding"
    }
}
