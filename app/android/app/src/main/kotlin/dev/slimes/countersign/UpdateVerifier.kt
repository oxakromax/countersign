package dev.slimes.countersign

import java.security.MessageDigest

/**
 * Comprobaciones puras de una actualización descargada. No usan clases de Android
 * para poder probarlas sin dispositivo; `UpdateChannel` les pasa los datos ya leídos.
 * Todas fallan cerrado: ante cualquier diferencia devuelven un [Failure].
 */
object UpdateVerifier {
    /** Lo que dice la ficha publicada por el Worker. */
    data class Expected(
        val version: String,
        val versionCode: Long,
        val size: Long,
        val sha256: String,
        val certSha256: String,
    )

    /** Lo que declara el APK descargado, leído por PackageManager. */
    data class ArchiveFacts(
        val packageName: String?,
        val versionName: String?,
        val versionCode: Long,
        /** SHA-256 en hexadecimal minúscula de cada firmante actual del APK. */
        val signerSha256: List<String>,
    )

    enum class Failure {
        SIZE,
        HASH,
        UNREADABLE,
        PACKAGE,
        VERSION_NAME,
        VERSION_CODE,
        NOT_NEWER,
        SIGNER_COUNT,
        MANIFEST_CERT,
        INSTALLED_CERT,
    }

    private val HEX_64 = Regex("^[0-9a-f]{64}$")

    /** Compara dos huellas hexadecimales en tiempo constante. */
    fun hexEquals(a: String, b: String): Boolean {
        if (!HEX_64.matches(a) || !HEX_64.matches(b)) return false
        return MessageDigest.isEqual(a.toByteArray(Charsets.US_ASCII), b.toByteArray(Charsets.US_ASCII))
    }

    /** Primer paso: tamaño exacto y SHA-256 del archivo, antes de abrirlo con nada más. */
    fun checkFile(actualSize: Long, actualSha256: String, expected: Expected): Failure? {
        if (expected.size <= 0 || actualSize != expected.size) return Failure.SIZE
        if (!hexEquals(actualSha256, expected.sha256)) return Failure.HASH
        return null
    }

    /** Segundo paso: el APK es una versión nueva de esta misma app, firmada con la misma llave. */
    fun checkArchive(
        facts: ArchiveFacts?,
        expected: Expected,
        ownPackage: String,
        installedVersionCode: Long,
        installedSignerSha256: List<String>,
    ): Failure? {
        if (facts == null) return Failure.UNREADABLE
        if (facts.packageName != ownPackage) return Failure.PACKAGE
        if (facts.versionName != expected.version) return Failure.VERSION_NAME
        if (facts.versionCode != expected.versionCode) return Failure.VERSION_CODE
        if (facts.versionCode <= installedVersionCode) return Failure.NOT_NEWER
        // Un solo firmante, en el APK y en la app instalada: con varios no hay
        // una llave única que comparar.
        if (facts.signerSha256.size != 1 || installedSignerSha256.size != 1) return Failure.SIGNER_COUNT
        if (!hexEquals(facts.signerSha256[0], expected.certSha256)) return Failure.MANIFEST_CERT
        if (!hexEquals(facts.signerSha256[0], installedSignerSha256[0])) return Failure.INSTALLED_CERT
        return null
    }
}
