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
 * pair in the Android Keystore, and the device the server enrolled its
 * public half for (`Joseph.Phone` on the server).
 *
 * The private key is made inside the Keystore, in the phone's secure
 * chip (StrongBox) where it has one, and cannot be read out of it by
 * this app or any other: the app can only ask for a signature. It is
 * not tied to the screen lock, because the connection runs while the
 * phone is locked. The device's ID is no secret and is kept in the
 * app's preferences. Nothing of either is backed up
 * (data_extraction_rules.xml).
 */
class Identity(context: Context) {
    private val preferences = context.applicationContext.getSharedPreferences(STORE, Context.MODE_PRIVATE)

    /** The device the key is enrolled for, once the server has said so. */
    var device: String?
        get() = preferences.getString(DEVICE, null)
        private set(value) = preferences.edit().putString(DEVICE, value).apply()

    /** Whether the app has a key the server has enrolled. */
    val enrolled: Boolean
        get() = device != null && privateKey() != null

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

    /** The server has the key, as [device]'s. */
    fun enrol(device: String) {
        this.device = device
    }

    /** The key's signature over [message], or null when there is no key or it cannot be used. */
    fun sign(message: ByteArray): ByteArray? = try {
        privateKey()?.let { key ->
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

    /** Removes the key and the device. The server's copy of the public key is then no use to anyone. */
    fun forget() {
        preferences.edit().remove(DEVICE).apply()
        try {
            store().deleteEntry(ALIAS)
        } catch (_: GeneralSecurityException) {
            // There was none.
        }
    }

    private fun privateKey(): PrivateKey? = try {
        store().getKey(ALIAS, null) as? PrivateKey
    } catch (_: GeneralSecurityException) {
        null
    } catch (_: ProviderException) {
        null
    }

    private fun store(): KeyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }

    private companion object {
        const val TAG = "JosephConnection"
        const val KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "joseph-connection"
        const val STORE = "connection"
        const val DEVICE = "device"
    }
}
