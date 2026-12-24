package io.github.garth.joseph

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Log
import java.security.GeneralSecurityException
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.ProviderException
import java.security.Signature
import java.security.spec.ECGenParameterSpec

/**
 * A second key pair in the Android Keystore, which Android lets the app
 * use only while the phone is unlocked (`setUnlockedDeviceRequired`). A
 * signature made with it shows the server that the phone was unlocked
 * when it was made ([UnlockProof], `Joseph.Phone.Unlock` on the server).
 *
 * The connection's key ([Identity]) cannot do this: it has to work while
 * the phone is locked. This one is made the first time the app's
 * connection tells the server of it, in the phone's secure chip
 * (StrongBox) where it has one, and its public half goes to the server
 * over that connection.
 *
 * It is made only from Android 15. Earlier versions have faults in
 * `setUnlockedDeviceRequired` that Android's documentation says to avoid
 * by not using it there, and on them the app has no such key and the
 * server asks for no proof.
 *
 * A key the Keystore says it has thrown away for good, as it may when the
 * screen lock is changed, is removed, and the next [publicKey] makes
 * another.
 */
class UnlockKey {
    /** Whether this version of Android can hold such a key. */
    val supported: Boolean
        get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM

    /**
     * The public half, as X.509 SubjectPublicKeyInfo, which is what the
     * server takes. The key is made if there is none. Null where Android
     * is too old or the Keystore would not make or show one just now.
     */
    fun publicKey(): ByteArray? {
        if (!supported) return null
        return synchronized(LOCK) {
            try {
                store().getCertificate(ALIAS)?.publicKey?.encoded ?: create()
            } catch (_: GeneralSecurityException) {
                null
            } catch (_: ProviderException) {
                null
            } catch (_: IllegalStateException) {
                // The Keystore refuses some keys this way on a phone with no screen lock.
                null
            }
        }
    }

    private fun create(): ByteArray = try {
        generate(strongBox = true)
    } catch (_: StrongBoxUnavailableException) {
        generate(strongBox = false)
    }

    private fun generate(strongBox: Boolean): ByteArray {
        val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUnlockedDeviceRequired(true)
            .setIsStrongBoxBacked(strongBox)
            .build()
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE)
        generator.initialize(spec)
        val pair = generator.generateKeyPair()
        Log.i(TAG, "Made the key that shows the phone is unlocked" + if (strongBox) ", in StrongBox" else "")
        return pair.public.encoded
    }

    /**
     * The key's signature over [message], or null: there is no key, the
     * phone is locked, or the Keystore would not sign just now.
     */
    fun sign(message: ByteArray): ByteArray? {
        if (!supported) return null
        return try {
            (store().getKey(ALIAS, null) as? PrivateKey)?.let { key ->
                Signature.getInstance("SHA256withECDSA").run {
                    initSign(key)
                    update(message)
                    sign()
                }
            }
        } catch (_: KeyPermanentlyInvalidatedException) {
            Log.i(TAG, "Android has thrown the unlock key away, so another will be made")
            forget()
            null
        } catch (_: GeneralSecurityException) {
            null
        } catch (_: ProviderException) {
            null
        }
    }

    /** Removes the key. The server's copy of its public half is then no use to anyone. */
    fun forget() {
        synchronized(LOCK) {
            try {
                store().deleteEntry(ALIAS)
            } catch (_: GeneralSecurityException) {
                // There was none.
            } catch (_: ProviderException) {
                // The Keystore would not say. A key left behind is still tied to the screen lock.
            }
        }
    }

    private fun store(): KeyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }

    private companion object {
        const val TAG = "JosephUnlock"
        const val KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "joseph-unlock"

        // One key is made at a time, whoever asks.
        val LOCK = Any()
    }
}
