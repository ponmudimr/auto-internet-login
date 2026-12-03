package com.example.nw_man

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Stores Wi-Fi credentials encrypted with a non-exportable Android Keystore key.
 *
 * SharedPreferences contains only the Base64-encoded IV and ciphertext.
 * The username and password are never written there in plaintext.
 */
object CredentialVault {
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val KEY_ALIAS = "nw_man_wifi_credentials_key"
    private const val PREFS_NAME = "college_wifi_secure_credentials"
    private const val PREF_IV = "encrypted_credentials_iv"
    private const val PREF_CIPHERTEXT = "encrypted_credentials_data"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val GCM_TAG_LENGTH_BITS = 128

    @Synchronized
    @Throws(Exception::class)
    fun save(context: Context, username: String, password: String) {
        require(username.isNotBlank()) { "Username cannot be empty." }
        require(password.isNotBlank()) { "Password cannot be empty." }

        val payload = JSONObject()
            .put("username", username)
            .put("password", password)
            .toString()
            .toByteArray(StandardCharsets.UTF_8)

        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateSecretKey())

        val encryptedBytes = cipher.doFinal(payload)
        val iv = cipher.iv

        val prefs = context.applicationContext.getSharedPreferences(
            PREFS_NAME,
            Context.MODE_PRIVATE
        )

        val saved = prefs.edit()
            .putString(PREF_IV, Base64.encodeToString(iv, Base64.NO_WRAP))
            .putString(PREF_CIPHERTEXT, Base64.encodeToString(encryptedBytes, Base64.NO_WRAP))
            .commit()

        if (!saved) {
            throw IllegalStateException("Could not save encrypted credentials.")
        }
    }

    @Synchronized
    fun load(context: Context): Pair<String, String>? {
        val prefs = context.applicationContext.getSharedPreferences(
            PREFS_NAME,
            Context.MODE_PRIVATE
        )

        val encodedIv = prefs.getString(PREF_IV, null) ?: return null
        val encodedCiphertext = prefs.getString(PREF_CIPHERTEXT, null) ?: return null

        return try {
            val iv = Base64.decode(encodedIv, Base64.NO_WRAP)
            val encryptedBytes = Base64.decode(encodedCiphertext, Base64.NO_WRAP)

            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                getOrCreateSecretKey(),
                GCMParameterSpec(GCM_TAG_LENGTH_BITS, iv)
            )

            val plaintext = cipher.doFinal(encryptedBytes)
            val json = JSONObject(String(plaintext, StandardCharsets.UTF_8))

            val username = json.optString("username")
            val password = json.optString("password")

            if (username.isBlank() || password.isBlank()) {
                null
            } else {
                Pair(username, password)
            }
        } catch (_: Exception) {
            // Do not log credential material. Keep the encrypted data so a
            // transient Keystore failure does not silently destroy the save.
            null
        }
    }

    @Synchronized
    fun delete(context: Context) {
        context.applicationContext
            .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()

        // Remove the encryption key as well; the next save creates a fresh key.
        try {
            val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER)
            keyStore.load(null)
            if (keyStore.containsAlias(KEY_ALIAS)) {
                keyStore.deleteEntry(KEY_ALIAS)
            }
        } catch (_: Exception) {
            // Deletion of the encrypted blob above is still effective.
        }
    }

    @Synchronized
    @Throws(Exception::class)
    private fun getOrCreateSecretKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER)
        keyStore.load(null)

        val existingKey = keyStore.getKey(KEY_ALIAS, null) as? SecretKey
        if (existingKey != null) {
            return existingKey
        }

        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            KEYSTORE_PROVIDER
        )

        val keySpec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()

        keyGenerator.init(keySpec)
        return keyGenerator.generateKey()
    }
}
