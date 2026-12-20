// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-21. See MODIFICATIONS.md.
package cc.claudegpt.aipilot

import android.app.Service
import android.content.Intent
import android.os.Binder
import android.os.IBinder

/** A browser-only lifecycle binding; this binder exposes no app data or operations. */
class OAuthBrowserService : Service() {
    private val binder = Binder()

    override fun onBind(intent: Intent?): IBinder = binder
}
