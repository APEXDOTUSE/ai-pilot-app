// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-17. See MODIFICATIONS.md.
package cc.claudegpt.aipilot.workspace

import org.junit.Assert.assertEquals
import org.junit.Test

class WorkspaceAbiTest {
    @Test fun arm64DeviceRunning32BitApkSelectsArmv7() {
        val deviceAbis = arrayOf("arm64-v8a", "armeabi-v7a", "armeabi")
        assertEquals("armeabi-v7a", WorkspacePlugin.runtimeAbi(false, deviceAbis))
        assertEquals("arm64-v8a", WorkspacePlugin.runtimeAbi(true, deviceAbis))
    }

    @Test fun native32BitDeviceAndX86EmulatorKeepTheirAbi() {
        assertEquals("armeabi-v7a", WorkspacePlugin.runtimeAbi(false, arrayOf("armeabi-v7a", "armeabi")))
        assertEquals("x86_64", WorkspacePlugin.runtimeAbi(true, arrayOf("x86_64", "x86")))
    }

    @Test fun unsupportedRuntimeDoesNotSelectAnIncompatibleRootfs() {
        assertEquals("", WorkspacePlugin.runtimeAbi(false, arrayOf("x86_64", "x86")))
        assertEquals("", WorkspacePlugin.runtimeAbi(false, arrayOf("arm64-v8a")))
        assertEquals("", WorkspacePlugin.runtimeAbi(true, emptyArray()))
    }
}
