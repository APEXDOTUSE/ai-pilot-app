package cc.claudegpt.aipilot

import android.app.Application
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * AI Pilot：应用更新的原生部分（通道 aip/update，协议见 docs/mobile-telemetry.md 8.5、8.6）。
 *
 * 只做四件事：查系统是否允许本应用“安装未知应用”、打开那个设置页、查可用空间、
 * 把已经下好并校验过的安装包交给系统安装器。安装一定会弹出系统的确认界面，由用户点“更新”；
 * 这里没有、也做不到静默安装。只接受应用私有缓存目录 update/ 下的 .apk。
 */
class AipUpdateInstaller(private val app: Application) {
    companion object {
        @Volatile
        var channel: MethodChannel? = null
        private val main = Handler(Looper.getMainLooper())

        /** 把安装器的结果转给 Dart 一侧。 */
        fun notifyResult(status: Int, message: String?) {
            main.post {
                channel?.invokeMethod("result", mapOf("status" to status, "message" to message))
            }
        }
    }

    fun configure(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, "aip/update")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "canInstall" -> result.success(
                    if (Build.VERSION.SDK_INT >= 26) app.packageManager.canRequestPackageInstalls() else true
                )
                "openSettings" -> {
                    runCatching { openSettings() }
                    result.success(null)
                }
                "freeBytes" -> result.success(
                    runCatching { StatFs(call.argument<String>("path")!!).availableBytes }.getOrNull()
                )
                "install" -> {
                    val apk = runCatching { checkedApk(call.argument<String>("path")) }.getOrNull()
                    if (apk == null) {
                        result.error("BAD_PATH", "not an update package", null)
                    } else {
                        Thread {
                            val how = runCatching { installWithSession(apk); "session" }
                                .recoverCatching { installWithIntent(apk); "intent" }
                            main.post {
                                how.fold(
                                    { result.success(it) },
                                    { result.error("INSTALL", it.javaClass.simpleName, null) },
                                )
                            }
                        }.start()
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun updateDir(): File = File(app.cacheDir, "update")

    /** 只认 cache/update/ 下面的 .apk，防止被用来安装别处的文件。 */
    private fun checkedApk(path: String?): File {
        val f = File(path ?: throw IllegalArgumentException("no path")).canonicalFile
        val dir = updateDir().canonicalFile
        require(f.parentFile == dir && f.name.endsWith(".apk") && f.isFile) { "outside update dir" }
        return f
    }

    private fun openSettings() {
        val intent = if (Build.VERSION.SDK_INT >= 26) {
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${app.packageName}"))
        } else {
            Intent(Settings.ACTION_SECURITY_SETTINGS)
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { app.startActivity(intent) }.onFailure {
            // 个别系统不认带包名的写法：退到不带包名的列表页
            if (Build.VERSION.SDK_INT >= 26) {
                app.startActivity(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            }
        }
    }

    /** 首选：系统的 PackageInstaller 会话。失败和取消都有状态码回来。 */
    private fun installWithSession(apk: File) {
        val installer = app.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(app.packageName)
        params.setSize(apk.length())
        if (Build.VERSION.SDK_INT >= 26) {
            params.setInstallReason(android.content.pm.PackageManager.INSTALL_REASON_USER)
        }
        val id = installer.createSession(params)
        val session = installer.openSession(id)
        try {
            apk.inputStream().use { input ->
                session.openWrite("base.apk", 0, apk.length()).use { out ->
                    input.copyTo(out, 1 shl 16)
                    session.fsync(out)
                }
            }
            val intent = Intent(app, AipUpdateReceiver::class.java)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
            val pending = PendingIntent.getBroadcast(app, id, intent, flags)
            session.commit(pending.intentSender)
        } catch (e: Throwable) {
            runCatching { session.abandon() }
            throw e
        } finally {
            runCatching { session.close() }
        }
    }

    /** 备用：把安装包的 content:// 地址交给系统的安装界面（个别系统上会话接口不可用时）。 */
    private fun installWithIntent(apk: File) {
        val uri = FileProvider.getUriForFile(app, "${app.packageName}.update", apk)
        @Suppress("DEPRECATION")
        val intent = Intent(Intent.ACTION_INSTALL_PACKAGE)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        app.startActivity(intent)
    }
}

/** 接系统安装器的状态：需要用户确认时打开系统的确认界面，失败和取消转给 Dart。 */
class AipUpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            @Suppress("DEPRECATION")
            val confirm = if (Build.VERSION.SDK_INT >= 33) {
                intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
            } else {
                intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            }
            val opened = confirm != null && runCatching {
                context.startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }.isSuccess
            // 确认界面打不开（被系统拦了）：按“被拦截”报给 Dart
            if (!opened) AipUpdateInstaller.notifyResult(PackageInstaller.STATUS_FAILURE_BLOCKED, null)
            return
        }
        AipUpdateInstaller.notifyResult(
            status,
            intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)?.take(120),
        )
    }
}

/** 只为更新安装包开的文件提供器（单独一个类，避免和各插件自带的提供器重名）。 */
class AipUpdateFileProvider : FileProvider()
