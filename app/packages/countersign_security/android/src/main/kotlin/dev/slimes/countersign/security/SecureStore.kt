package dev.slimes.countersign.security

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Error permanente del almacén: falta la llave o los datos no se pueden abrir. */
class SecureStorePermanentException(message: String) : Exception(message)

/**
 * Guarda valores cifrados con AES-GCM usando una clave no exportable de
 * Android Keystore. Solo se persisten el IV y el texto cifrado.
 */
class SecureStore(context: Context) {
    private val prefs =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun existingKeyOrNull(): SecretKey? {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        return keyStore.getKey(AES_ALIAS, null) as? SecretKey
    }

    private fun getOrCreateKey(): SecretKey {
        val existing = existingKeyOrNull()
        if (existing != null) {
            return existing
        }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE,
        )
        val spec = KeyGenParameterSpec.Builder(
            AES_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .setUserAuthenticationRequired(false)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    fun read(key: String): String? {
        val stored = prefs.getString(prefKey(key), null) ?: return null
        val parts = stored.split(".")
        if (parts.size != 2) {
            throw SecureStorePermanentException("secure store corrupt")
        }
        val iv = try {
            Base64.decode(parts[0], Base64.NO_WRAP)
        } catch (_: IllegalArgumentException) {
            throw SecureStorePermanentException("secure store corrupt")
        }
        val cipherText = try {
            Base64.decode(parts[1], Base64.NO_WRAP)
        } catch (_: IllegalArgumentException) {
            throw SecureStorePermanentException("secure store corrupt")
        }
        if (iv.size != 12 || cipherText.isEmpty()) {
            throw SecureStorePermanentException("secure store corrupt")
        }
        // Leer nunca crea una llave: si hay datos cifrados y falta la llave,
        // es un error permanente distinto de un fallo pasajero.
        // Cualquier otro fallo de Keystore puede ser pasajero y se deja pasar.
        val secretKey = existingKeyOrNull()
            ?: throw SecureStorePermanentException("secure store key missing")
        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                secretKey,
                GCMParameterSpec(128, iv),
            )
            cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
            val clear = cipher.doFinal(cipherText)
            String(clear, Charsets.UTF_8)
        } catch (_: AEADBadTagException) {
            throw SecureStorePermanentException("secure store undecryptable")
        } catch (_: KeyPermanentlyInvalidatedException) {
            throw SecureStorePermanentException("secure store key invalidated")
        }
    }

    fun write(key: String, value: String) {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv
        val cipherText = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val encoded = Base64.encodeToString(iv, Base64.NO_WRAP) +
            "." +
            Base64.encodeToString(cipherText, Base64.NO_WRAP)
        if (!prefs.edit().putString(prefKey(key), encoded).commit()) {
            throw IllegalStateException("secure store write failed")
        }
    }

    fun delete(key: String) {
        if (!prefs.edit().remove(prefKey(key)).commit()) {
            throw IllegalStateException("secure store delete failed")
        }
    }

    private fun prefKey(key: String): String = key

    companion object {
        private const val PREFS_NAME = "countersign_secure"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val AES_ALIAS = "countersign_store_aes_v1"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
    }
}
