package cc.claudegpt.aipilot

import android.app.Application
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import cc.claudegpt.aipilot.background.BackgroundRuntime
import cc.claudegpt.aipilot.workspace.WorkspacePlugin
import cc.claudegpt.aipilot.scheduled.ScheduledTasks
import cc.claudegpt.aipilot.input.NativeMessageInputPlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor

/** One Dart isolate and database owner per process, independent of its UI. */
class KelivoApplication : Application() {
    val backgroundRuntime by lazy { BackgroundRuntime(this) }
    val scheduledTasks by lazy { ScheduledTasks(this) }
    val workspace by lazy { WorkspacePlugin(this) }
    val deviceTools by lazy { DeviceLocalToolsHandler(this) }
    val aipUpdate by lazy { AipUpdateInstaller(this) }
    lateinit var messageInput: NativeMessageInputPlugin
        private set

    private val engineHolder = lazy {
        // Android 11's OpenGL Impeller path exceeds a 120 Hz frame with live
        // glass on the tested device; Skia keeps the same blur below that budget.
        // Configure the shared engine here, since Activity launch flags do not
        // reach an engine supplied by provideFlutterEngine.
        val engineArgs = if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.R) {
            arrayOf("--enable-impeller=false")
        } else {
            null
        }
        FlutterEngine(this, engineArgs).also { engine ->
            val messenger = engine.dartExecutor.binaryMessenger
            messageInput = NativeMessageInputPlugin(this, messenger)
            backgroundRuntime.configure(messenger)
            scheduledTasks.configure(messenger)
            workspace.configure(messenger)
            deviceTools.configure(messenger)
            // AI Pilot：应用更新（查权限、交给系统安装器）
            aipUpdate.configure(messenger)
            // AI Pilot：机型名称，只用在这台手机专用密钥的名称里。
            io.flutter.plugin.common.MethodChannel(messenger, "aip/device").setMethodCallHandler { call, result ->
                if (call.method == "model") {
                    val maker = (Build.MANUFACTURER ?: "").trim()
                    val model = (Build.MODEL ?: "").trim()
                    result.success(
                        if (model.startsWith(maker, ignoreCase = true)) model else "$maker $model".trim()
                    )
                } else if (call.method == "info") {
                    // AI Pilot：上报用的应用和设备信息（docs/mobile-telemetry.md 3.2）。
                    // 只有版本、系统版本、品牌机型、架构、语言、时区；不取任何硬件或系统标识。
                    result.success(aipInfo())
                } else if (call.method == "btMic") {
                    // AI Pilot：语音输入“连着蓝牙耳机时用耳机麦克风”要看的两件事（只看，不改任何设置）
                    result.success(aipBtMic())
                } else {
                    result.notImplemented()
                }
            }
            engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        }
    }

    /**
     * 有没有带麦克风的蓝牙耳机连着（经典蓝牙的通话通道，或 LE Audio 耳机）、
     * 现在通话通道是不是在耳机上。只经 AudioManager 查，不经蓝牙接口，不需要蓝牙权限。
     */
    private fun aipBtMic(): Map<String, Any?> = runCatching {
        val audio = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        fun headset(type: Int) = type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && type == AudioDeviceInfo.TYPE_BLE_HEADSET)
        val connected = audio.getDevices(AudioManager.GET_DEVICES_INPUTS).any { headset(it.type) }
        val routed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.communicationDevice?.let { headset(it.type) } ?: false
        } else {
            @Suppress("DEPRECATION") audio.isBluetoothScoOn
        }
        mapOf<String, Any?>("headset" to connected, "routed" to routed)
    }.getOrElse { mapOf<String, Any?>("headset" to false, "routed" to false) }

    private fun aipInfo(): Map<String, Any?> {
        val info = packageManager.getPackageInfo(packageName, 0)
        val code = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else {
            @Suppress("DEPRECATION") info.versionCode.toLong()
        }
        val installer = runCatching {
            if (Build.VERSION.SDK_INT >= 30) packageManager.getInstallSourceInfo(packageName).installingPackageName
            else @Suppress("DEPRECATION") packageManager.getInstallerPackageName(packageName)
        }.getOrNull()
        // 这个安装包带了哪些架构的原生库：只有 arm64 的是 arm64 包，否则是通用包
        val abi = runCatching {
            java.util.zip.ZipFile(applicationInfo.sourceDir).use { zip ->
                val dirs = zip.entries().asSequence()
                    .map { it.name }
                    .filter { it.startsWith("lib/") }
                    .mapNotNull { it.split('/').getOrNull(1) }
                    .toSet()
                if (dirs == setOf("arm64-v8a")) "arm64-v8a" else "universal"
            }
        }.getOrDefault("universal")
        return mapOf(
            "version" to (info.versionName ?: ""),
            "version_code" to code,
            "package" to packageName,
            "abi" to abi,
            "installer" to installer,
            "first_install_ms" to info.firstInstallTime,
            "os_version" to (Build.VERSION.RELEASE ?: ""),
            "sdk" to Build.VERSION.SDK_INT,
            "brand" to (Build.BRAND ?: ""),
            "manufacturer" to (Build.MANUFACTURER ?: ""),
            "model" to (Build.MODEL ?: ""),
            "abis" to Build.SUPPORTED_ABIS.toList(),
            "locale" to java.util.Locale.getDefault().toLanguageTag(),
            "tz" to java.util.TimeZone.getDefault().id,
        )
    }

    val hasEngine get() = engineHolder.isInitialized()
    val engine: FlutterEngine get() = engineHolder.value
}
