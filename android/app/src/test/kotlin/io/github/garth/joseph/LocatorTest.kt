package io.github.garth.joseph

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LocatorTest {
    private val fix = Locator.Fix(51.5074, -0.1278, 12.5f, 1_797_300_000_000L, "fused")

    /** A phone that does what the test says, and notes the order of what happens on it. */
    private class Phone : Locator.Phone, Locator.Store {
        var problem: String? = null
        var canSay = true
        val events = mutableListOf<String>()
        var searches = 0
        var stopped = 0
        var counts = mutableListOf<Int>()
        private var then: ((Locator.Fix?) -> Unit)? = null
        override var reads: String? = null

        override fun problem(): String? = problem

        override fun find(then: (Locator.Fix?) -> Unit): () -> Unit {
            searches++
            this.then = then
            return { stopped++ }
        }

        override fun say(count: Int): Boolean {
            if (!canSay) return false
            counts += count
            events += "shown"
            return true
        }

        /** Android hands over what it found. */
        fun found(fix: Locator.Fix?) {
            val then = this.then
            this.then = null
            then?.invoke(fix)
        }
    }

    /** A connection that keeps what it was sent. */
    private class Asker(private val phone: Phone) : Locator.Asker {
        var live = true
        val sent = mutableListOf<JSONObject>()

        override fun live(): Boolean = live

        override fun send(text: String) {
            phone.events += "sent"
            sent += JSONObject(text)
        }
    }

    private var clock = 1_797_300_000_000L
    private val phone = Phone()
    private val locator = Locator(phone, phone) { clock }

    @Test
    fun aFixIsShownToTheUserAndThenSent() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        assertEquals(1, phone.searches)
        assertTrue(asker.sent.isEmpty())

        phone.found(fix)
        assertEquals(listOf("shown", "sent"), phone.events)
        val answer = asker.sent.single()
        assertEquals("location", answer.getString("type"))
        assertEquals("a", answer.getString("id"))
        assertEquals(51.5074, answer.getDouble("latitude"), 0.0)
        assertEquals(-0.1278, answer.getDouble("longitude"), 0.0)
        assertFalse(answer.has("error"))
        assertEquals(listOf(1), phone.counts)
    }

    @Test
    fun withTheSwitchOffOrAPermissionMissingAndroidIsNotAsked() {
        for (problem in listOf("off", "permission", "background", "notifications", "disabled")) {
            val asker = Asker(phone)
            phone.problem = problem
            locator.ask("a", asker)
            assertEquals(problem, asker.sent.single().getString("error"))
            assertFalse(asker.sent.single().has("latitude"))
        }
        assertEquals(0, phone.searches)
        assertTrue(phone.counts.isEmpty())
        assertNull(phone.reads)
    }

    @Test
    fun turnedOffWhileAndroidLooksTheSearchStopsAndNothingIsSent() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        locator.off()
        assertEquals(1, phone.stopped)
        assertEquals("off", asker.sent.single().getString("error"))

        // A fix that Android hands over all the same goes nowhere.
        phone.found(fix)
        assertEquals(1, asker.sent.size)
        assertTrue(phone.counts.isEmpty())
        assertNull(phone.reads)
    }

    @Test
    fun aSwitchThatWentOffUnnoticedIsSeenBeforeTheFixIsSent() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        phone.problem = "off"
        phone.found(fix)
        assertEquals("off", asker.sent.single().getString("error"))
        assertFalse(asker.sent.single().has("latitude"))
        assertTrue(phone.counts.isEmpty())
    }

    @Test
    fun aFixThatCannotBeShownToTheUserIsNotSent() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        phone.canSay = false
        phone.found(fix)
        assertEquals("notifications", asker.sent.single().getString("error"))
        assertFalse(asker.sent.single().has("latitude"))
        // It was not read, so it does not count as a read.
        assertNull(phone.reads)
    }

    @Test
    fun requestsThatComeWhileAndroidLooksAreAnsweredByTheOneFix() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        locator.ask("b", asker)
        locator.ask("c", asker)
        assertEquals(1, phone.searches)

        phone.found(fix)
        assertEquals(listOf("a", "b", "c"), asker.sent.map { it.getString("id") })
        assertTrue(asker.sent.all { it.has("latitude") })
        // One read, shown once.
        assertEquals(listOf(1), phone.counts)
    }

    @Test
    fun onlySoManyRequestsWaitForOneFix() {
        val asker = Asker(phone)
        repeat(Locator.MOST_WAITING + 2) { locator.ask("r$it", asker) }
        assertEquals(2, asker.sent.size)
        assertTrue(asker.sent.all { it.getString("error") == "too_often" })
        assertEquals(1, phone.searches)
    }

    @Test
    fun aRequestOnANewConnectionIsAnsweredThereAndOneWhoseConnectionWentIsDropped() {
        val old = Asker(phone)
        val new = Asker(phone)
        locator.ask("a", old)
        // The phone connects again while Android looks, and the server asks again.
        old.live = false
        locator.ask("b", new)
        assertEquals(1, phone.searches)

        phone.found(fix)
        assertTrue(old.sent.isEmpty())
        assertEquals("b", new.sent.single().getString("id"))
        assertTrue(new.sent.single().has("latitude"))
    }

    @Test
    fun withNobodyLeftToAnswerNothingWasReadAndNothingIsShown() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        asker.live = false
        phone.found(fix)
        assertTrue(asker.sent.isEmpty())
        assertTrue(phone.events.isEmpty())
        assertNull(phone.reads)
    }

    @Test
    fun noFixInTimeIsSaidAndIsNoRead() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        phone.found(null)
        assertEquals("timeout", asker.sent.single().getString("error"))
        assertTrue(phone.counts.isEmpty())

        // The next request looks again.
        locator.ask("b", asker)
        assertEquals(2, phone.searches)
    }

    @Test
    fun thePhoneGivesItsLocationOnlySoOftenAndCountsEachRead() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        phone.found(fix)

        // Asked again at once, Android is not asked.
        clock += 1_000
        locator.ask("b", asker)
        assertEquals("too_often", asker.sent.last().getString("error"))
        assertEquals(1, phone.searches)

        clock += Reads.EVERY
        locator.ask("c", asker)
        phone.found(fix)
        assertTrue(asker.sent.last().has("latitude"))
        // The second read says it is the second.
        assertEquals(listOf(1, 2), phone.counts)

        // Twelve in an hour and no more.
        repeat(Reads.HOURLY - 2) {
            clock += Reads.EVERY
            locator.ask("d$it", asker)
            phone.found(fix)
        }
        assertEquals(Reads.HOURLY, phone.counts.last())
        clock += Reads.EVERY
        locator.ask("e", asker)
        assertEquals("too_often", asker.sent.last().getString("error"))
        assertEquals(Reads.HOURLY, phone.searches)
    }

    @Test
    fun whenTheServiceGoesTheSearchStopsAndNobodyIsAnswered() {
        val asker = Asker(phone)
        locator.ask("a", asker)
        locator.stop()
        assertEquals(1, phone.stopped)
        phone.found(fix)
        assertTrue(asker.sent.isEmpty())
        assertTrue(phone.events.isEmpty())
    }

    @Test
    fun aPhoneThatAnswersAtOnceLeavesNothingToStop() {
        val quick = object : Locator.Phone, Locator.Store {
            var stopped = 0
            override var reads: String? = null
            override fun problem(): String? = null
            override fun find(then: (Locator.Fix?) -> Unit): () -> Unit {
                then(null)
                return { stopped++ }
            }
            override fun say(count: Int): Boolean = true
        }
        val locator = Locator(quick, quick) { clock }
        val asker = Asker(phone)
        locator.ask("a", asker)
        assertEquals("timeout", asker.sent.single().getString("error"))
        locator.off()
        assertEquals(0, quick.stopped)
    }
}
