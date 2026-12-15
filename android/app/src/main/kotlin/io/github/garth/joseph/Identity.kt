package io.github.garth.joseph

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Log
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.ProviderException
import java.security.Signature
import java.security.spec.ECGenParameterSpec

/**
 * Who the app is to the server, apart from the pages it shows: a key
 * pair in the Android Keystore (`Joseph.Phone` on the server).
 *
 * The private key is made inside the Keystore, in the phone's secure
 * chip (StrongBox) where it has one, and cannot be read out of it by
 * this app or any other: the app can only ask for a signature. It is
 * not tied to the screen lock, because the connection runs while the
 * phone is locked.
 *
 * The app's preferences hold two things that are no secret: that the
 * server has taken the key ([enrolled]), and the device the server says
 * the key is for ([device]), which the app only shows. Nothing of any of
 * it is backed up (data_extraction_rules.xml).
 *
 * The Keystore can fail for a moment without the key being gone, so
 * [held] says which it is, and nothing forgets a key because of a
 * failure that may pass.
 */
class Identity(context: Context) {
    private val preferences = context.applicationContext.getSharedPreferences(STORE, Context.MODE_PRIVATE)

    /** Whether the Keystore has the key. */
    enum class Held {
        YES,

        /** The Keystore answered, and has none. */
        NO,

        /** The Keystore did not answer, which says nothing either way. */
        UNKNOWN,
    }

    /** The device the server says the key is enrolled for, once the app has connected. */
    var device: String?
        get() = preferences.getString(DEVICE, null)
        set(value) = preferences.edit().putString(DEVICE, value).apply()

    /**
     * Whether the server has taken the app's key, so that there is a
     * connection to keep. A Keystore that does not answer just now does
     * not make this false.
     */
    val enrolled: Boolean
        get() = preferences.getBoolean(ENROLLED, false) && held() != Held.NO

    fun held(): Held = try {
        if (store().containsAlias(ALIAS)) Held.YES else Held.NO
    } catch (_: GeneralSecurityException) {
        Held.UNKNOWN
    } catch (_: ProviderException) {
        Held.UNKNOWN
    }

    /**
     * Makes a new key pair in place of any there was, and returns the
     * public key as X.509 SubjectPublicKeyInfo, which is what the server
     * takes. The app is not enrolled again until [enrol].
     */
    @Throws(GeneralSecurityException::class, ProviderException::class)
    fun create(): ByteArray {
        forget()
        return try {
            generate(strongBox = true)
        } catch (_: StrongBoxUnavailableException) {
            generate(strongBox = false)
        }
    }

    private fun generate(strongBox: Boolean): ByteArray {
        val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setIsStrongBoxBacked(strongBox)
            .build()
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE)
        generator.initialize(spec)
        val pair = generator.generateKeyPair()
        Log.i(TAG, "The connection's key is held in ${holder(pair.private)}")
        return pair.public.encoded
    }

    // Where the Keystore says it keeps the key, for the log.
    private fun holder(key: PrivateKey): String = try {
        val info = KeyFactory.getInstance(key.algorithm, KEYSTORE).getKeySpec(key, KeyInfo::class.java)
        when (info.securityLevel) {
            KeyProperties.SECURITY_LEVEL_STRONGBOX -> "StrongBox, the phone's secure chip"
            KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> "the trusted execution environment"
            KeyProperties.SECURITY_LEVEL_SOFTWARE -> "software"
            else -> "secure hardware of a kind the phone does not name"
        }
    } catch (_: GeneralSecurityException) {
        "a place the Keystore does not name"
    }

    /** The public half of the key the Keystore has now, as the server takes it, or null. */
    fun publicKey(): ByteArray? = try {
        store().getCertificate(ALIAS)?.publicKey?.encoded
    } catch (_: GeneralSecurityException) {
        null
    } catch (_: ProviderException) {
        null
    }

    /** The server has taken the key. */
    fun enrol() {
        preferences.edit().putBoolean(ENROLLED, true).remove(DEVICE).apply()
    }

    /** The key's signature over [message], or null when there is no key or it cannot be used just now. */
    fun sign(message: ByteArray): ByteArray? = try {
        (store().getKey(ALIAS, null) as? PrivateKey)?.let { key ->
            Signature.getInstance("SHA256withECDSA").run {
                initSign(key)
                update(message)
                sign()
            }
        }
    } catch (_: GeneralSecurityException) {
        null
    } catch (_: ProviderException) {
        null
    }

    /** Removes the key and what the app remembered of it. The server's copy of the public key is then no use to anyone. */
    fun forget() {
        preferences.edit().remove(ENROLLED).remove(DEVICE).apply()
        try {
            store().deleteEntry(ALIAS)
        } catch (_: GeneralSecurityException) {
            // There was none.
        } catch (_: ProviderException) {
            // The Keystore would not say. A key left behind is replaced by the next one made.
        }
    }

    private fun store(): KeyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }

    private companion object {
        const val TAG = "JosephConnection"
        const val KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "joseph-connection"
        const val STORE = "connection"
        const val ENROLLED = "enrolled"
        const val DEVICE = "device"
    }
}
