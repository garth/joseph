package io.github.garth.joseph

import org.json.JSONObject
import java.security.MessageDigest
import java.util.Base64

/**
 * The proof that the phone is unlocked when the assistant gesture's words
 * are sent (`Joseph.Phone.Unlock` on the server, assets/js/assist.js in
 * the page).
 *
 * The server gives the page a nonce with the words it wrote down. When
 * the page is about to send them it asks the app, with `unlock-proof`,
 * for a signature over [signed], made with [UnlockKey], which Android
 * lets the app use only while the phone is unlocked. The page sends the
 * signature with the message, and the server takes the message only if
 * the signature is that key's, over its own nonce and the words that
 * arrived.
 *
 * Any page of the server can ask for a signature. One is worth something
 * only with a nonce the server gave this phone, once, and says only that
 * the phone was unlocked when those words were about to go.
 *
 * Nothing here needs Android, so it is tested on its own.
 */
object UnlockProof {
    /** What a signature is made over begins with this, on both sides. */
    private const val DOMAIN = "joseph-unlock-v1"

    // The server's nonce is 32 random bytes in URL-safe Base64. Anything
    // that is not of those letters is not one of its nonces.
    private val NONCE = Regex("[A-Za-z0-9_-]{16,128}")

    /** How long the app waits before it looks once more: Android and the Keystore can each hear of an unlock a moment late. */
    const val RETRY_MS = 400L

    /**
     * The bytes signed for the server's [nonce] and the words in [text],
     * at the server the app was built for ([origin]). The server builds
     * the same (`Joseph.Phone.Unlock.signed/3`). The words go in as their
     * SHA-256, in Base64, so that a signature made for one message is
     * none for another.
     */
    fun signed(origin: String, nonce: String, text: String): ByteArray {
        val digest = MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
        return "$DOMAIN\n$origin\n$nonce\n${Base64.getEncoder().encodeToString(digest)}".toByteArray(Charsets.UTF_8)
    }

    /**
     * Whether the phone is open in the user's hand: not [locked], and with
     * its screen on ([interactive]). After the power button Android goes on
     * calling the phone unlocked for a while, seconds or minutes by the
     * user's settings, and the app hears of the screen late, so words
     * about to go ask this of Android itself.
     */
    fun inUse(locked: Boolean, interactive: Boolean): Boolean = !locked && interactive

    /**
     * A signature from [sign], which is only asked for while [locked]
     * says the phone is not, or null. The page asks the moment the lock
     * screen goes, when Android may still call the phone locked, so a
     * locked phone and a refusal by the key are both looked at once
     * more, after [pause]. A phone with its screen off counts as locked
     * ([inUse]).
     */
    fun prove(locked: () -> Boolean, sign: () -> ByteArray?, pause: () -> Unit): ByteArray? {
        if (!locked()) sign()?.let { return it }
        pause()
        return if (locked()) null else sign()
    }

    /** What a page asked to have signed. [id] is the page's own number for the question, which the answer repeats. */
    data class Asked(val id: Long, val nonce: String, val text: String)

    /** Reads a page's `unlock-proof`, or null when it is not one the app can answer. */
    fun asked(message: JSONObject): Asked? {
        val id = (message.opt("id") as? Number)?.toLong() ?: return null
        val nonce = message.opt("nonce") as? String ?: return null
        val text = message.opt("text") as? String ?: return null
        if (!NONCE.matches(nonce) || text.isEmpty()) return null
        return Asked(id, nonce, text)
    }

    /** The answer to the page's question numbered [id]: the [signature] and the [origin] it was made for. */
    fun answer(id: Long, origin: String, signature: ByteArray): JSONObject =
        JSONObject()
            .put("type", "unlock-proof")
            .put("id", id)
            .put("origin", origin)
            .put("signature", Base64.getEncoder().encodeToString(signature))

    /** That the app could not sign for the question numbered [id]: the phone is locked, or it has no key. */
    fun failed(id: Long): JSONObject =
        JSONObject().put("type", "unlock-proof").put("id", id).put("failed", true)

    /**
     * What the page is told of an unlock it asked for, once the lock
     * screen has gone. Only a phone that asked the user for a PIN, a
     * pattern, a password or a fingerprint was `locked`. A lock screen
     * that a swipe dismisses, or that a trusted place or watch holds
     * open, was `open`: nothing showed that the user is the one holding
     * the phone. The page counts down before it sends, whichever it was.
     */
    fun was(deviceLocked: Boolean): String = if (deviceLocked) "locked" else "open"

    /**
     * What the page is told of a phone that has nothing to dismiss: `open`
     * only when the lock screen is not up ([keyguardLocked]). The phone
     * can lock again while the page waits, without the app hearing of it.
     * An answer that comes then is not shown, and `answer` tells the page
     * so. An unlock the user cancelled says nothing of an answer, since
     * one that is on the screen stays there.
     */
    fun open(keyguardLocked: Boolean): JSONObject =
        if (keyguardLocked) JSONObject().put("type", "unlock-failed").put("answer", true)
        else JSONObject().put("type", "unlocked").put("was", "open")

    /** What the page is told when the user did not unlock the phone. */
    fun cancelled(): JSONObject = JSONObject().put("type", "unlock-failed")

    /**
     * Whether the page is told that the gesture came to a locked phone,
     * which is when it asks the server for a quick answer before an
     * unlock: the app is showing over the lock screen ([overLock]) and
     * Android wants the user to authenticate ([deviceLocked]).
     */
    fun locked(overLock: Boolean, deviceLocked: Boolean): Boolean = overLock && deviceLocked
}
