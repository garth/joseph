package io.github.garth.joseph

/**
 * When the phone gave Joseph its location in the last hour, so that the
 * phone itself gives it only so often, whatever the server asks: at
 * least [every] milliseconds apart, and [hourly] times in an hour at
 * most. The server keeps tighter limits of its own, and these are what
 * hold if it ever fails to. Nothing here needs Android, and no place is
 * kept, only the times.
 *
 * It is kept as text, the times in milliseconds with commas between
 * them, which is how the app's preferences store it.
 */
class Reads(text: String?, private val every: Long = EVERY, private val hourly: Int = HOURLY) {
    private val times = text.orEmpty().split(',').mapNotNull { it.trim().toLongOrNull() }.toMutableList()

    // A time later than now is from before the phone's clock was set back.
    private fun recent(now: Long): List<Long> = times.filter { it > now - HOUR && it <= now }

    /** Whether the location may be given at [now]. */
    fun allows(now: Long): Boolean {
        val recent = recent(now)
        val last = recent.maxOrNull()
        return recent.size < hourly && (last == null || now - last >= every)
    }

    /** Notes that it was given at [now], and answers how many times that makes in the last hour. */
    fun add(now: Long): Int {
        val recent = recent(now) + now
        times.clear()
        times += recent
        return recent.size
    }

    override fun toString(): String = times.joinToString(",")

    companion object {
        const val EVERY = 30_000L
        const val HOURLY = 12
        private const val HOUR = 3_600_000L
    }
}
