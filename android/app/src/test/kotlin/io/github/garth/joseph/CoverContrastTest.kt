package io.github.garth.joseph

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import kotlin.math.pow

/**
 * The words on the screen over the lock screen (the assistant's cover in
 * MainActivity) are read at a glance, so their colour on the cover's must
 * pass WCAG 2.1 AA for normal text (4.5:1), in the light theme and the
 * dark. Gradle runs the unit tests from the app's folder, so the colours
 * are read from its resources as they are.
 */
class CoverContrastTest {
    private fun colours(folder: String): Map<String, String> {
        val file = File("src/main/res/$folder/colors.xml")
        val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).getElementsByTagName("color")
        return (0 until nodes.length).associate { i ->
            val node = nodes.item(i)
            node.attributes.getNamedItem("name").nodeValue to node.textContent.trim()
        }
    }

    // WCAG 2.1's relative luminance of an opaque #rrggbb colour.
    private fun luminance(hex: String): Double {
        require(Regex("#[0-9a-fA-F]{6}").matches(hex)) { "not an opaque #rrggbb colour: $hex" }
        val (r, g, b) = (0..2).map { i ->
            val c = hex.substring(1 + i * 2, 3 + i * 2).toInt(16) / 255.0
            if (c <= 0.04045) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
        }
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private fun contrast(a: String, b: String): Double {
        val (light, dark) = listOf(luminance(a), luminance(b)).sortedDescending()
        return (light + 0.05) / (dark + 0.05)
    }

    @Test
    fun theFormulaMatchesWcagsOwnFigures() {
        assertTrue(contrast("#000000", "#ffffff") in 20.99..21.01)
        assertTrue(contrast("#777777", "#ffffff") in 4.47..4.49)
    }

    @Test
    fun theCoversWordsPassAaInBothThemes() {
        val day = colours("values")
        val night = day + colours("values-night")
        for ((name, theme) in listOf("light" to day, "dark" to night)) {
            val ink = theme.getValue("cover_ink")
            val surface = theme.getValue("surface")
            val ratio = contrast(ink, surface)
            assertTrue("$name: $ink on $surface is only %.2f:1".format(ratio), ratio >= 4.5)
        }
    }

    // Android lays a dark layer over the screen under its prompt.
    private fun dimmed(hex: String, black: Double): String =
        "#" + (0..2).joinToString("") { i ->
            "%02x".format((hex.substring(1 + i * 2, 3 + i * 2).toInt(16) * (1 - black)).toInt())
        }

    @Test
    fun theWordsUnderAndroidsPromptCanBeReadWhenItDimsThem() {
        val day = colours("values")
        val night = day + colours("values-night")
        for ((name, theme) in listOf("light" to day, "dark" to night)) {
            val ink = theme.getValue("cover_prompt_ink")
            val ground = theme.getValue("cover_prompt")
            assertTrue("$name, not dimmed", contrast(ink, ground) >= 15)
            // The words are large, for which WCAG asks 3:1.
            val half = contrast(dimmed(ink, 0.5), dimmed(ground, 0.5))
            assertTrue("$name, half dimmed: %.2f:1".format(half), half >= 4.5)
        }
    }
}
