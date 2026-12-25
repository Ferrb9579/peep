package com.example.peep

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.RemoteInput
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Instant
import java.util.Base64
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Keeps one authenticated, metadata-only socket alive while the account is
 * signed in. When a message arrives it fetches the newest ciphertext, decrypts
 * a preview with a session key the app cached, and shows a notification.
 */
class MessageNotificationService : Service() {
    companion object {
        private const val LOG_TAG = "PeepNotifications"
        const val ACTION_START = "com.example.peep.notifications.START"
        const val ACTION_STOP = "com.example.peep.notifications.STOP"
        const val ACTION_REPLY = "com.example.peep.notifications.REPLY"
        const val ACTION_SHOW_INCOMING = "com.example.peep.notifications.SHOW_INCOMING"
        const val EXTRA_SOCKET_URL = "socket_url"
        const val EXTRA_AUTH_TOKEN = "auth_token"
        const val EXTRA_USERNAME = "username"
        const val EXTRA_CONTACT = "contact"
        const val EXTRA_REPLY_TEXT = "reply_text"
        const val EXTRA_PREVIEW = "preview"
        const val REMOTE_INPUT_KEY = "peep_inline_reply"

        private const val CONNECTION_CHANNEL_ID = "peep_connection"
        private const val MESSAGE_CHANNEL_ID = "peep_messages"
        private const val CONNECTION_NOTIFICATION_ID = 4101
        private const val FIRST_MESSAGE_NOTIFICATION_ID = 4200
        private const val PREFS_FILE = "peep.notification.connection"
        private const val SOCKET_URL_KEY = "socket_url"
        private const val AUTH_TOKEN_KEY = "auth_token"
        private const val USERNAME_KEY = "username"
        private const val SESSION_KEYS_PREFIX = "session_keys:"
        private const val MUTED_KEY = "muted_contacts"
        private const val MAX_SESSION_KEYS = 8

        fun setMutedContacts(context: Context, contacts: Set<String>) {
            securePreferences(context).edit().putStringSet(MUTED_KEY, contacts).apply()
        }

        /**
         * Remembers a session key for previews. The one that comes with its
         * [handshake] and the key for [own] copies also encrypts replies.
         */
        @Synchronized
        fun cacheConversationKey(
            context: Context,
            contact: String,
            kid: String,
            key: String,
            handshake: String?,
            own: String?,
        ) {
            val preferences = securePreferences(context)
            val stored = readSessionKeys(preferences, contact)
            val previous = stored.optJSONObject("keys") ?: JSONObject()
            val keys = JSONObject()
            val kept = previous.keys().asSequence().filter { it != kid }.toList()
            for (id in kept.takeLast(MAX_SESSION_KEYS - 1)) keys.put(id, previous.getString(id))
            keys.put(kid, key)
            val reply = if (handshake != null && own != null) {
                JSONObject().put("kid", kid).put("handshake", handshake).put("own", own)
            } else {
                stored.optJSONObject("reply")
            }
            preferences.edit()
                .putString(
                    "$SESSION_KEYS_PREFIX${contact.lowercase()}",
                    JSONObject().put("keys", keys).put("reply", reply).toString(),
                )
                .apply()
        }

        private fun readSessionKeys(preferences: SharedPreferences, contact: String): JSONObject =
            runCatching {
                JSONObject(
                    preferences.getString("$SESSION_KEYS_PREFIX${contact.lowercase()}", null).orEmpty(),
                )
            }.getOrDefault(JSONObject())

        private fun securePreferences(context: Context): SharedPreferences {
            val key = MasterKey.Builder(context.applicationContext)
                .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
                .build()
            return EncryptedSharedPreferences.create(
                context.applicationContext,
                PREFS_FILE,
                key,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
            )
        }
    }

    private val client = OkHttpClient.Builder()
        .pingInterval(30, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()
    private var socket: WebSocket? = null
    private var socketUrl: String? = null
    private var authToken: String? = null
    private var username: String? = null
    private var shouldRun = false
    private var reconnectAttempt = 0
    private val handler by lazy { android.os.Handler(mainLooper) }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                shouldRun = false
                socket?.close(1000, "Signed out")
                socket = null
                preferences().edit().clear().apply()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_START -> {
                socketUrl = intent.getStringExtra(EXTRA_SOCKET_URL)
                authToken = intent.getStringExtra(EXTRA_AUTH_TOKEN)
                username = intent.getStringExtra(EXTRA_USERNAME)
                saveConfiguration()
            }
            ACTION_REPLY -> restoreConfiguration()
            ACTION_SHOW_INCOMING -> restoreConfiguration()
            else -> restoreConfiguration()
        }

        if (intent?.action == ACTION_SHOW_INCOMING) {
            createChannels()
            startForeground(CONNECTION_NOTIFICATION_ID, connectionNotification())
            showMessageNotification(
                intent.getStringExtra(EXTRA_CONTACT).orEmpty(),
                1,
                intent.getStringExtra(EXTRA_PREVIEW),
            )
            return START_STICKY
        }
        if (socketUrl.isNullOrBlank() || authToken.isNullOrBlank() || username.isNullOrBlank()) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!BuildConfig.DEBUG && socketUrl?.startsWith("wss://") != true) {
            stopSelf()
            return START_NOT_STICKY
        }

        shouldRun = true
        createChannels()
        startForeground(CONNECTION_NOTIFICATION_ID, connectionNotification())
        connect()
        if (intent?.action == ACTION_REPLY) {
            sendInlineReply(
                intent.getStringExtra(EXTRA_CONTACT).orEmpty(),
                intent.getStringExtra(EXTRA_REPLY_TEXT).orEmpty(),
            )
        }
        return START_STICKY
    }

    override fun onDestroy() {
        shouldRun = false
        handler.removeCallbacksAndMessages(null)
        socket?.close(1000, "Service stopped")
        client.dispatcher.executorService.shutdown()
        super.onDestroy()
    }

    private fun connect() {
        val url = socketUrl ?: return
        handler.removeCallbacksAndMessages(null)
        val replaced = socket
        socket = null
        replaced?.cancel()
        socket = client.newWebSocket(
            Request.Builder().url(url).build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    reconnectAttempt = 0
                    Log.d(LOG_TAG, "Notification socket connected.")
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    val event = runCatching { JSONObject(text) }.getOrNull() ?: return
                    val sender = event.optString("from").trim()
                    if (event.optString("type") == "mailbox-read" && sender.isNotEmpty()) {
                        // Read on another of the user's devices.
                        getSystemService(NotificationManager::class.java)
                            .cancel(messageNotificationId(sender))
                    }
                    if (event.optString("type") != "mailbox-ready") return
                    if (sender.isNotEmpty() && !isMuted(sender)) {
                        Log.d(LOG_TAG, "Mailbox event received.")
                        refreshMailbox(sender)
                    }
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    if (webSocket !== socket) return
                    Log.w(LOG_TAG, "Notification socket disconnected.", t)
                    if (response?.code == 401) {
                        // The session ended elsewhere; retrying cannot help.
                        shouldRun = false
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopSelf()
                        return
                    }
                    scheduleReconnect()
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    if (webSocket !== socket) return
                    Log.d(LOG_TAG, "Notification socket closed: $code")
                    scheduleReconnect()
                }
            },
        )
    }

    private fun scheduleReconnect() {
        if (!shouldRun) return
        val delay = minOf(60_000L, 1_000L shl reconnectAttempt.coerceAtMost(5))
        reconnectAttempt += 1
        handler.postDelayed({
            if (shouldRun) connect()
        }, delay)
    }

    private fun refreshMailbox(sender: String) {
        val token = authToken ?: return
        val endpoint = apiEndpoint("/api/mailbox/list") ?: return
        val body = JSONObject().put("token", token).toString()
            .toRequestBody("application/json; charset=utf-8".toMediaType())
        client.newCall(Request.Builder().url(endpoint).post(body).build()).enqueue(
            object : okhttp3.Callback {
                override fun onFailure(call: okhttp3.Call, e: java.io.IOException) {
                    Log.w(LOG_TAG, "Mailbox refresh failed.", e)
                }

                override fun onResponse(call: okhttp3.Call, response: Response) {
                    response.use {
                        if (!it.isSuccessful) {
                            Log.w(LOG_TAG, "Mailbox refresh returned ${it.code}.")
                            return
                        }
                        val responseBody = it.body ?: return
                        val root = runCatching { JSONObject(responseBody.string()) }.getOrNull() ?: return
                        val chats = root.optJSONArray("chats") ?: return
                        var unreadCount = 1
                        for (index in 0 until chats.length()) {
                            val chat = chats.optJSONObject(index) ?: continue
                            if (chat.optString("contactUsername") == sender) {
                                unreadCount = chat.optInt("unreadCount", 1).coerceAtLeast(1)
                                break
                            }
                        }
                        fetchMessagePreview(sender, unreadCount)
                        Log.d(LOG_TAG, "Message notification displayed.")
                    }
                }
            },
        )
    }

    private fun apiEndpoint(path: String): String? = runCatching {
        val source = URI(socketUrl)
        val scheme = if (source.scheme.equals("wss", ignoreCase = true)) "https" else "http"
        URI(scheme, null, source.host, source.port, path, null, null).toString()
    }.getOrNull()

    private fun fetchMessagePreview(sender: String, unreadCount: Int) {
        val token = authToken ?: return
        val endpoint = apiEndpoint("/api/mailbox/peek") ?: return
        val body = JSONObject().put("token", token).put("contact", sender).toString()
            .toRequestBody("application/json; charset=utf-8".toMediaType())
        client.newCall(Request.Builder().url(endpoint).post(body).build()).enqueue(
            object : okhttp3.Callback {
                override fun onFailure(call: okhttp3.Call, e: java.io.IOException) {
                    showMessageNotification(sender, unreadCount, null)
                }

                override fun onResponse(call: okhttp3.Call, response: Response) {
                    response.use {
                        val root = runCatching { JSONObject(it.body?.string().orEmpty()) }.getOrNull()
                        val preview = root?.optJSONObject("payload")?.let { payload ->
                            decryptMessagePreview(sender, payload)
                        }
                        showMessageNotification(sender, unreadCount, preview)
                    }
                }
            },
        )
    }

    private fun createChannels() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                CONNECTION_CHANNEL_ID,
                "Connection status",
                NotificationManager.IMPORTANCE_MIN,
            ).apply { description = "Keeps Peep ready for new messages." },
        )
        manager.createNotificationChannel(
            NotificationChannel(
                MESSAGE_CHANNEL_ID,
                "Messages",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply { description = "New encrypted message alerts." },
        )
    }

    private fun connectionNotification(): Notification = NotificationCompat.Builder(this, CONNECTION_CHANNEL_ID)
        .setSmallIcon(R.mipmap.ic_launcher)
        .setContentTitle("Peep is ready")
        .setContentText("Listening securely for new messages")
        .setOngoing(true)
        .setSilent(true)
        .build()

    private fun showMessageNotification(sender: String, unreadCount: Int, preview: String?) {
        val detail = preview?.takeIf { it.isNotBlank() } ?: if (unreadCount == 1) {
            "New encrypted message from $sender"
        } else {
            "$unreadCount new encrypted messages from $sender"
        }
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("notification_contact", sender)
        }
        val contentIntent = PendingIntent.getActivity(
            this,
            sender.hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val remoteInput = RemoteInput.Builder(REMOTE_INPUT_KEY)
            .setLabel("Reply")
            .build()
        val replyIntent = PendingIntent.getBroadcast(
            this,
            sender.hashCode(),
            Intent(this, InlineReplyReceiver::class.java).putExtra(EXTRA_CONTACT, sender),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
        )
        val replyAction = NotificationCompat.Action.Builder(0, "Reply", replyIntent)
            .addRemoteInput(remoteInput)
            .setAllowGeneratedReplies(true)
            .build()
        val notification = NotificationCompat.Builder(this, MESSAGE_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Peep")
            .setContentText(detail)
            .setStyle(NotificationCompat.BigTextStyle().bigText(detail))
            .setContentIntent(contentIntent)
            .addAction(replyAction)
            .setAutoCancel(true)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .build()
        getSystemService(NotificationManager::class.java).notify(
            messageNotificationId(sender),
            notification,
        )
    }

    private fun isMuted(contact: String) =
        preferences().getStringSet(MUTED_KEY, null).orEmpty().contains(contact)

    private fun messageNotificationId(contact: String) =
        FIRST_MESSAGE_NOTIFICATION_ID + (contact.hashCode() and 0x0fff)

    private fun saveConfiguration() {
        val url = socketUrl ?: return
        val token = authToken ?: return
        val account = username ?: return
        preferences().edit()
            .putString(SOCKET_URL_KEY, url)
            .putString(AUTH_TOKEN_KEY, token)
            .putString(USERNAME_KEY, account)
            .apply()
    }

    private fun restoreConfiguration() {
        preferences().also {
            socketUrl = it.getString(SOCKET_URL_KEY, null)
            authToken = it.getString(AUTH_TOKEN_KEY, null)
            username = it.getString(USERNAME_KEY, null)
        }
    }

    private fun preferences(): SharedPreferences {
        return securePreferences(applicationContext)
    }

    private fun decryptMessagePreview(sender: String, payload: JSONObject): String? = runCatching {
        val encodedKey = readSessionKeys(preferences(), sender)
            .optJSONObject("keys")
            ?.optString(payload.getString("kid"))
            ?.takeIf { it.isNotEmpty() }
            ?: return null
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            Cipher.DECRYPT_MODE,
            SecretKeySpec(Base64.getDecoder().decode(encodedKey), "AES"),
            GCMParameterSpec(128, Base64.getDecoder().decode(payload.getString("iv"))),
        )
        val ciphertext = Base64.getDecoder().decode(payload.getString("ciphertext"))
        val plaintext = JSONObject(String(cipher.doFinal(ciphertext), Charsets.UTF_8))
        // Both people share the key, so the sender must be checked explicitly.
        if (plaintext.optString("from") != sender) return null
        when (plaintext.optString("kind")) {
            "chat" -> plaintext.optString("text").trim()
            "attachment-end" -> "Attachment: ${plaintext.optString("name")}"
            else -> null
        }
    }.getOrNull()

    private fun sendInlineReply(contact: String, text: String) {
        val recipient = contact.trim().lowercase()
        val reply = text.trim().take(4_000)
        if (recipient.isEmpty() || reply.isEmpty()) return
        val body = runCatching { sealReply(recipient, reply) }
            .onFailure { Log.w(LOG_TAG, "Could not encrypt inline reply.", it) }
            .getOrNull()
        val endpoint = apiEndpoint("/api/mailbox/store")
        if (body == null || endpoint == null) {
            replyNotSent(recipient)
            return
        }
        client.newCall(
            Request.Builder().url(endpoint)
                .post(body.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
                .build(),
        ).enqueue(object : okhttp3.Callback {
            override fun onFailure(call: okhttp3.Call, e: java.io.IOException) {
                Log.w(LOG_TAG, "Inline reply failed.", e)
                replyNotSent(recipient)
            }

            override fun onResponse(call: okhttp3.Call, response: Response) {
                response.use {
                    if (it.isSuccessful) {
                        // Also clears the spinner Android shows on the reply field.
                        getSystemService(NotificationManager::class.java)
                            .cancel(messageNotificationId(recipient))
                    } else {
                        Log.w(LOG_TAG, "Inline reply returned ${it.code}.")
                        replyNotSent(recipient)
                    }
                }
            }
        })
    }

    /** Returns null when the app has to complete the key exchange first. */
    private fun sealReply(recipient: String, text: String): JSONObject? {
        val token = authToken ?: return null
        val account = username ?: return null
        val session = readSessionKeys(preferences(), recipient)
        val reply = session.optJSONObject("reply") ?: return null
        val kid = reply.getString("kid")
        val key = session.getJSONObject("keys").getString(kid)
        val id = ByteArray(12).also(SecureRandom()::nextBytes)
        val message = JSONObject()
            .put("kind", "chat")
            .put("id", Base64.getUrlEncoder().encodeToString(id))
            .put("text", text)
            .put("sentAt", Instant.now().toString())
            .put("from", account)
        val sealed = seal(key, message)
        val digest = MessageDigest.getInstance("SHA-256").digest(
            "$kid.${sealed.getString("iv")}.${sealed.getString("ciphertext")}".toByteArray(),
        )
        // Lets the user's own devices, and only those, trust this as theirs.
        val own = seal(
            reply.getString("own"),
            JSONObject()
                .put("digest", Base64.getEncoder().encodeToString(digest))
                .put("key", key),
        )
        return JSONObject()
            .put("token", token)
            .put("contact", recipient)
            .put(
                "payload",
                sealed
                    .put("kind", "e2ee")
                    .put("v", 2)
                    .put("kid", kid)
                    .put("handshake", JSONObject(reply.getString("handshake")))
                    .put("own", own),
            )
    }

    /** Encrypts [content] the way the app does, into `iv` and `ciphertext`. */
    private fun seal(key: String, content: JSONObject): JSONObject {
        val iv = ByteArray(12).also(SecureRandom()::nextBytes)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(Base64.getDecoder().decode(key), "AES"),
            GCMParameterSpec(128, iv),
        )
        val sealed = cipher.doFinal(content.toString().toByteArray())
        return JSONObject()
            .put("iv", Base64.getEncoder().encodeToString(iv))
            .put("ciphertext", Base64.getEncoder().encodeToString(sealed))
    }

    private fun replyNotSent(contact: String) =
        showMessageNotification(contact, 1, "Your reply was not sent. Open Peep to reply.")
}
