package io.github.garth.joseph

import org.json.JSONException
import org.json.JSONObject
import java.util.Base64

/**
 * What the app and the server say to each other over the app's own
 * websocket (`JosephWeb.AppSocket` on the server, which has the whole
 * protocol in its documentation). Nothing here needs Android, so it is
 * tested on its own.
 *
 * The server speaks first, with a challenge. The app answers with its
 * public key and a signature over [signed], made with that key, which
 * the settings page enrolled. The server says `ready`, and which device
 * the key is enrolled for: the app never names one. After that the
 * server sends notifications to show and to clear, each with a number,
 * and the app answers each with [ack].
 */
object Protocol {
    /** Where the websocket is, on the server the app was built for. */
    const val PATH = "/app/socket"

    /**
     * The server's close when the device is unknown or logged out, has no
     * key, or the signature was not its key's. The key is no use any more.
     */
    const val REFUSED = 4001

    /** The reason given with [REFUSED] when another device logged this one out. */
    const val LOGGED_OUT_ELSEWHERE = "logged out elsewhere"

    /** What a signature is made over begins with this, on both sides. */
    private const val DOMAIN = "joseph-app-auth-v1"

    /** The websocket's address. OkHttp takes an http or https address for one. */
    fun address(origin: String): String = origin + PATH

    /**
     * The bytes signed to answer the challenge [nonce] at the server the
     * app reaches at [origin]. The server builds the same
     * (`Joseph.Phone.signed/2`). The origin is in them so that an answer
     * given to one server is no answer at another.
     */
    fun signed(origin: String, nonce: String): ByteArray =
        "$DOMAIN\n$origin\n$nonce".toByteArray(Charsets.UTF_8)

    /** A message from the server. */
    sealed interface Message {
        /** The first: a random value to sign. */
        data class Challenge(val nonce: String) : Message

        /** The signature passed, and the connection is open, as [device]'s. */
        data class Ready(val device: String?) : Message

        /**
         * A notification to show. One with the same [tag] replaces an
         * earlier one. [category] is `message`, `permission` or `test`,
         * and [url] is the page a press opens, a path on the server.
         */
        data class Notify(
            val id: Long,
            val tag: String,
            val category: String,
            val title: String,
            val body: String,
            val url: String,
        ) : Message

        /** Clears the notification with [tag], every one of [category], or with [all] every one there is. */
        data class Dismiss(val id: Long, val tag: String?, val category: String?, val all: Boolean = false) : Message

        /**
         * The server wants something of the app now: [what] is `adb` for
         * where adb is reached, `location` for where the phone is, or
         * `weather` for about where it is, for a question about the
         * weather. The last two come with an [id] that the answer repeats.
         */
        data class Ask(val what: String, val id: String? = null) : Message

        /** Anything this version does not know, which is passed over. */
        data object Other : Message
    }

    fun read(text: String): Message {
        val message = try {
            JSONObject(text)
        } catch (_: JSONException) {
            return Message.Other
        }
        return when (message.optString("type")) {
            "challenge" -> {
                val nonce = message.optString("nonce")
                if (nonce.isEmpty()) Message.Other else Message.Challenge(nonce)
            }
            "ready" -> Message.Ready(text(message, "device"))
            "notify" -> {
                val id = message.optLong("id", -1)
                val tag = text(message, "tag")
                val title = text(message, "title")
                if (id < 0 || tag == null || title == null) {
                    Message.Other
                } else {
                    Message.Notify(
                        id = id,
                        tag = tag,
                        category = text(message, "category") ?: "message",
                        title = title,
                        body = text(message, "body") ?: "",
                        url = text(message, "url") ?: "/",
                    )
                }
            }
            "dismiss" -> {
                val id = message.optLong("id", -1)
                val tag = text(message, "tag")
                val category = text(message, "category")
                val all = message.opt("all") == true
                if (id < 0 || (tag == null && category == null && !all)) {
                    Message.Other
                } else {
                    Message.Dismiss(id, tag, category, all)
                }
            }
            "ask" -> text(message, "what")?.let { Message.Ask(it, text(message, "id")) } ?: Message.Other
            else -> Message.Other
        }
    }

    /**
     * Where adb is reached on the phone: its tailnet [address], the [port]
     * and its [kind] ([AdbProbe.TLS] or [AdbProbe.TCP]). With no port, or
     * no address to reach it at, it says the phone found none.
     */
    fun adb(address: String?, port: Int?, kind: String?): String {
        val message = JSONObject().put("type", "adb")
        return if (address == null || port == null || kind == null) {
            message.put("port", JSONObject.NULL).toString()
        } else {
            message.put("address", address).put("port", port).put("kind", kind).toString()
        }
    }

    /**
     * How the phone's screen lock stands: whether it has one that asks
     * for a PIN, a pattern or a password ([secure]), and the public half
     * of the key that works only while the phone is unlocked ([key],
     * from [UnlockKey]), left out when the app has none.
     */
    fun lock(key: ByteArray?, secure: Boolean): String {
        val message = JSONObject().put("type", "lock").put("secure", secure)
        if (key != null) message.put("key", Base64.getEncoder().encodeToString(key))
        return message.toString()
    }

    /** Whether the user has let Joseph ask where the phone is. */
    fun state(location: Boolean): String =
        JSONObject().put("type", "state").put("location", location).toString()

    /**
     * Where the phone is, in answer to the request numbered [id]:
     * degrees, the accuracy in metres when the phone gives one, when the
     * fix was made in milliseconds, and what made it.
     */
    fun location(id: String, latitude: Double, longitude: Double, accuracy: Float?, time: Long, provider: String?): String =
        JSONObject()
            .put("type", "location")
            .put("id", id)
            .put("latitude", latitude)
            .put("longitude", longitude)
            .put("accuracy", accuracy?.toDouble() ?: JSONObject.NULL)
            .put("time", time)
            .put("provider", provider ?: JSONObject.NULL)
            .toString()

    /**
     * About where the phone is ([Nearby]), in answer to the request for
     * the weather numbered [id]: degrees, already rounded, and when it was
     * there in milliseconds.
     */
    fun nearby(id: String, latitude: Double, longitude: Double, time: Long): String =
        JSONObject()
            .put("type", "location")
            .put("id", id)
            .put("latitude", latitude)
            .put("longitude", longitude)
            .put("time", time)
            .toString()

    /** That the phone has no fix to give for the request numbered [id], and why ([Where.Problem]). */
    fun noLocation(id: String, reason: String): String =
        JSONObject().put("type", "location").put("id", id).put("error", reason).toString()

    // A member that is text and not empty. JSON's null is not text.
    private fun text(message: JSONObject, name: String): String? =
        (message.opt(name) as? String)?.ifEmpty { null }

    /**
     * Says the app has the notification or dismissal numbered [id]. With
     * [shown] false it could not show the notification, as when Android
     * does not let it, and the server then keeps nothing for it.
     */
    fun ack(id: Long, shown: Boolean = true): String {
        val message = JSONObject().put("type", "ack").put("id", id)
        if (!shown) message.put("shown", false)
        return message.toString()
    }

    /**
     * The answer to a challenge: the app's [publicKey], as it was
     * enrolled, the [origin] it reaches the server at, and its
     * [signature] over [signed].
     */
    fun auth(publicKey: ByteArray, origin: String, signature: ByteArray, app: String): String =
        JSONObject()
            .put("type", "auth")
            .put("key", Base64.getEncoder().encodeToString(publicKey))
            .put("origin", origin)
            .put("signature", Base64.getEncoder().encodeToString(signature))
            .put("app", app)
            .toString()

    /** What the app does when its connection has ended. */
    enum class After {
        /** Another device logged this one out: forget the key, stop and warn the user. */
        LOGGED_OUT_ELSEWHERE,

        /** The server refused the key for another reason, or did not say: forget it and stop. */
        FORGET,

        /** Anything else, a network that went or a server that restarted: try again. */
        RETRY,
    }

    /**
     * [code] is the websocket's close code, or null when it ended without
     * one, and [reason] the server's words with it.
     */
    fun after(code: Int?, reason: String? = null): After = when {
        code != REFUSED -> After.RETRY
        reason == LOGGED_OUT_ELSEWHERE -> After.LOGGED_OUT_ELSEWHERE
        else -> After.FORGET
    }
}
