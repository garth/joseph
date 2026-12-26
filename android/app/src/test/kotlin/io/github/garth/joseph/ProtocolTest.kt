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
    fun whatIsSignedNamesTheServerAndTheChallenge() {
        assertArrayEquals(
            "joseph-app-auth-v1\nhttps://joseph.example\nnonce-1".toByteArray(),
            Protocol.signed("https://joseph.example", "nonce-1"),
        )
    }

    @Test
    fun theServersMessagesAreRead() {
        assertEquals(
            Protocol.Message.Challenge("abc"),
            Protocol.read("""{"type":"challenge","nonce":"abc","v":1}"""),
        )
        assertEquals(
            Protocol.Message.Ready("device-1"),
            Protocol.read("""{"type":"ready","device":"device-1","ping":45}"""),
        )
        assertEquals(Protocol.Message.Ready(null), Protocol.read("""{"type":"ready","ping":45}"""))
        assertEquals(Protocol.Message.Ready(null), Protocol.read("""{"type":"ready","device":7}"""))
    }

    @Test
    fun aNotificationIsReadWithItsNumberAndPage() {
        val text = """{"type":"notify","id":12,"tag":"permission-abc-7","category":"permission",""" +
            """"title":"builder needs your decision","body":"It wants to use Bash.","url":"/sessions/abc"}"""
        assertEquals(
            Protocol.Message.Notify(12, "permission-abc-7", "permission", "builder needs your decision", "It wants to use Bash.", "/sessions/abc"),
            Protocol.read(text),
        )
    }

    @Test
    fun aNotificationWithLittleInItStillShows() {
        assertEquals(
            Protocol.Message.Notify(3, "test", "message", "Joseph", "", "/"),
            Protocol.read("""{"type":"notify","id":3,"tag":"test","title":"Joseph","body":null,"url":null,"category":null}"""),
        )
    }

    @Test
    fun aNotificationWithNoNumberTagOrTitleIsPassedOver() {
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"notify","tag":"a","title":"b"}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"notify","id":1,"title":"b"}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"notify","id":1,"tag":"a"}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"notify","id":1,"tag":7,"title":"b"}"""))
    }

    @Test
    fun aDismissalNamesATagOrACategory() {
        assertEquals(
            Protocol.Message.Dismiss(13, "permission-abc-7", null),
            Protocol.read("""{"type":"dismiss","id":13,"tag":"permission-abc-7","category":null}"""),
        )
        assertEquals(
            Protocol.Message.Dismiss(14, null, "message"),
            Protocol.read("""{"type":"dismiss","id":14,"tag":null,"category":"message"}"""),
        )
        assertEquals(
            Protocol.Message.Dismiss(15, null, null, all = true),
            Protocol.read("""{"type":"dismiss","id":15,"all":true}"""),
        )
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"dismiss","id":15}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"dismiss","id":15,"all":"yes"}"""))
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"dismiss","tag":"a"}"""))
    }

    @Test
    fun anAcknowledgementCarriesTheNumber() {
        val ack = JSONObject(Protocol.ack(12))
        assertEquals("ack", ack.getString("type"))
        assertEquals(12, ack.getLong("id"))
        assertTrue(!ack.has("shown"))

        // One the app could not show says so.
        val hidden = JSONObject(Protocol.ack(13, shown = false))
        assertEquals(13, hidden.getLong("id"))
        assertEquals(false, hidden.getBoolean("shown"))
    }

    @Test
    fun theServerAsksWhereAdbIs() {
        assertEquals(Protocol.Message.Ask("adb"), Protocol.read("""{"type":"ask","what":"adb"}"""))
        assertEquals(
            Protocol.Message.Ask("location", "r-1"),
            Protocol.read("""{"type":"ask","what":"location","id":"r-1"}"""),
        )
        assertEquals(Protocol.Message.Other, Protocol.read("""{"type":"ask"}"""))
    }

    @Test
    fun theAppSaysWhereAdbIsOrThatItFoundNone() {
        val found = JSONObject(Protocol.adb("100.64.0.5", 38605, "tls"))
        assertEquals("adb", found.getString("type"))
        assertEquals("100.64.0.5", found.getString("address"))
        assertEquals(38605, found.getInt("port"))
        assertEquals("tls", found.getString("kind"))

        for (none in listOf(Protocol.adb("100.64.0.5", null, null), Protocol.adb(null, 38605, "tls"))) {
            val message = JSONObject(none)
            assertEquals("adb", message.getString("type"))
            assertTrue(message.isNull("port"))
            assertTrue(!message.has("address"))
        }
    }

    @Test
    fun theAppSaysWhetherJosephMayAskWhereThePhoneIs() {
        val on = JSONObject(Protocol.state(location = true))
        assertEquals("state", on.getString("type"))
        assertTrue(on.getBoolean("location"))
        assertTrue(!JSONObject(Protocol.state(location = false)).getBoolean("location"))
    }

    @Test
    fun aFixAnswersTheRequestByItsNumber() {
        val fix = JSONObject(Protocol.location("r-1", 51.5074, -0.1278, 12.5f, 1_797_300_000_000, "fused"))
        assertEquals("location", fix.getString("type"))
        assertEquals("r-1", fix.getString("id"))
        assertEquals(51.5074, fix.getDouble("latitude"), 0.0)
        assertEquals(-0.1278, fix.getDouble("longitude"), 0.0)
        assertEquals(12.5, fix.getDouble("accuracy"), 0.0)
        assertEquals(1_797_300_000_000, fix.getLong("time"))
        assertEquals("fused", fix.getString("provider"))

        val bare = JSONObject(Protocol.location("r-2", 0.0, 0.0, null, 5, null))
        assertTrue(bare.isNull("accuracy"))
        assertTrue(bare.isNull("provider"))
    }

    @Test
    fun aPhoneWithNoFixSaysWhyAndGivesNoPlace() {
        val none = JSONObject(Protocol.noLocation("r-1", "off"))
        assertEquals("location", none.getString("type"))
        assertEquals("r-1", none.getString("id"))
        assertEquals("off", none.getString("error"))
        assertTrue(!none.has("latitude"))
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
    fun theAnswerCarriesTheKeyTheServerTheSignatureAndTheVersion() {
        val answer = JSONObject(
            Protocol.auth(byteArrayOf(4, 5, 6), "https://joseph.example", byteArrayOf(1, 2, 3), "0.2.0")
        )
        assertEquals("auth", answer.getString("type"))
        assertEquals("BAUG", answer.getString("key"))
        assertEquals("https://joseph.example", answer.getString("origin"))
        assertEquals("AQID", answer.getString("signature"))
        assertEquals("0.2.0", answer.getString("app"))
        // The app names no device: the server knows it from the key.
        assertTrue(!answer.has("device"))
    }

    @Test
    fun onlyARefusalForgetsTheKey() {
        assertEquals(Protocol.After.FORGET, Protocol.after(Protocol.REFUSED))
        // Replaced by a newer connection, a restart, a protocol error, no code at all.
        for (code in listOf(4002, 1000, 1001, 1006, 1008, 1012, 1013, null)) {
            assertEquals(Protocol.After.RETRY, Protocol.after(code))
        }
    }

    @Test
    fun theScreenLockIsToldWithTheUnlockKeyWhenThereIsOne() {
        val told = JSONObject(Protocol.lock(byteArrayOf(1, 2, 3), secure = true))
        assertEquals("lock", told.getString("type"))
        assertEquals("AQID", told.getString("key"))
        assertTrue(told.getBoolean("secure"))

        // No key is said as no key, never as an empty one.
        val none = JSONObject(Protocol.lock(null, secure = false))
        assertEquals("lock", none.getString("type"))
        assertEquals(false, none.has("key"))
        assertEquals(false, none.getBoolean("secure"))
    }

    // The words are the server's (test/joseph_web/app_socket_test.exs).
    @Test
    fun onlyALogoutFromAnotherDeviceIsSaidToBeOne() {
        assertEquals(Protocol.After.LOGGED_OUT_ELSEWHERE, Protocol.after(4001, "logged out elsewhere"))
        // Logged out in the app, a key replaced, an older server, no words.
        for (reason in listOf("logged out", "refused", "", null)) {
            assertEquals(Protocol.After.FORGET, Protocol.after(4001, reason))
        }
        assertEquals(Protocol.After.RETRY, Protocol.after(1013, "logged out elsewhere"))
    }

    // The same vector as test/joseph/phone_test.exs on the server: a key
    // and a signature made by this platform's own EC code, which the
    // server's test checks with Erlang's.
    @Test
    fun aSignatureOverTheSignedBytesVerifiesWithThePublicKeyAsItIsSent() {
        val origin = "http://localhost:4002"
        val nonce = "c2FtcGxlLW5vbmNlLWZvci10aGUtam9zZXBoLWFwcA"
        val public = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzsrbDvKCNjLQKUOKXgnDyK8K0xfFBJChscSX0l7jfY+hQ/EeHjHLq5i+gstOvUscAefXG9GTdmYnQ+47sJ8Oyw=="
        val signature = "MEUCIQC/w4EDBRe/FAGwKraM/bQrI54+/i6+jhPCclcUARDaoQIga/rgtGrVZB37JCCbjGtF1YPc1sCpudfOkk3GDk6Rozo="

        val key = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(Base64.getDecoder().decode(public)))
        val check = Signature.getInstance("SHA256withECDSA").apply {
            initVerify(key)
            update(Protocol.signed(origin, nonce))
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
            update(Protocol.signed("https://joseph.example", "nonce"))
            sign()
        }
        val check = Signature.getInstance("SHA256withECDSA").apply {
            initVerify(pair.public)
            update(Protocol.signed("https://joseph.example", "nonce"))
        }
        assertTrue(check.verify(signed))
    }
}
