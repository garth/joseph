package io.github.garth.joseph

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NearbyTest {
    private class Phone : Nearby.Phone {
        var barred: String? = null
        var last: Nearby.Place? = null
        var looks = 0
        var stopped = 0
        var then: ((Nearby.Place?) -> Unit)? = null

        override fun barred(): String? = barred

        override fun last(): Nearby.Place? = last

        override fun look(then: (Nearby.Place?) -> Unit): () -> Unit {
            looks++
            this.then = then
            return { stopped++ }
        }
    }

    private class Asker : Locator.Asker {
        var live = true
        val sent = mutableListOf<JSONObject>()

        override fun live(): Boolean = live

        override fun send(text: String) {
            sent += JSONObject(text)
        }
    }

    private var elapsed = 1_000L
    private val leave = Nearby.Leave { elapsed }
    private val phone = Phone()
    private val nearby = Nearby(phone, leave) { 1_797_300_000_000L }
    private val asker = Asker()
    private val here = Nearby.Place(51.507412, -0.127758, 60_000)

    private fun error(): String? = asker.sent.single().optString("error").ifEmpty { null }

    @Test
    fun aRecentPlaceIsGivenAtOnceRoundedAndWithNothingMore() {
        leave.given()
        phone.last = here
        nearby.ask("r-1", asker)

        val answer = asker.sent.single()
        assertEquals(setOf("type", "id", "latitude", "longitude", "time"), answer.keys().asSequence().toSet())
        assertEquals("location", answer.getString("type"))
        assertEquals("r-1", answer.getString("id"))
        assertEquals(51.51, answer.getDouble("latitude"), 0.0)
        assertEquals(-0.13, answer.getDouble("longitude"), 0.0)
        assertEquals(1_797_299_940_000L, answer.getLong("time"))
        assertEquals(0, phone.looks)
    }

    @Test
    fun anOldPlaceIsNotUsedAndTheSearchIs() {
        leave.given()
        phone.last = here.copy(age = Nearby.RECENT_MS + 1)
        nearby.ask("r-1", asker)
        assertTrue(asker.sent.isEmpty())

        phone.then!!(Nearby.Place(48.8566, 2.3522, 0))
        assertEquals(48.86, asker.sent.single().getDouble("latitude"), 0.0)
    }

    @Test
    fun nothingFoundInTimeIsATimeout() {
        leave.given()
        nearby.ask("r-1", asker)
        phone.then!!(null)
        assertEquals("timeout", error())
    }

    @Test
    fun withoutTheGestureNothingIsGivenOrLookedFor() {
        phone.last = here
        nearby.ask("r-1", asker)
        assertEquals("unavailable", error())
        assertEquals(0, phone.looks)
    }

    @Test
    fun whenTheAppHasLeftTheLockScreenNothingIsGiven() {
        phone.last = here
        leave.given()
        leave.over()
        nearby.ask("r-1", asker)
        assertEquals("unavailable", error())
    }

    @Test
    fun theGestureCountsForAShortTimeAndAFewReads() {
        leave.given()
        elapsed += Nearby.Leave.LONGEST_MS
        assertTrue(leave.stands())
        elapsed += 1
        assertFalse(leave.stands())

        leave.given()
        phone.last = here
        repeat(Nearby.Leave.READS + 1) { nearby.ask("r-$it", asker) }
        assertEquals(Nearby.Leave.READS, asker.sent.count { it.has("latitude") })
        assertEquals("unavailable", asker.sent.last().getString("error"))
    }

    @Test
    fun whatStandsInTheWayIsSaid() {
        leave.given()
        phone.last = here
        for (word in listOf("off", "permission", "disabled")) {
            asker.sent.clear()
            phone.barred = word
            nearby.ask("r-1", asker)
            assertEquals(word, error())
        }
        assertEquals(0, phone.looks)
    }

    @Test
    fun aSwitchTurnedOffWhileAndroidLooksIsObeyed() {
        leave.given()
        nearby.ask("r-1", asker)
        phone.barred = "off"
        phone.then!!(here)
        assertEquals("off", error())
    }

    @Test
    fun turnedOffTheSearchStopsAndALateFindIsDropped() {
        leave.given()
        nearby.ask("r-1", asker)
        nearby.off()
        assertEquals(1, phone.stopped)
        assertEquals("off", error())
        phone.then!!(here)
        assertEquals(1, asker.sent.size)
    }

    @Test
    fun aConnectionThatHasGoneIsNotAnswered() {
        leave.given()
        nearby.ask("r-1", asker)
        asker.live = false
        phone.then!!(here)
        assertTrue(asker.sent.isEmpty())
    }

    @Test
    fun oneIsLookedForAtATime() {
        leave.given()
        nearby.ask("r-1", asker)
        nearby.ask("r-2", asker)
        assertEquals(1, phone.looks)
        assertEquals("too_often", asker.sent.single().getString("error"))
        phone.then!!(here)
        assertEquals("r-1", asker.sent.last().getString("id"))
    }
}
