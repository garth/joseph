package io.github.garth.joseph

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.X509EncodedKeySpec
import java.util.Base64

class ProtocolTest {
    @Test
    fun theWebsocketIsOnTheServerTheAppWasBuiltFor() {
        assertEquals("https://joseph.example/app/socket", Protocol.address(Server("https://joseph.example/").origin))
        assertEquals("http://localhost:4000/app/socket", Protocol.address(Server("http://localhost:4000").origin))
    }

    @Test
    fun whatIsSignedNamesTheDeviceAndTheChallenge() {
        assertArrayEquals(
            "joseph-app-auth-v1\ndevice-1\nnonce-1".toByteArray(),
            Protocol.signed("device-1", "nonce-1"),
        )
    }

    @Test
    fun theServersMessagesAreRead() {
        assertEquals(
            Protocol.Message.Challenge("abc"),
            Protocol.read("""{"type":"challenge","nonce":"abc","v":1}"""),
        )
        assertEquals(Protocol.Message.Ready, Protocol.read("""{"type":"ready","ping":45}"""))
    }

    @Test
    fun whatIsNotUnderstoodIsPassedOver() {
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"something-newer"}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"challenge"}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"challenge","nonce":""}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("not json"))
        assertEquals(Protocol.Message.Other, Protocol.read("[1, 2]"))
        assertEquals(Protocol.Message.Other, Protocol.read(""))
    }

    @Test
    fun theAnswerCarriesTheDeviceTheSignatureAndTheVersion() {
        val answer = JSONObject(Protocol.auth("device-1", byteArrayOf(1, 2, 3), "0.2.0"))
        assertEquals("auth", answer.getString("type"))
        assertEquals("device-1", answer.getString("device"))
        assertEquals("AQID", answer.getString("signature"))
        assertEquals("0.2.0", answer.getString("app"))
    }

    @Test
    fun onlyARefusalForgetsTheKey() {
        assertEquals(Protocol.After.FORGET, Protocol.after(Protocol.REFUSED))
        // Replaced by a newer connection, a restart, a protocol error, no code at all.
        for (code in listOf(4002, 1000, 1001, 1006, 1008, 1012, 1013, null)) {
            assertEquals(Protocol.After.RETRY, Protocol.after(code))
        }
    }

    // The same vector as test/joseph/phone_test.exs on the server: a key
    // and a signature made by this platform's own EC code, which the
    // server's test checks with Erlang's.
    @Test
    fun aSignatureOverTheSignedBytesVerifiesWithThePublicKeyAsItIsSent() {
        val device = "6f1d2c3b-4a59-4e87-9c10-2b3a4d5e6f70"
        val nonce = "c2FtcGxlLW5vbmNlLWZvci10aGUtam9zZXBoLWFwcA"
        val public = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEb9L3PNNb92s7GbaJiTAD9sipt31wwcGSVeDD7Cg2xge/eQaiugxZRvqqLVWL9vWDtdnAH9m59lWbbg/coHiMng=="
        val signature = "MEQCIF1pGeOBqZiDRQv1wCNNIiyBsiWe4WD3tluFNohBLOfjAiAAh+Z/GFBu2pqGqSgAaDp2WNGJNhM6dIhMAIoc3IQg9A=="

        val key = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(Base64.getDecoder().decode(public)))
        val check = Signature.getInstance("SHA256withECDSA").apply {
            initVerify(key)
            update(Protocol.signed(device, nonce))
        }
        assertTrue(check.verify(Base64.getDecoder().decode(signature)))
    }

    // What Identity does with the Android Keystore, done here with a key
    // in memory: the public key's encoding is the 91 bytes the server
    // takes, and the signature is the kind it checks.
    @Test
    fun aP256KeyIsSentAsNinetyOneBytes() {
        val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        assertEquals(91, pair.public.encoded.size)

        val signed = Signature.getInstance("SHA256withECDSA").run {
            initSign(pair.private)
            update(Protocol.signed("device", "nonce"))
            sign()
        }
        val check = Signature.getInstance("SHA256withECDSA").apply {
            initVerify(pair.public)
            update(Protocol.signed("device", "nonce"))
        }
        assertTrue(check.verify(signed))
    }
}
