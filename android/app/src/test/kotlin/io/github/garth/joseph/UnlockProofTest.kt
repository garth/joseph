package io.github.garth.joseph

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64

class UnlockProofTest {
    // The same vector as test/joseph/phone/unlock_test.exs on the server.
    @Test
    fun whatIsSignedNamesTheServerTheNonceAndTheWords() {
        assertArrayEquals(
            "joseph-unlock-v1\nhttps://joseph.example\nbm9uY2U\nmh+M2uU+lHLlkKo08SbuBjtJoEueUjou2CI3NDFcki4="
                .toByteArray(),
            UnlockProof.signed("https://joseph.example", "bm9uY2U", "Send the report\nto Dana, café."),
        )
    }

    @Test
    fun otherWordsAnotherNonceOrAnotherServerAreOtherBytes() {
        val signed = UnlockProof.signed("https://joseph.example", "nonce-0123456789", "Send it")
        assertFalse(signed.contentEquals(UnlockProof.signed("https://joseph.example", "nonce-0123456789", "Send it.")))
        assertFalse(signed.contentEquals(UnlockProof.signed("https://joseph.example", "nonce-0123456780", "Send it")))
        assertFalse(signed.contentEquals(UnlockProof.signed("https://other.example", "nonce-0123456789", "Send it")))
    }

    // An answer to the connection's challenge is no proof of an unlock, and the other way round.
    @Test
    fun theBytesAreNotTheConnectionsChallenge() {
        val proof = String(UnlockProof.signed("https://joseph.example", "nonce-0123456789", "words"))
        val challenge = String(Protocol.signed("https://joseph.example", "nonce-0123456789"))
        assertTrue(proof.startsWith("joseph-unlock-v1\n"))
        assertFalse(challenge.startsWith("joseph-unlock-v1\n"))
    }

    @Test
    fun thePagesQuestionIsRead() {
        val nonce = "c2FtcGxlLW5vbmNlLWZvci10aGUtam9zZXBoLWFwcA"
        assertEquals(
            UnlockProof.Asked(7, nonce, "Send the report"),
            UnlockProof.asked(JSONObject().put("type", "unlock-proof").put("id", 7).put("nonce", nonce).put("text", "Send the report")),
        )
    }

    @Test
    fun aQuestionThatIsNotWholeIsNotAnswered() {
        val nonce = "c2FtcGxlLW5vbmNlLWZvci10aGUtam9zZXBoLWFwcA"
        fun asked(change: JSONObject.() -> Unit) =
            UnlockProof.asked(JSONObject().put("id", 7).put("nonce", nonce).put("text", "Send it").apply(change))

        assertEquals(UnlockProof.Asked(7, nonce, "Send it"), asked {})
        assertNull(asked { remove("id") })
        assertNull(asked { put("id", "7") })
        assertNull(asked { remove("nonce") })
        assertNull(asked { put("nonce", 12) })
        assertNull(asked { put("text", "") })
        assertNull(asked { put("text", JSONObject.NULL) })
        assertNull(asked { remove("text") })
    }

    // The server's nonces are URL-safe Base64. A page cannot have anything else signed in a nonce's place.
    @Test
    fun aNonceThatIsNotOneOfTheServersIsNotSigned() {
        fun asked(nonce: String) = UnlockProof.asked(JSONObject().put("id", 1).put("nonce", nonce).put("text", "Send it"))

        assertNull(asked("short"))
        assertNull(asked("c2FtcGxlLW5vbmNl\nLWZvci10aGUtam9zZXBo"))
        assertNull(asked("c2FtcGxlLW5vbmNl LWZvci10aGUtam9zZXBo"))
        assertNull(asked("c2FtcGxlLW5vbmNl+LWZvci10aGUtam9zZXBo="))
        assertNull(asked("a".repeat(129)))
        assertEquals("a".repeat(128), asked("a".repeat(128))?.nonce)
    }

    @Test
    fun theAnswerCarriesTheSignatureAndTheServerItWasMadeFor() {
        val answer = UnlockProof.answer(7, "https://joseph.example", byteArrayOf(1, 2, 3))
        assertEquals("unlock-proof", answer.getString("type"))
        assertEquals(7L, answer.getLong("id"))
        assertEquals("https://joseph.example", answer.getString("origin"))
        assertEquals("AQID", answer.getString("signature"))
        assertFalse(answer.has("failed"))
    }

    @Test
    fun aFailureCarriesNoSignature() {
        val failed = UnlockProof.failed(7)
        assertEquals("unlock-proof", failed.getString("type"))
        assertEquals(7L, failed.getLong("id"))
        assertTrue(failed.getBoolean("failed"))
        assertFalse(failed.has("signature"))
        assertFalse(failed.has("origin"))
    }

    // What UnlockKey does with the Android Keystore, done here with a key
    // in memory: the signature is the kind the server checks, over the
    // bytes it builds.
    @Test
    fun aSignatureOverTheBytesVerifiesWithThePublicKey() {
        val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val bytes = UnlockProof.signed("https://joseph.example", "nonce-0123456789", "Send it")
        val signature = Signature.getInstance("SHA256withECDSA").run {
            initSign(pair.private)
            update(bytes)
            sign()
        }
        val answer = UnlockProof.answer(1, "https://joseph.example", signature)
        val check = Signature.getInstance("SHA256withECDSA").apply {
            initVerify(pair.public)
            update(bytes)
        }
        assertTrue(check.verify(Base64.getDecoder().decode(answer.getString("signature"))))
    }

    // Only a phone that asked the user to authenticate was locked.
    @Test
    fun aLockScreenThatAsksForNothingWasOpen() {
        assertEquals("locked", UnlockProof.was(deviceLocked = true))
        assertEquals("open", UnlockProof.was(deviceLocked = false))
    }

    @Test
    fun thePageIsToldLockedOnlyOverALockThatAsksForSomething() {
        assertTrue(UnlockProof.locked(overLock = true, deviceLocked = true))
        // A swipe would dismiss the lock screen, or a trusted place holds the phone open.
        assertFalse(UnlockProof.locked(overLock = true, deviceLocked = false))
        assertFalse(UnlockProof.locked(overLock = false, deviceLocked = false))
        assertFalse(UnlockProof.locked(overLock = false, deviceLocked = true))
    }
}
