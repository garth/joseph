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

    // Runs UnlockProof.prove on a phone that says `locked` in turn and a
    // key that gives `signatures` in turn, and says what was done.
    private fun proving(locked: List<Boolean>, signatures: List<ByteArray?>): Pair<ByteArray?, List<String>> {
        val done = mutableListOf<String>()
        val states = locked.iterator()
        val given = signatures.iterator()
        val signature = UnlockProof.prove(
            locked = { states.next() },
            sign = { done.add("sign"); given.next() },
            pause = { done.add("pause") },
        )
        return signature to done
    }

    @Test
    fun anUnlockedPhoneSignsAtOnce() {
        val (signature, done) = proving(listOf(false), listOf(byteArrayOf(1)))
        assertArrayEquals(byteArrayOf(1), signature)
        assertEquals(listOf("sign"), done)
    }

    // The page asks as the lock screen goes, and Android can still call the phone locked then.
    @Test
    fun aPhoneThatStillSaysItIsLockedIsLookedAtOnceMore() {
        val (signature, done) = proving(listOf(true, false), listOf(byteArrayOf(2)))
        assertArrayEquals(byteArrayOf(2), signature)
        assertEquals(listOf("pause", "sign"), done)
    }

    @Test
    fun aKeyThatRefusesIsTriedOnceMore() {
        val (signature, done) = proving(listOf(false, false), listOf(null, byteArrayOf(3)))
        assertArrayEquals(byteArrayOf(3), signature)
        assertEquals(listOf("sign", "pause", "sign"), done)
        assertNull(proving(listOf(false, false), listOf(null, null)).first)
    }

    @Test
    fun theKeyIsNeverAskedWhileThePhoneIsLocked() {
        assertEquals(null to listOf("pause"), proving(listOf(true, true), emptyList()))
        assertEquals(null to listOf("sign", "pause"), proving(listOf(false, true), listOf(null)))
    }

    // After the power button Android can call the phone unlocked for a good while yet.
    @Test
    fun aPhoneWithItsScreenOffIsNotInUseThoughAndroidCallsItUnlocked() {
        assertTrue(UnlockProof.inUse(locked = false, interactive = true))
        assertFalse(UnlockProof.inUse(locked = false, interactive = false))
        assertFalse(UnlockProof.inUse(locked = true, interactive = true))
        assertFalse(UnlockProof.inUse(locked = true, interactive = false))
    }

    // Only a phone that asked the user to authenticate was locked.
    @Test
    fun aLockScreenThatAsksForNothingWasOpen() {
        assertEquals("locked", UnlockProof.was(deviceLocked = true))
        assertEquals("open", UnlockProof.was(deviceLocked = false))
    }

    // An answer that comes once the cover has gone finds the phone open, or locked again.
    @Test
    fun thePageIsToldOpenOnlyWithNoLockScreen() {
        val open = UnlockProof.open(keyguardLocked = false)
        assertEquals("unlocked", open.getString("type"))
        assertEquals("open", open.getString("was"))
        val again = UnlockProof.open(keyguardLocked = true)
        assertEquals("unlock-failed", again.getString("type"))
        assertFalse(again.has("was"))
        // The answer was not shown, so its question waits.
        assertTrue(again.getBoolean("answer"))
    }

    // An answer on the screen stays when the user cancels the PIN, so the page must not take its question back.
    @Test
    fun aCancelledUnlockSaysNothingOfAnAnswer() {
        val cancelled = UnlockProof.cancelled()
        assertEquals("unlock-failed", cancelled.getString("type"))
        assertFalse(cancelled.has("answer"))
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
