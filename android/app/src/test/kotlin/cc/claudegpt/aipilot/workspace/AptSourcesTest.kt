// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-22. See MODIFICATIONS.md.
package cc.claudegpt.aipilot.workspace

import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Test

class AptSourcesTest {
    @Test
    fun rewritesArm64ToUbuntuPorts() {
        val text = RootfsPatcher.rewriteUbuntuSources(
            "https://mirrors.example.com/ubuntu-mirror/",
            "noble",
            "arm64",
        )
        assertTrue(text.contains("URIs: https://mirrors.example.com/ubuntu-mirror/ubuntu-ports/"))
        assertTrue(text.contains("Suites: noble noble-updates noble-backports"))
        assertTrue(text.contains("Suites: noble-security"))
        assertFalse(text.contains("/ubuntu/"))
    }

    @Test
    fun rewritesAmd64ToUbuntuArchive() {
        val text = RootfsPatcher.rewriteUbuntuSources(
            "https://mirrors.example.com/ubuntu-mirror",
            "noble",
            "amd64",
        )
        assertTrue(text.contains("URIs: https://mirrors.example.com/ubuntu-mirror/ubuntu/"))
        assertTrue(text.contains("Suites: noble noble-updates noble-backports"))
        assertTrue(text.contains("Suites: noble-security"))
        assertFalse(text.contains("ubuntu-ports"))
    }
}
