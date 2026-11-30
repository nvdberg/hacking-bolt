package com.nvdberg.workingbolt.data

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Convenience (opt-in, off by default): keep the Lightning Bolt username + password on this device so the app
 * can sign back in when LB's session expires — the Android counterpart of LBCreds in BiometricLogin.swift.
 *
 * The pair is encrypted with an AES-GCM key that lives in the Android Keystore (never exportable) and the
 * ciphertext sits in the app's private preferences — excluded from backups, never transmitted anywhere.
 * Two modes, chosen by the caller: silent ("Keep me signed in") or behind a fingerprint / face check.
 */
object LBCreds {
    private const val ALIAS = "wb_lb_login"
    private const val FILE = "workingbolt_login"       // kept apart from the settings file; excluded from backup
    private const val SLOT = "lb"
    private const val USER = "lb_user"                 // the saved username alone (not secret): matches a typed login

    private fun sp(context: Context) =
        context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    private fun key(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    /** Is auto-login set up? (Cheap existence check — never prompts.) */
    fun isEnabled(context: Context): Boolean = sp(context).contains(SLOT)

    /** True only if this device can actually do a biometric check (fingerprint / face enrolled). */
    fun biometricsAvailable(context: Context): Boolean =
        BiometricManager.from(context).canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_WEAK) ==
            BiometricManager.BIOMETRIC_SUCCESS

    /** Save (or replace) the credentials. Returns null on success, else an error message. */
    fun save(context: Context, username: String, password: String): String? = try {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()) }
        val ct = cipher.doFinal("$username\n$password".toByteArray(Charsets.UTF_8))
        val blob = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" + Base64.encodeToString(ct, Base64.NO_WRAP)
        sp(context).edit().putString(SLOT, blob).putString(USER, username).apply()
        null
    } catch (e: Exception) {
        "Couldn't set up secure storage on this device."
    }

    sealed interface Loaded {
        data class Creds(val username: String, val password: String) : Loaded
        /** Nothing saved, or the key that locks it is gone for good. */
        data object Missing : Loaded
        /** Something is saved but couldn't be read just now — never erased for this. */
        data object Unreadable : Loaded
    }

    /** Read the saved login (never makes a new key: a new one could only fail to open the old login). */
    fun load(context: Context): Loaded = try {
        val blob = sp(context).getString(SLOT, null)?.split(":")
        val key = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.getKey(ALIAS, null) as? SecretKey
        if (blob == null || blob.size != 2 || key == null) Loaded.Missing
        else {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, Base64.decode(blob[0], Base64.NO_WRAP)))
            }
            val parts = String(cipher.doFinal(Base64.decode(blob[1], Base64.NO_WRAP)), Charsets.UTF_8).split("\n", limit = 2)
            if (parts.size == 2) Loaded.Creds(parts[0], parts[1]) else Loaded.Missing
        }
    } catch (e: javax.crypto.AEADBadTagException) {
        Loaded.Missing                                     // locked with a key that no longer exists
    } catch (e: android.security.keystore.KeyPermanentlyInvalidatedException) {
        Loaded.Missing
    } catch (e: Exception) {
        Loaded.Unreadable
    }

    /** Whose login is saved — so a login typed by hand only replaces the same person's. */
    fun savedUsername(context: Context): String? = sp(context).getString(USER, null)

    /** Fill in the username for a login saved before it was recorded separately (build 14). */
    fun rememberUsername(context: Context, username: String) { sp(context).edit().putString(USER, username).apply() }

    /** Forget the stored credentials (turning auto-login off). */
    fun clear(context: Context) {
        sp(context).edit().remove(SLOT).remove(USER).apply()
        runCatching { KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(ALIAS) }
    }

    /** How a fingerprint / face check went. NOT_READY = the phone couldn't ask just now (app not in front) — not a "no". */
    enum class Check { OK, CLOSED, LOCKED, NOT_READY, UNAVAILABLE }

    /** Show the system fingerprint / face prompt; OK only on a successful match. */
    suspend fun authenticate(activity: FragmentActivity, reason: String): Check {
        if (!biometricsAvailable(activity)) return Check.UNAVAILABLE
        // Asked before the app is in front, Android drops the prompt without a word: wait (up to 10 s) until it is.
        var waited = 0
        while (!activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && waited < 40) { delay(250); waited++ }
        if (!activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) return Check.NOT_READY
        val done = CompletableDeferred<Check>()
        val gone = LifecycleEventObserver { _, e -> if (e == Lifecycle.Event.ON_DESTROY) done.complete(Check.NOT_READY) }
        activity.lifecycle.addObserver(gone)
        val prompt = BiometricPrompt(
            activity, ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) { done.complete(Check.OK) }
                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    done.complete(
                        when (errorCode) {
                            BiometricPrompt.ERROR_USER_CANCELED, BiometricPrompt.ERROR_NEGATIVE_BUTTON -> Check.CLOSED
                            BiometricPrompt.ERROR_LOCKOUT, BiometricPrompt.ERROR_LOCKOUT_PERMANENT -> Check.LOCKED
                            BiometricPrompt.ERROR_CANCELED, BiometricPrompt.ERROR_TIMEOUT -> Check.NOT_READY
                            else -> Check.UNAVAILABLE
                        }
                    )
                }
            },
        )
        prompt.authenticate(
            BiometricPrompt.PromptInfo.Builder()
                .setTitle("Working-Bolt")
                .setSubtitle(reason)
                .setNegativeButtonText("Cancel")
                .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_WEAK)
                .build()
        )
        try { return done.await() } finally { activity.lifecycle.removeObserver(gone) }
    }
}
