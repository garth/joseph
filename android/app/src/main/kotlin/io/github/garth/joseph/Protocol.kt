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
 * the key is enrolled for: the app never names one.
 */
object Protocol {
    /** Where the websocket is, on the server the app was built for. */
    const val PATH = "/app/socket"

    /**
     * The server's close when the device is unknown or logged out, has no
     * key, or the signature was not its key's. The key is no use any more.
     */
    const val REFUSED = 4001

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
            "ready" -> Message.Ready((message.opt("device") as? String)?.ifEmpty { null })
            else -> Message.Other
        }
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
        /** The server refused the key: forget it and stop. */
        FORGET,

        /** Anything else, a network that went or a server that restarted: try again. */
        RETRY,
    }

    /** [code] is the websocket's close code, or null when it ended without one. */
    fun after(code: Int?): After = if (code == REFUSED) After.FORGET else After.RETRY
}
