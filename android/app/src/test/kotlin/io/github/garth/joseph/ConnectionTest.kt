package io.github.garth.joseph

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Test

class ConnectionTest {
    @After
    fun off() = Connection.set(Connection.State.OFF)

    @Test
    fun theTimeTheConnectionWasLostIsKeptUntilItIsBack() {
        Connection.set(Connection.State.CONNECTING, now = 1)
        Connection.set(Connection.State.CONNECTED, now = 2)
        assertEquals(0, Connection.lostAt)

        Connection.set(Connection.State.WAITING, now = 10)
        assertEquals(10, Connection.lostAt)

        // Later tries do not move it.
        Connection.set(Connection.State.CONNECTING, now = 20)
        Connection.set(Connection.State.WAITING, now = 30)
        assertEquals(10, Connection.lostAt)

        Connection.set(Connection.State.CONNECTING, now = 40)
        Connection.set(Connection.State.CONNECTED, now = 50)
        assertEquals(0, Connection.lostAt)
    }

    @Test
    fun aConnectionThatNeverOpenedCountsFromItsFirstFailure() {
        Connection.set(Connection.State.CONNECTING, now = 1)
        Connection.set(Connection.State.WAITING, now = 5)
        assertEquals(5, Connection.lostAt)
    }

    @Test
    fun listenersHearEachChangeOnce() {
        var heard = 0
        val listener = { heard++; Unit }
        Connection.listen(listener)
        Connection.set(Connection.State.CONNECTING)
        Connection.set(Connection.State.CONNECTING)
        Connection.set(Connection.State.CONNECTED)
        Connection.unlisten(listener)
        Connection.set(Connection.State.WAITING)
        assertEquals(2, heard)
    }
}
