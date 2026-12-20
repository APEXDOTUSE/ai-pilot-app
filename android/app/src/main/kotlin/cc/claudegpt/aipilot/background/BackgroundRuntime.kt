// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-21. See MODIFICATIONS.md.
package cc.claudegpt.aipilot.background

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import cc.claudegpt.aipilot.MainActivity
import cc.claudegpt.aipilot.KelivoApplication
import cc.claudegpt.aipilot.R
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

data class BackgroundTask(
    val id: String,
    val conversationId: String,
    val title: String,
    val detail: String,
    val startedAt: Long,
    val tokens: Int,
    val outcome: String = "",
    val finishedAt: Long = 0,
) {
    companion object {
        fun fromMap(map: Map<*, *>): BackgroundTask = BackgroundTask(
            map["id"] as? String ?: "",
            map["conversationId"] as? String ?: "",
            map["title"] as? String ?: "AI Pilot",
            map["detail"] as? String ?: "",
            (map["startedAt"] as? Number)?.toLong() ?: System.currentTimeMillis(),
            (map["tokens"] as? Number)?.toInt() ?: 0,
            map["outcome"] as? String ?: "",
            (map["finishedAt"] as? Number)?.toLong() ?: 0,
        )
    }
}

class BackgroundRuntime(private val context: Context) {
    companion object {
        const val CHANNEL_ID = "kelivo_generation_status"
        const val NOTIFICATION_ID = 7
        const val NOTIFICATION_PERMISSION_REQUEST = 4301
        const val CONVERSATION_EXTRA = "kelivo.background.conversation"
        private const val PENDING_CONVERSATION = "pending_conversation"
        private const val NOTIFICATIONS_ASKED = "aip_notifications_asked"
    }

    private val prefs = context.getSharedPreferences("kelivo_background", Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var activity = WeakReference<Activity>(null)
    private var dartReady = false
    private var revision = -1L
    /** 最近一次收到 Dart 同步的时间（开机后的毫秒数）。前台服务的看门狗看它。 */
    @Volatile var lastSyncAt = android.os.SystemClock.elapsedRealtime()
        private set
    /** 多久没收到同步算“Dart 卡死”：由 Dart 侧给（lib/aip/aip_stall.dart），默认 3 分钟，最少 15 秒。 */
    val watchdogMillis: Long
        get() = (((settings["watchdogSeconds"] as? Number)?.toLong() ?: 180L).coerceAtLeast(15L)) * 1000L
    private var serviceStarting = false
    private var blocked = false
    private var settings: Map<*, *> = emptyMap<String, Any>()
    private var labels: Map<*, *> = emptyMap<String, Any>()
    var tasks: List<BackgroundTask> = emptyList()
        private set
    var foreground = true
        private set
    var service: GenerationForegroundService? = null
        private set
    /** Phone control gestures are real touches: a capsule above the target app
     * would receive them and reopen Kelivo. Cleared when the tasks end. */
    var phoneControlActive = false
        private set
    private val overlay by lazy { BackgroundOverlay(context, this, prefs) }

    fun enabled(key: String) = settings[key] == true
    fun label(key: String, default: String) = labels[key] as? String ?: default
    fun setting(key: String) = settings[key]
    private val scheduledRuns = mutableSetOf<String>()
    val hasScheduledRuns get() = scheduledRuns.isNotEmpty()
    // AI Pilot：回复都结束了但还有收尾工作（起标题）时，服务先不停（Dart 侧最多留 25 秒）。
    // 只让已经在运行的服务多留一会儿，不为它单独启动服务（应用在后台时系统也不许启动）。
    private var hold: Map<*, *>? = null
    private val holding get() = hold != null && service != null
    fun shouldRunService() = ((enabled("androidEnabled") && (tasks.isNotEmpty() || holding)) || hasScheduledRuns) && !blocked

    fun beginScheduledRun(id: String) {
        scheduledRuns.add(id)
        blocked = false
        reconcileService()
        if (blocked) (context as KelivoApplication).scheduledTasks.stopAll("foreground_service_start_failed")
    }

    fun endScheduledRun(id: String) {
        scheduledRuns.remove(id)
        reconcileService()
    }

    fun configure(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "app.mobile_background").also { channel ->
            channel.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "sync" -> {
                            sync(call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                            result.success(status())
                        }
                        "getStatus" -> result.success(status())
                        "takePendingConversation" -> {
                            dartReady = true
                            val id = prefs.getString(PENDING_CONVERSATION, null)
                            prefs.edit().remove(PENDING_CONVERSATION).apply()
                            result.success(id)
                        }
                        "requestPermission" -> {
                            requestPermission(call.arguments as? String ?: "")
                            result.success(null)
                        }
                        // AI Pilot：第一次需要时申请通知权限，只问一次
                        "requestNotificationsOnce" -> result.success(requestNotificationsOnce())
                        // AI Pilot：完成通知由原生侧发（要带锁屏上显示的通用版本）
                        "showCompletion" -> {
                            showCompletion(call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                            result.success(null)
                        }
                        // AI Pilot：对话的标题起好了——完成通知还在通知栏里的话，换上新标题
                        // AI Pilot：用户看到这个对话了——撤掉它的完成通知
                        "clearCompletion" -> {
                            clearCompletion(call.arguments as? String ?: "")
                            result.success(null)
                        }
                        "updateCompletion" -> {
                            updateCompletion(call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                            result.success(null)
                        }
                        "openSettings" -> {
                            openSettings(call.arguments as? String ?: "app")
                            result.success(null)
                        }
                        "audioOwner" -> result.success(null) // iOS audio-session arbitration
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    recordError(error.message ?: error.javaClass.simpleName)
                    result.error("background", error.message, null)
                }
            }
        }
        // A new process cannot resume an old HTTP stream. Never restore an
        // ongoing notification or overlay from persisted task metadata.
        if (service == null && !serviceStarting) context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
        if (service == null && prefs.getBoolean("service_was_active", false)) {
            recordError("previous_process_terminated")
            prefs.edit().putBoolean("service_was_active", false).apply()
        }
    }

    fun attachActivity(value: Activity) { activity = WeakReference(value) }

    fun detachActivity(value: Activity) {
        if (activity.get() === value) activity.clear()
    }

    fun phoneControlStarted() {
        phoneControlActive = true
        overlay.refresh()
    }

    fun setForeground(value: Boolean) {
        foreground = value
        if (value) blocked = false
        overlay.onForegroundChanged(value)
        reconcileService()
        channel?.invokeMethod("statusChanged", null)
    }

    private fun sync(args: Map<*, *>) {
        val nextRevision = (args["revision"] as? Number)?.toLong() ?: return
        if (nextRevision <= revision) return
        revision = nextRevision
        lastSyncAt = android.os.SystemClock.elapsedRealtime()
        val previousIds = tasks.map { it.id }.toSet()
        val wasEnabled = enabled("androidEnabled")
        val wasPrivate = enabled("privacyMode")
        settings = args["settings"] as? Map<*, *> ?: emptyMap<String, Any>()
        labels = args["labels"] as? Map<*, *> ?: emptyMap<String, Any>()
        tasks = (args["tasks"] as? List<*>)?.mapNotNull {
            (it as? Map<*, *>)?.let(BackgroundTask::fromMap)?.takeIf { task -> task.id.isNotEmpty() }
        } ?: emptyList()
        if (tasks.isEmpty()) phoneControlActive = false
        if ((!wasEnabled && enabled("androidEnabled")) ||
            (foreground && tasks.any { it.id !in previousIds })) blocked = false
        if (!wasPrivate && enabled("privacyMode")) {
            clearCompletionNotifications()
            overlay.clearCompleted()
        }
        hold = args["hold"] as? Map<*, *>
        val terminal = (args["terminal"] as? Map<*, *>)?.let(BackgroundTask::fromMap)
        overlay.sync(tasks, terminal)
        reconcileService()
    }

    private fun reconcileService() {
        if (shouldRunService()) {
            val running = service
            if (running != null) {
                running.refresh()
            } else if (!serviceStarting) {
                try {
                    serviceStarting = true
                    ContextCompat.startForegroundService(context,
                        Intent(context, GenerationForegroundService::class.java))
                } catch (error: RuntimeException) {
                    serviceStarting = false
                    blocked = true
                    recordError("foreground_service_start_failed: ${error.message}")
                }
            }
        } else {
            service?.stopGenerationService()
        }
        overlay.refresh()
    }

    fun serviceStarted(value: GenerationForegroundService) {
        serviceStarting = false
        service = value
        lastSyncAt = android.os.SystemClock.elapsedRealtime()
        prefs.edit().putBoolean("service_was_active", true).apply()
        channel?.invokeMethod("statusChanged", null)
        // The system sets FLAG_PROMOTED_ONGOING after notify/startForeground.
        main.postDelayed({ overlay.refresh() }, 300)
    }

    fun serviceStopped(value: GenerationForegroundService) {
        if (service === value) service = null
        serviceStarting = false
        prefs.edit().putBoolean("service_was_active", false).apply()
        channel?.invokeMethod("statusChanged", null)
    }

    fun stopTasks(reason: String? = null) {
        val ids = tasks.map { it.id }
        blocked = true
        if (reason != null) recordError(reason)
        (context as? KelivoApplication)?.scheduledTasks?.stopAll(reason ?: "cancelled")
        channel?.invokeMethod(if (reason == null) "cancelTasks" else "interrupted",
            mapOf("ids" to ids, "reason" to reason))
        overlay.dismissAll()
        service?.stopGenerationService()
    }

    fun onTaskRemoved() {
        // Keep the same engine and tool executors. A system force stop still
        // terminates the process; START_NOT_STICKY avoids reviving a fake run.
        if (!shouldRunService()) stopTasks()
    }

    fun receiveConversation(intent: Intent?) {
        val id = intent?.getStringExtra(CONVERSATION_EXTRA)?.takeIf { it.isNotBlank() } ?: return
        intent.removeExtra(CONVERSATION_EXTRA)
        if (!dartReady) prefs.edit().putString(PENDING_CONVERSATION, id).apply()
        else channel?.invokeMethod("openConversation", id)
    }

    fun openConversation(id: String) {
        context.startActivity(openIntent(id))
    }

    fun openIntent(id: String) = Intent(context, MainActivity::class.java)
        .putExtra(CONVERSATION_EXTRA, id)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)

    fun buildNotification(): Notification {
        ensureChannel()
        val task = tasks.firstOrNull()
        val title = if (tasks.size > 1) label("multi", "${tasks.size} ${label("tasks", "Tasks")}")
            else task?.title ?: hold?.get("title") as? String ?: "AI Pilot"
        val content = task?.detail ?: hold?.get("detail") as? String ?: label("working", "Working")
        val open = PendingIntent.getActivity(context, 7, openIntent(task?.conversationId ?: hold?.get("conversationId") as? String ?: ""),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(context, 8,
            Intent(context, GenerationForegroundService::class.java).setAction(GenerationForegroundService.STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        if (Build.VERSION.SDK_INT >= 36 && enabled("liveUpdatesEnabled") && canPromote()) {
            val style = Notification.ProgressStyle()
                .addProgressSegment(Notification.ProgressStyle.Segment(100))
                .setStyledByProgress(false)
                .setProgressIndeterminate(true)
            return Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_background_generation)
                .setContentTitle(title).setContentText(content)
                .setStyle(style).setOngoing(true).setOnlyAlertOnce(true)
                .setWhen(task?.startedAt ?: System.currentTimeMillis()).setUsesChronometer(true)
                .setContentIntent(open).setColorized(false)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publicOngoing())
                .addExtras(Bundle().apply { putBoolean("android.requestPromotedOngoing", true) })
                .addAction(Notification.Action.Builder(
                    Icon.createWithResource(context, R.drawable.ic_background_stop),
                    label("stop", "Stop tasks"), stop).build())
                .build()
        }
        return NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_background_generation)
            .setContentTitle(title).setContentText(content)
            .setStyle(NotificationCompat.BigTextStyle().bigText(content))
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
            .setWhen(task?.startedAt ?: System.currentTimeMillis()).setUsesChronometer(true)
            .setContentIntent(open).setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(publicOngoing())
            .addAction(R.drawable.ic_background_stop, label("stop", "Stop tasks"), stop)
            .build()
    }

    /**
     * AI Pilot：锁屏上显示的版本——只有通用标题，不带会话标题。
     * 系统只在用户把锁屏设成“隐藏敏感内容”时才用它；设成“显示全部通知内容”的手机，
     * 锁屏上仍会显示完整通知，这是系统的规则，应用改不了。
     */
    private fun publicOngoing(): Notification =
        NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_background_generation)
            .setContentTitle(if (tasks.size > 1) label("multi", label("public", "AI Pilot")) else label("public", "AI Pilot"))
            .setContentText(label("working", "Working"))
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
            .build()

    // 最近发过的完成通知（会话 → 内容），只为了标题起好后能原样重发一次；最多留 8 条
    private val completions = LinkedHashMap<String, Map<*, *>>()

    private fun updateCompletion(args: Map<*, *>) {
        val conversationId = args["conversationId"] as? String ?: return
        val title = (args["title"] as? String)?.takeIf { it.isNotBlank() } ?: return
        val last = completions[conversationId] ?: return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val id = completionId(conversationId)
        // 用户已经划掉或点掉了就不再发
        if (manager.activeNotifications.none { it.id == id }) {
            completions.remove(conversationId)
            return
        }
        showCompletion(last + mapOf("title" to title), silent = true)
    }

    private fun completionId(conversationId: String) = 10000 + (conversationId.hashCode() and 0x3fffffff)

    private fun clearCompletion(conversationId: String) {
        if (conversationId.isBlank()) return
        completions.remove(conversationId)
        context.getSystemService(NotificationManager::class.java)?.cancel(completionId(conversationId))
    }

    private fun showCompletion(args: Map<*, *>, silent: Boolean = false) {
        val conversationId = args["conversationId"] as? String ?: return
        if (conversationId.isBlank()) return
        completions.remove(conversationId)
        completions[conversationId] = args
        while (completions.size > 8) completions.remove(completions.keys.first())
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val channelId = "kelivo_bg_chat_v2"
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(channelId, args["channelName"] as? String ?: "AI Pilot",
                    NotificationManager.IMPORTANCE_HIGH).apply {
                    description = args["channelDescription"] as? String
                })
        }
        val title = args["title"] as? String ?: "AI Pilot"
        val body = args["body"] as? String ?: ""
        val publicTitle = args["publicTitle"] as? String ?: "AI Pilot"
        // 同一个会话后一条完成通知顶掉前一条；不同会话各占一条
        val id = completionId(conversationId)
        // 新的一次完成：先撤掉这个会话上一条（如果还在），保证这一条照常响、照常弹出。
        // 只是“换标题”（silent）时原地更新、不响。
        if (!silent) manager.cancel(id)
        val open = PendingIntent.getActivity(context, id, openIntent(conversationId),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val public = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.drawable.ic_background_generation)
            .setContentTitle(publicTitle).setContentText(body)
            .build()
        val notification = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.drawable.ic_background_generation)
            .setContentTitle(title).setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setAutoCancel(true).setContentIntent(open)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(public)
            // 换标题时原地更新，不再响、不再弹；正常的完成通知每次都提醒
            .setOnlyAlertOnce(silent).setSilent(silent)
            .build()
        // 没有通知权限时系统直接丢弃，不报错
        try { manager.notify(id, notification) } catch (error: SecurityException) { recordError("completion_notification: ${error.message}") }
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            context.getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, label("channel", label("tasks", "Tasks")), NotificationManager.IMPORTANCE_LOW).apply {
                    setShowBadge(false)
                    setSound(null, null)
                })
        }
    }

    fun isPromoted(): Boolean {
        if (Build.VERSION.SDK_INT < 36 || service == null) return false
        return context.getSystemService(NotificationManager::class.java)?.activeNotifications?.any {
            it.id == NOTIFICATION_ID && it.notification.flags and Notification.FLAG_PROMOTED_ONGOING != 0
        } == true
    }

    private fun canPromote() = Build.VERSION.SDK_INT >= 36 &&
        context.getSystemService(NotificationManager::class.java)?.canPostPromotedNotifications() == true

    fun status(): Map<String, Any> {
        val manager = context.getSystemService(NotificationManager::class.java)
        fun channelEnabled(id: String) = Build.VERSION.SDK_INT < 26 ||
            manager?.getNotificationChannel(id)?.importance != NotificationManager.IMPORTANCE_NONE
        return mapOf(
            "foregroundServiceActive" to (service != null && shouldRunService()),
            "activeTasks" to tasks.size,
            "notificationsAuthorized" to NotificationManagerCompat.from(context).areNotificationsEnabled(),
            "ongoingChannelEnabled" to channelEnabled(CHANNEL_ID),
            "completionChannelEnabled" to channelEnabled("kelivo_bg_chat_v2"),
            "batteryExempt" to context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName),
            "overlayAuthorized" to Settings.canDrawOverlays(context),
            "overlayVisible" to overlay.isVisible,
            "liveUpdatesSupported" to (Build.VERSION.SDK_INT >= 36),
            "liveUpdatesAuthorized" to canPromote(),
            "liveUpdatePromoted" to isPromoted(),
            "manufacturer" to Build.MANUFACTURER,
            "lastError" to (prefs.getString("last_error", "") ?: ""),
        )
    }

    fun serviceFailed(message: String) {
        blocked = true
        serviceStarting = false
        recordError(message)
        (context as? KelivoApplication)?.scheduledTasks?.stopAll(message)
        channel?.invokeMethod("statusChanged", null)
    }

    fun recordError(message: String) {
        prefs.edit().putString("last_error", message).apply()
        android.util.Log.w("AIPilotBackground", message)
    }

    fun requestPermission(permission: String) {
        val host = activity.get() ?: throw IllegalStateException("foreground_activity_required")
        when (permission) {
            "notifications" -> if (Build.VERSION.SDK_INT >= 33 &&
                ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                ActivityCompat.requestPermissions(host, arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION_REQUEST)
            } else openSettings("notifications")
            "battery" -> openSettings("battery")
            "overlay" -> openSettings("overlay")
        }
    }

    /**
     * AI Pilot：Android 13 起发通知要用户同意。第一次有回复在生成时问一次（系统对话框），
     * 以后不再主动问——用户可以到“显示设置 → 后台任务”或系统设置里改。
     * 不同意时前台服务照样能启动、回复照样在后台跑完，只是通知栏里不显示“正在回复”
     *（系统只在“正在运行的应用”里列出），回复完也发不出完成通知。
     */
    fun requestNotificationsOnce(): Boolean {
        if (Build.VERSION.SDK_INT < 33) return false
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED) return false
        if (prefs.getBoolean(NOTIFICATIONS_ASKED, false)) return false
        val host = activity.get() ?: return false
        prefs.edit().putBoolean(NOTIFICATIONS_ASKED, true).apply()
        ActivityCompat.requestPermissions(host, arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION_REQUEST)
        return true
    }

    fun permissionResult(requestCode: Int): Boolean {
        if (requestCode != NOTIFICATION_PERMISSION_REQUEST) return false
        // AI Pilot：刚同意时前台服务已经在跑了，把“正在回复”的通知补发出来
        service?.refresh()
        channel?.invokeMethod("statusChanged", null)
        return true
    }

    fun openSettings(destination: String) {
        val host = activity.get() ?: throw IllegalStateException("foreground_activity_required")
        val packageUri = Uri.parse("package:${context.packageName}")
        val intents = mutableListOf<Intent>()
        when (destination) {
            "notifications" -> if (Build.VERSION.SDK_INT >= 26) intents +=
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            "channels", "ongoingChannel" -> if (Build.VERSION.SDK_INT >= 26) {
                ensureChannel()
                intents += Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                    .putExtra(Settings.EXTRA_CHANNEL_ID,
                        if (destination == "ongoingChannel") CHANNEL_ID else "kelivo_bg_chat_v2")
            }
            "battery" -> {
                intents += Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, packageUri)
                intents += Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            }
            "overlay" -> intents += Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, packageUri)
            "liveUpdates" -> if (Build.VERSION.SDK_INT >= 36) intents +=
                Intent("android.settings.MANAGE_APP_PROMOTED_NOTIFICATIONS").putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            "autostart" -> intents += vendorSettings().map { (pkg, name) -> Intent().setComponent(ComponentName(pkg, name)) }
        }
        intents += Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
        for (intent in intents) {
            try { host.startActivity(intent); return }
            catch (_: android.content.ActivityNotFoundException) { /* try next device setting */ }
            catch (_: SecurityException) { /* some OEM activities are not exported */ }
        }
        throw IllegalStateException("settings_unavailable")
    }

    private fun vendorSettings(): List<Pair<String, String>> {
        val vendor = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase()
        return when {
            "xiaomi" in vendor || "redmi" in vendor -> listOf("com.miui.securitycenter" to "com.miui.permcenter.autostart.AutoStartManagementActivity")
            "huawei" in vendor || "honor" in vendor -> listOf("com.huawei.systemmanager" to "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity")
            "oppo" in vendor || "oneplus" in vendor || "realme" in vendor -> listOf(
                "com.coloros.safecenter" to "com.coloros.safecenter.permission.startup.StartupAppListActivity",
                "com.oppo.safe" to "com.oppo.safe.permission.startup.StartupAppListActivity")
            "vivo" in vendor || "iqoo" in vendor -> listOf("com.vivo.permissionmanager" to "com.vivo.permissionmanager.activity.BgStartUpManagerActivity")
            "samsung" in vendor -> listOf("com.samsung.android.lool" to "com.samsung.android.sm.battery.ui.BatteryActivity")
            else -> emptyList()
        }
    }

    private fun clearCompletionNotifications() {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        for (entry in manager.activeNotifications) {
            if (Build.VERSION.SDK_INT >= 26 && entry.notification.channelId == "kelivo_bg_chat_v2") {
                manager.cancel(entry.tag, entry.id)
            }
        }
    }
}
