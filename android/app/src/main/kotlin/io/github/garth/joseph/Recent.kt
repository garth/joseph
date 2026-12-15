package io.github.garth.joseph

/**
 * The numbers of the notifications the app showed last, so that one the
 * server sends a second time is not shown a second time. The server
 * sends a notification again when it did not hear the app's
 * acknowledgement, which can be lost with the connection, and by then
 * the user may have swiped the first one away. Nothing here needs
 * Android.
 *
 * It is kept as text, the numbers with commas between them, oldest
 * first, which is how the app's preferences store it.
 */
class Recent(text: String?, private val limit: Int = 64) {
    private val ids = ArrayDeque(
        text.orEmpty().split(',').mapNotNull { it.trim().toLongOrNull() }.takeLast(limit)
    )

    /** Whether the notification numbered [id] has been shown. */
    operator fun contains(id: Long): Boolean = id in ids

    /** Notes that [id] has been shown. The oldest are forgotten past the limit. */
    fun add(id: Long) {
        if (id in ids) return
        ids.addLast(id)
        while (ids.size > limit) ids.removeFirst()
    }

    override fun toString(): String = ids.joinToString(",")
}
