package io.github.garth.joseph

import org.junit.Assert.assertNull
import org.junit.Test
import java.net.URISyntaxException

class LinksTest {
    @Test
    fun `an intent link Android cannot read is dropped, whatever Android throws`() {
        // What Intent.parseUri throws for `i.n=abc`, `flags=x`, a broken
        // escape and a malformed link.
        for (error in listOf(
            NumberFormatException("For input string: \"abc\""),
            IllegalArgumentException("bad escape"),
            IndexOutOfBoundsException(),
            URISyntaxException("intent:x", "illegal Intent URI format"),
        )) {
            assertNull(error.toString(), Links.parse("intent:#Intent;i.n=abc;end") { throw error })
        }
    }
}
