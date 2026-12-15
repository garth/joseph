package io.github.garth.joseph

/**
 * How long the app waits before it tries the server again: a second
 * after the first failure and longer after each one, up to five minutes,
 * so that a phone away from its network for a day does not spend the day
 * trying. Each wait is varied a little by [spread], a number from 0 up to
 * 1, so that tries do not fall into step with anything.
 */
class Backoff(private val spread: () -> Double = Math::random) {
    private var failures = 0

    /** The wait before the next try, in milliseconds. */
    fun next(): Long {
        val base = STEPS[minOf(failures, STEPS.size - 1)]
        failures++
        return (base * (0.8 + 0.4 * spread())).toLong()
    }

    /** A try worked, or there is new reason to think one will. */
    fun reset() {
        failures = 0
    }

    private companion object {
        val STEPS = longArrayOf(1_000, 2_000, 5_000, 15_000, 30_000, 60_000, 120_000, 300_000)
    }
}
