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
 * device and a signature over [signed], made with the key the settings
 * page enrolled for that device, and the server says `ready`.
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
     * The bytes signed to answer the challenge [nonce] as [device]. The
     * server builds the same (`Joseph.Phone.signed/2`).
     */
    fun signed(device: String, nonce: String): ByteArray =
        "$DOMAIN\n$device\n$nonce".toByteArray(Charsets.UTF_8)

    /** A message from the server. */
    sealed interface Message {
        /** The first: a random value to sign. */
        data class Challenge(val nonce: String) : Message

        /** The signature passed, and the connection is open. */
        data object Ready : Message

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
            "ready" -> Message.Ready
            else -> Message.Other
        }
    }

    /** The answer to a challenge: who the app is, and its [signature] over [signed]. */
    fun auth(device: String, signature: ByteArray, app: String): String =
        JSONObject()
            .put("type", "auth")
            .put("device", device)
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
