package dev.slimes.countersign

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Descarga, verifica y abre el instalador de Android con la versión nueva de la app.
 *
 * Solo existe en el motor de la actividad: el isolate de fondo de FCM nunca llega
 * aquí. Ninguna ruta ni URL viene de Dart: el origen y la carpeta son constantes, y
 * Dart solo aporta lo que dice la ficha publicada, que se vuelve a contrastar con el
 * propio APK antes de cada paso.
 */
class UpdateChannel(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val busy = AtomicBoolean(false)

    fun register() {
        channel.setMethodCallHandler(this)
    }

    fun unregister() {
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    private val updatesDir: File get() = File(activity.cacheDir, UPDATES_DIR)
    private val apkFile: File get() = File(updatesDir, APK_NAME)
    private val partFile: File get() = File(updatesDir, "$APK_NAME.part")

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "installedApp" -> {
                val info = installedInfo(withSigners = false)
                result.success(
                    mapOf(
                        "versionCode" to info.longVersionCode,
                        "versionName" to (info.versionName ?: ""),
                    ),
                )
            }

            "cleanup" -> {
                if (!busy.get()) deleteUpdates()
                result.success(null)
            }

            "canRequestInstall" -> result.success(activity.packageManager.canRequestPackageInstalls())

            "openInstallSettings" -> {
                try {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:${activity.packageName}"),
                    )
                    activity.startActivity(intent)
                    result.success(null)
                } catch (_: Exception) {
                    result.error("noSettings", null, null)
                }
            }

            "download" -> {
                val expected = expectedFrom(call) ?: return result.error("invalid", null, null)
                if (!busy.compareAndSet(false, true)) return result.error("busy", null, null)
                worker.execute {
                    val outcome = try {
                        download(expected)
                    } catch (_: Exception) {
                        deleteUpdates()
                        "storage"
                    } finally {
                        busy.set(false)
                    }
                    main.post {
                        try {
                            if (outcome == null) result.success(null) else result.error(outcome, null, null)
                        } catch (_: Exception) {
                            // El motor ya se cerró: no hay a quién avisar.
                        }
                    }
                }
            }

            "install" -> {
                val expected = expectedFrom(call) ?: return result.error("invalid", null, null)
                if (!busy.compareAndSet(false, true)) return result.error("busy", null, null)
                worker.execute {
                    val outcome = try {
                        verifyStored(expected) ?: launchInstaller()
                    } catch (_: Exception) {
                        deleteUpdates()
                        "storage"
                    } finally {
                        busy.set(false)
                    }
                    main.post {
                        try {
                            if (outcome == null) result.success(null) else result.error(outcome, null, null)
                        } catch (_: Exception) {
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun expectedFrom(call: MethodCall): UpdateVerifier.Expected? {
        val version = call.argument<String>("version") ?: return null
        val versionCode = (call.argument<Number>("versionCode") ?: return null).toLong()
        val size = (call.argument<Number>("size") ?: return null).toLong()
        val sha256 = call.argument<String>("sha256") ?: return null
        val certSha256 = call.argument<String>("certSha256") ?: return null
        if (size <= 0 || size > MAX_APK_BYTES || versionCode <= 0) return null
        return UpdateVerifier.Expected(version, versionCode, size, sha256, certSha256)
    }

    private fun deleteUpdates() {
        updatesDir.listFiles()?.forEach { it.delete() }
    }

    /** Devuelve null si quedó un APK verificado, o el código del error. */
    private fun download(expected: UpdateVerifier.Expected): String? {
        deleteUpdates()
        if (!updatesDir.isDirectory && !updatesDir.mkdirs()) return "storage"
        val digest = MessageDigest.getInstance("SHA-256")
        var received = 0L
        val connection = URL(APK_URL).openConnection() as HttpURLConnection
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = TIMEOUT_MS
            connection.readTimeout = TIMEOUT_MS
            connection.requestMethod = "GET"
            connection.setRequestProperty("Accept-Encoding", "identity")
            if (connection.responseCode != HttpURLConnection.HTTP_OK) return "network"
            val declared = connection.contentLengthLong
            if (declared >= 0 && declared != expected.size) return "invalid"
            var lastReport = 0L
            connection.inputStream.use { input ->
                partFile.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        received += read
                        // Más bytes que los de la ficha: se corta sin seguir leyendo.
                        if (received > expected.size) {
                            deleteUpdates()
                            return "invalid"
                        }
                        digest.update(buffer, 0, read)
                        output.write(buffer, 0, read)
                        val now = System.nanoTime()
                        if (now - lastReport > REPORT_NANOS) {
                            lastReport = now
                            report(received, expected.size)
                        }
                    }
                }
            }
        } catch (_: IOException) {
            deleteUpdates()
            return "network"
        } finally {
            connection.disconnect()
        }
        report(received, expected.size)
        val failure = UpdateVerifier.checkFile(received, hex(digest.digest()), expected)
        if (failure != null || !partFile.renameTo(apkFile)) {
            deleteUpdates()
            return if (failure != null) "invalid" else "storage"
        }
        return verifyArchive(expected)
    }

    private fun report(received: Long, total: Long) {
        main.post {
            try {
                channel.invokeMethod("progress", mapOf("received" to received, "total" to total))
            } catch (_: Exception) {
            }
        }
    }

    /** Vuelve a comprobar el archivo guardado justo antes de abrir el instalador. */
    private fun verifyStored(expected: UpdateVerifier.Expected): String? {
        if (!apkFile.isFile) return "missing"
        val digest = MessageDigest.getInstance("SHA-256")
        var size = 0L
        apkFile.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                size += read
                if (size > expected.size) break
                digest.update(buffer, 0, read)
            }
        }
        if (UpdateVerifier.checkFile(size, hex(digest.digest()), expected) != null) {
            deleteUpdates()
            return "invalid"
        }
        return verifyArchive(expected)
    }

    private fun verifyArchive(expected: UpdateVerifier.Expected): String? {
        val pm = activity.packageManager
        val flags = PackageManager.GET_SIGNING_CERTIFICATES
        val archive = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageArchiveInfo(apkFile.path, PackageManager.PackageInfoFlags.of(flags.toLong()))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(apkFile.path, flags)
            }
        } catch (_: Exception) {
            null
        }
        val facts = archive?.let {
            UpdateVerifier.ArchiveFacts(
                packageName = it.packageName,
                versionName = it.versionName,
                versionCode = it.longVersionCode,
                signerSha256 = signers(it),
            )
        }
        val installed = installedInfo(withSigners = true)
        val failure = UpdateVerifier.checkArchive(
            facts,
            expected,
            activity.packageName,
            installed.longVersionCode,
            signers(installed),
        )
        if (failure != null) {
            deleteUpdates()
            return "invalid"
        }
        return null
    }

    private fun signers(info: android.content.pm.PackageInfo): List<String> {
        val signingInfo = info.signingInfo ?: return emptyList()
        // Con varios firmantes no se acepta nada: la lista sale con más de uno.
        val certs = signingInfo.apkContentsSigners ?: return emptyList()
        return certs.map { hex(MessageDigest.getInstance("SHA-256").digest(it.toByteArray())) }
    }

    @Suppress("DEPRECATION")
    private fun installedInfo(withSigners: Boolean): android.content.pm.PackageInfo {
        val pm = activity.packageManager
        val flags = if (withSigners) PackageManager.GET_SIGNING_CERTIFICATES else 0
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(activity.packageName, PackageManager.PackageInfoFlags.of(flags.toLong()))
        } else {
            pm.getPackageInfo(activity.packageName, flags)
        }
    }

    private fun launchInstaller(): String? {
        if (!activity.packageManager.canRequestPackageInstalls()) return "permission"
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.updates", apkFile)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, APK_MIME)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        var failed = false
        val latch = java.util.concurrent.CountDownLatch(1)
        main.post {
            try {
                activity.startActivity(intent)
            } catch (_: Exception) {
                failed = true
            }
            latch.countDown()
        }
        latch.await()
        return if (failed) "noInstaller" else null
    }

    private fun hex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it.toInt() and 0xff) }

    companion object {
        const val CHANNEL = "dev.slimes.countersign/update"
        private const val APK_URL = "https://countersign.slimes.dev/countersign.apk"
        private const val APK_MIME = "application/vnd.android.package-archive"
        private const val UPDATES_DIR = "updates"
        private const val APK_NAME = "countersign-update.apk"
        private const val MAX_APK_BYTES = 200L * 1024 * 1024
        private const val TIMEOUT_MS = 15_000
        private const val REPORT_NANOS = 150_000_000L
    }
}
