// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-21. See MODIFICATIONS.md.
package cc.claudegpt.aipilot.background

import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import cc.claudegpt.aipilot.KelivoApplication

class GenerationForegroundService : Service() {
    companion object {
        const val STOP = "kelivo.background.STOP"
        private const val WATCHDOG_TICK_MS = 10_000L
        // 唤醒锁比看门狗多留一点：看门狗先到，正常情况下由它来收场
        private const val WAKE_LOCK_MARGIN_MS = 30_000L
    }
    private val runtime get() = (application as KelivoApplication).backgroundRuntime
    private var wakeLock: PowerManager.WakeLock? = null
    private var stopping = false
    private val handler = android.os.Handler(android.os.Looper.getMainLooper())

    // AI Pilot：看门狗。Dart 侧在生成期间每 45 秒同步一次；超过 watchdogMillis 没收到同步，
    // 说明 Dart 那边卡死或没了——停掉服务、放掉唤醒锁，并让 Dart 把这些回复标成被打断。
    // 连接卡死（连上后不再来数据）由 Dart 侧的超时处理，见 lib/aip/aip_stall.dart。
    private val watchdog = object : Runnable {
        override fun run() {
            if (stopping) return
            val idle = android.os.SystemClock.elapsedRealtime() - runtime.lastSyncAt
            if (idle > runtime.watchdogMillis) {
                runtime.stopTasks("watchdog_no_heartbeat")
                stopGenerationService()
                return
            }
            handler.postDelayed(this, WATCHDOG_TICK_MS)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // A new run can arrive before Android destroys a just-stopped service.
        stopping = false
        // Even if completion raced service creation, satisfy the platform's
        // startForeground deadline before stopping the now-unneeded service.
        try {
            if (Build.VERSION.SDK_INT >= 29) startForeground(
                BackgroundRuntime.NOTIFICATION_ID, runtime.buildNotification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            else startForeground(BackgroundRuntime.NOTIFICATION_ID, runtime.buildNotification())
            runtime.serviceStarted(this)
            if (intent?.action == STOP) runtime.stopTasks()
            else if (!runtime.shouldRunService()) stopGenerationService()
            else {
                acquireWakeLock()
                handler.removeCallbacks(watchdog)
                handler.postDelayed(watchdog, WATCHDOG_TICK_MS)
                if (runtime.hasScheduledRuns) android.os.Handler(mainLooper).post {
                    val app = application as KelivoApplication
                    if (runtime.hasScheduledRuns) {
                        app.engine // Shared engine: no second isolate or database owner.
                        app.scheduledTasks.dispatchPending()
                    }
                }
            }
        } catch (error: RuntimeException) {
            runtime.serviceFailed("foreground_service_failed: ${error.message}")
            stopGenerationService()
        }
        return START_NOT_STICKY
    }

    fun refresh() {
        if (stopping) return
        // 每次 Dart 同步都把唤醒锁续到“现在 + 看门狗时长”之后
        if (wakeLock != null) acquireWakeLock()
        val manager = getSystemService(android.app.NotificationManager::class.java)
        manager.notify(BackgroundRuntime.NOTIFICATION_ID, runtime.buildNotification())
    }

    val isWakeLockHeld get() = wakeLock?.isHeld == true

    /** 唤醒锁一律带超时；不计数的锁重复 acquire(超时) 就是把到期时间往后推。 */
    private fun acquireWakeLock() {
        val lock = wakeLock ?: getSystemService(PowerManager::class.java).newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK, "AIPilot:Generation").apply {
            setReferenceCounted(false)
            wakeLock = this
        }
        lock.acquire(runtime.watchdogMillis + WAKE_LOCK_MARGIN_MS)
    }

    override fun onTaskRemoved(rootIntent: Intent?) { runtime.onTaskRemoved() }

    override fun onTimeout(startId: Int, fgsType: Int) {
        runtime.stopTasks("foreground_service_timeout")
        stopGenerationService()
    }

    fun stopGenerationService() {
        if (stopping) return
        stopping = true
        handler.removeCallbacks(watchdog)
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        runtime.serviceStopped(this)
        stopSelf()
    }

    override fun onDestroy() {
        if (!stopping && runtime.shouldRunService()) runtime.stopTasks("foreground_service_stopped")
        stopGenerationService()
        super.onDestroy()
    }
}
