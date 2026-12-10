package io.github.garth.joseph

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SafeAreaTest {
    @Test
    fun `a WebView from version 136 tells the page where the bars are`() {
        assertTrue(SafeArea.reported("136.0.7103.60"))
        assertTrue(SafeArea.reported("157.0.8103.78"))
        assertTrue(SafeArea.reported("1000.0.0.1"))
    }

    @Test
    fun `an older WebView does not`() {
        assertFalse(SafeArea.reported("135.0.7049.111"))
        assertFalse(SafeArea.reported("120.0.6099.230"))
    }

    @Test
    fun `a version that cannot be read counts as an old one`() {
        assertFalse(SafeArea.reported(null))
        assertFalse(SafeArea.reported(""))
        assertFalse(SafeArea.reported("dev"))
        assertFalse(SafeArea.reported("unknown.1"))
    }
}
