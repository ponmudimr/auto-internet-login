package com.example.nw_man

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.ResultReceiver
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import java.io.OutputStreamWriter
import java.net.CookieManager
import java.net.CookiePolicy
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

/**
 * Owns college-Wi-Fi monitoring and captive-portal HTTP requests.
 *
 * Saved credentials are loaded from CredentialVault (Android Keystore-backed).
 * Captive-portal login is started automatically when a college Wi-Fi network
 * requires authentication, without requiring a notification tap.
 */
class WifiMonitorService : Service() {

    companion object {
        const val ACTION_START_MONITORING =
            "com.example.nw_man.action.START_MONITORING"
        const val ACTION_LOGIN =
            "com.example.nw_man.action.LOGIN"
        const val ACTION_DELETE_OLD_SESSION_AND_LOGIN =
            "com.example.nw_man.action.DELETE_OLD_SESSION_AND_LOGIN"
        const val ACTION_DELETE_OLD_SESSION =
            "com.example.nw_man.action.DELETE_OLD_SESSION"
        const val ACTION_STOP =
            "com.example.nw_man.action.STOP"
        const val ACTION_REFRESH_WIFI_STATE =
            "com.example.nw_man.action.REFRESH_WIFI_STATE"

        const val EXTRA_USERNAME = "username"
        const val EXTRA_PASSWORD = "password"
        const val EXTRA_RESULT_RECEIVER = "result_receiver"

        private const val TAG = "CollegeLogin"
        private const val CHANNEL_ID = "college_wifi_login"
        private const val FOREGROUND_CHANNEL_ID = "college_wifi_monitor"
        private const val FOREGROUND_NOTIFICATION_ID = 1000
        private const val SESSION_LIMIT_NOTIFICATION_ID = 1001
        private const val RESULT_NOTIFICATION_ID = 1002

        @Volatile
        private var flutterEventSink: EventChannel.EventSink? = null

        @Volatile
        private var latestState: Map<String, Any> = mapOf(
            "state" to "checking"
        )

        /** Called by MainActivity's EventChannel. It does not start or stop monitoring. */
        @JvmStatic
        fun attachEventSink(sink: EventChannel.EventSink?) {
            flutterEventSink = sink
            if (sink != null) {
                sink.success(latestState)
            }
        }
    }

    private lateinit var connectivityManager: ConnectivityManager
    private val networkExecutor = Executors.newSingleThreadExecutor()
    // Keep Wi-Fi refresh scheduling independent of the Android main thread.
    private val wifiRefreshExecutor: ScheduledExecutorService =
        Executors.newSingleThreadScheduledExecutor()

    @Volatile
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    @Volatile
    private var collegeWifiNetwork: Network? = null

    @Volatile
    private var lastLoginUsername: String? = null

    @Volatile
    private var lastLoginPassword: String? = null

    @Volatile
    private var notificationActionInProgress = false

    // Prevent repeated automatic login attempts for the same captive network.
    // This is reset when Android validates the network or the network is lost.
    @Volatile
    private var autoLoginAttemptedNetwork: Network? = null

    @Volatile
    private var autoLoginInProgressNetwork: Network? = null

    // Network currently being probed for the college portal (SSID-independent
    // detection used when Android hides the SSID from a background service).
    @Volatile
    private var portalProbeInProgressNetwork: Network? = null

    // Keep portal cookies across login, deletion, and redirect requests.
    private val portalCookieManager = CookieManager(
        null,
        CookiePolicy.ACCEPT_ALL
    )

    override fun onCreate() {
        super.onCreate()
        connectivityManager =
            getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        createNotificationChannel()
        refreshCredentialsFromVault()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Promote immediately: Android requires a prompt startForeground() call
        // after ContextCompat.startForegroundService().
        startForeground(
            FOREGROUND_NOTIFICATION_ID,
            buildForegroundNotification()
        )

        startMonitoring()

        // Refresh every start so edits made in the app are picked up by the
        // notification action, even if this service instance was already alive.
        refreshCredentialsFromVault()

        val commandIntent = intent ?: return START_STICKY

        when (commandIntent.action) {
            ACTION_LOGIN -> {
                val username = commandIntent.getStringExtra(EXTRA_USERNAME)
                val password = commandIntent.getStringExtra(EXTRA_PASSWORD)
                val receiver = getResultReceiver(commandIntent)
                handleLoginCommand(username, password, receiver)
            }

            ACTION_DELETE_OLD_SESSION_AND_LOGIN -> {
                val username = commandIntent.getStringExtra(EXTRA_USERNAME)
                val password = commandIntent.getStringExtra(EXTRA_PASSWORD)
                val receiver = getResultReceiver(commandIntent)
                handleDeleteAndLoginCommand(username, password, receiver)
            }

            ACTION_DELETE_OLD_SESSION -> {
                handleNotificationDeleteAction()
            }

            ACTION_STOP -> {
                stopMonitoring()
                stopForegroundCompat()
                stopSelf(startId)
            }

            ACTION_REFRESH_WIFI_STATE -> {
                // The Activity requests a fresh snapshot whenever it returns
                // to the foreground. This repairs stale/unknown callback state.
                refreshCurrentWifiState()
            }

            ACTION_START_MONITORING, null -> {
                // Monitoring is already started above. A null intent can occur
                // after a START_STICKY process recreation; credentials are not
                // available again until the app sends them.
            }
        }

        return START_STICKY
    }

    // ---------------------------------------------------------------------
    // FOREGROUND AND USER NOTIFICATIONS
    // ---------------------------------------------------------------------

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val alertChannel = NotificationChannel(
                CHANNEL_ID,
                "College Wi-Fi login",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Notifications about college Wi-Fi login"
            }
            val foregroundChannel = NotificationChannel(
                FOREGROUND_CHANNEL_ID,
                "College Wi-Fi monitoring",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Ongoing background college Wi-Fi monitoring"
            }

            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(alertChannel)
            manager.createNotificationChannel(foregroundChannel)
        }
    }

    private fun buildForegroundNotification(): Notification {
        val openAppIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentPendingIntent = openAppIntent?.let {
            PendingIntent.getActivity(
                this,
                2000,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        }

        return NotificationCompat.Builder(this, FOREGROUND_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_wifi)
            .setContentTitle("College Wi-Fi monitoring")
            .setContentText("Monitoring college Wi-Fi connection")
            .setContentIntent(contentPendingIntent)
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun hasNotificationPermission(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
    }

    private fun showSessionLimitNotification() {
        if (!hasNotificationPermission()) {
            Log.w(TAG, "Notification permission is not granted.")
            return
        }

        val actionIntent = Intent(
            this,
            NotificationActionReceiver::class.java
        ).apply {
            action = ACTION_DELETE_OLD_SESSION
        }

        val actionPendingIntent = PendingIntent.getBroadcast(
            this,
            2001,
            actionIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_wifi)
            .setContentTitle("College Wi-Fi login required")
            .setContentText("Another session is already active.")
            .setStyle(
                NotificationCompat.BigTextStyle().bigText(
                    "Another session is already active. " +
                        "Delete the old session and retry login?"
                )
            )
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .addAction(
                android.R.drawable.ic_menu_delete,
                "Delete old session & retry",
                actionPendingIntent
            )
            .build()

        NotificationManagerCompat.from(this)
            .notify(SESSION_LIMIT_NOTIFICATION_ID, notification)
    }

    private fun showResultNotification(
        title: String,
        message: String,
        success: Boolean
    ) {
        if (!hasNotificationPermission()) return

        // Status-bar icons must be white-on-transparent; the success/failure
        // meaning is carried by the title and text.
        val icon = R.drawable.ic_stat_wifi

        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(icon)
            .setContentTitle(title)
            .setContentText(message)
            .setStyle(NotificationCompat.BigTextStyle().bigText(message))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .build()

        NotificationManagerCompat.from(this)
            .notify(RESULT_NOTIFICATION_ID, notification)
    }

    // ---------------------------------------------------------------------
    // COMMAND HANDLING
    // ---------------------------------------------------------------------

    private fun handleLoginCommand(
        username: String?,
        password: String?,
        receiver: ResultReceiver?
    ) {
        if (username.isNullOrBlank() || password.isNullOrEmpty()) {
            sendResult(receiver, mapOf(
                "success" to false,
                "sessionLimit" to false,
                "httpCode" to -1,
                "message" to "Username and password are required."
            ))
            return
        }

        lastLoginUsername = username
        lastLoginPassword = password

        networkExecutor.execute {
            val network = collegeWifiNetwork
            val result = if (network == null) {
                mapOf(
                    "success" to false,
                    "sessionLimit" to false,
                    "httpCode" to -1,
                    "message" to "College Wi-Fi is not connected."
                )
            } else {
                performLogin(network, username, password)
            }
            sendResult(receiver, result)
        }
    }

    private fun handleDeleteAndLoginCommand(
        username: String?,
        password: String?,
        receiver: ResultReceiver?
    ) {
        if (username.isNullOrBlank() || password.isNullOrEmpty()) {
            sendResult(receiver, mapOf(
                "success" to false,
                "sessionLimit" to false,
                "httpCode" to -1,
                "message" to "Username and password are required.",
                "oldSessionDeleted" to false
            ))
            return
        }

        lastLoginUsername = username
        lastLoginPassword = password

        networkExecutor.execute {
            val network = collegeWifiNetwork
            val finalResult: Map<String, Any> = if (network == null) {
                mapOf(
                    "success" to false,
                    "message" to "College Wi-Fi is not connected.",
                    "oldSessionDeleted" to false
                )
            } else {
                val deletionResult = deleteOldSession(network, username, password)
                if (deletionResult["success"] == true) {
                    performLogin(network, username, password) +
                        ("oldSessionDeleted" to true)
                } else {
                    deletionResult + ("oldSessionDeleted" to false)
                }
            }
            sendResult(receiver, finalResult)
        }
    }

    /**
     * Refreshes the in-memory copy from encrypted storage.
     * A missing/corrupt vault entry does not overwrite an existing in-memory
     * credential pair, but a valid saved pair always replaces it.
     */
    private fun refreshCredentialsFromVault() {
        val savedCredentials = CredentialVault.load(this) ?: return
        lastLoginUsername = savedCredentials.first
        lastLoginPassword = savedCredentials.second
    }

    private fun handleNotificationDeleteAction() {
        if (notificationActionInProgress) return

        // The receiver may have started a brand-new service process. Read the
        // encrypted vault here as well, immediately before using credentials.
        refreshCredentialsFromVault()

        val username = lastLoginUsername
        val password = lastLoginPassword

        if (username.isNullOrBlank() || password.isNullOrEmpty()) {
            showResultNotification(
                "Cannot delete old session",
                "Open the app and try connecting again.",
                false
            )
            return
        }

        networkExecutor.execute {
            notificationActionInProgress = true
            NotificationManagerCompat.from(this)
                .cancel(SESSION_LIMIT_NOTIFICATION_ID)

            try {
                val network = collegeWifiNetwork
                if (network == null) {
                    showResultNotification(
                        "College Wi-Fi unavailable",
                        "Connect to college Wi-Fi and try again.",
                        false
                    )
                    return@execute
                }

                Log.d(TAG, "Notification action: deleting old session.")
                val deletionResult = deleteOldSession(
                    network,
                    username,
                    password
                )

                if (deletionResult["success"] == true) {
                    Log.d(TAG, "Old session deleted. Retrying login.")
                    val loginResult = performLogin(
                        network,
                        username,
                        password
                    )
                    val loginSuccessful = loginResult["success"] == true

                    showResultNotification(
                        if (loginSuccessful) {
                            "College Wi-Fi connected"
                        } else {
                            "Login retry failed"
                        },
                        loginResult["message"]?.toString()
                            ?: "Login process finished.",
                        loginSuccessful
                    )
                } else {
                    showResultNotification(
                        "Old session deletion failed",
                        deletionResult["message"]?.toString()
                            ?: "The portal did not delete the old session.",
                        false
                    )
                }
            } catch (e: Exception) {
                Log.e(TAG, "Notification action failed.", e)
                showResultNotification(
                    "Wi-Fi action failed",
                    "An unexpected error occurred while processing the request.",
                    false
                )
            } finally {
                notificationActionInProgress = false
            }
        }
    }

    private fun getResultReceiver(intent: Intent): ResultReceiver? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(
                EXTRA_RESULT_RECEIVER,
                ResultReceiver::class.java
            )
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra<ResultReceiver>(EXTRA_RESULT_RECEIVER)
        }
    }

    private fun sendResult(
        receiver: ResultReceiver?,
        result: Map<String, Any>
    ) {
        if (receiver == null) return

        val bundle = Bundle()
        result.forEach { (key, value) ->
            when (value) {
                is Boolean -> bundle.putBoolean(key, value)
                is Int -> bundle.putInt(key, value)
                is Long -> bundle.putLong(key, value)
                is String -> bundle.putString(key, value)
                is Double -> bundle.putDouble(key, value)
                is Float -> bundle.putFloat(key, value)
            }
        }
        receiver.send(0, bundle)
    }

    // ---------------------------------------------------------------------
    // FLUTTER EVENT STREAM
    // ---------------------------------------------------------------------

    private fun sendToFlutter(data: Map<String, Any>) {
        latestState = data
        val sink = flutterEventSink ?: return
        // Network callbacks are delivered on the app's connectivity thread.
        // EventChannel.EventSink is safe to call through the main thread.
        android.os.Handler(mainLooper).post {
            flutterEventSink?.success(data)
        }
    }

    private fun hasWifiPermission(): Boolean {
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED
    }

    // ---------------------------------------------------------------------
    // WIFI MONITORING
    // ---------------------------------------------------------------------

    private fun startMonitoring() {
        if (networkCallback != null) return

        if (!hasWifiPermission()) {
            Log.w(TAG, "Cannot start Wi-Fi monitoring: ACCESS_FINE_LOCATION permission is not granted.")
            sendToFlutter(mapOf(
                "state" to "permissionRequired",
                "message" to "Location permission is required to read Wi-Fi SSID."
            ))
            return
        }

        val callback = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            object : ConnectivityManager.NetworkCallback(
                ConnectivityManager.NetworkCallback.FLAG_INCLUDE_LOCATION_INFO
            ) {
                override fun onAvailable(network: Network) {
                    Log.d(TAG, "Wi-Fi network became available: $network")
                    // The default network can remain mobile data while this Wi-Fi
                    // waits for portal authentication. Re-scan Wi-Fi networks
                    // from the service itself; do not wait for the Activity.
                    sendToFlutter(mapOf("state" to "checking"))
                    wifiRefreshExecutor.schedule({
                        if (networkCallback != null) {
                            Log.d(TAG, "Running 1.2s background Wi-Fi refresh after onAvailable: $network")
                            refreshCurrentWifiState("onAvailable + 1.2s")
                        } else {
                            Log.d(TAG, "Skipping delayed Wi-Fi refresh: network callback is no longer registered.")
                        }
                    }, 1200, TimeUnit.MILLISECONDS)
                    wifiRefreshExecutor.schedule({
                        if (networkCallback != null) {
                            Log.d(TAG, "Running 3.5s background Wi-Fi refresh after onAvailable: $network")
                            refreshCurrentWifiState("onAvailable + 3.5s")
                        } else {
                            Log.d(TAG, "Skipping delayed Wi-Fi refresh: network callback is no longer registered.")
                        }
                    }, 3500, TimeUnit.MILLISECONDS)
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    capabilities: NetworkCapabilities
                ) {
                    val callbackWifiInfo = capabilities.transportInfo as? WifiInfo
                    Log.d(
                        TAG,
                        "onCapabilitiesChanged: network=$network, wifi=${capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)}, " +
                            "ssid=${resolveSsid(callbackWifiInfo)}, validated=${capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)}, " +
                            "captive=${capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)}"
                    )
                    handleCapabilities(network, capabilities)
                }

                override fun onLost(network: Network) {
                    if (collegeWifiNetwork == network) {
                        collegeWifiNetwork = null
                        if (autoLoginAttemptedNetwork == network) {
                            autoLoginAttemptedNetwork = null
                        }
                        handleNetworkLost()
                    }
                }
            }
        } else {
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    Log.d(TAG, "Wi-Fi network became available: $network")
                    // The default network can remain mobile data while this Wi-Fi
                    // waits for portal authentication. Re-scan Wi-Fi networks
                    // from the service itself; do not wait for the Activity.
                    sendToFlutter(mapOf("state" to "checking"))
                    wifiRefreshExecutor.schedule({
                        if (networkCallback != null) {
                            Log.d(TAG, "Running 1.2s background Wi-Fi refresh after onAvailable: $network")
                            refreshCurrentWifiState("onAvailable + 1.2s")
                        } else {
                            Log.d(TAG, "Skipping delayed Wi-Fi refresh: network callback is no longer registered.")
                        }
                    }, 1200, TimeUnit.MILLISECONDS)
                    wifiRefreshExecutor.schedule({
                        if (networkCallback != null) {
                            Log.d(TAG, "Running 3.5s background Wi-Fi refresh after onAvailable: $network")
                            refreshCurrentWifiState("onAvailable + 3.5s")
                        } else {
                            Log.d(TAG, "Skipping delayed Wi-Fi refresh: network callback is no longer registered.")
                        }
                    }, 3500, TimeUnit.MILLISECONDS)
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    capabilities: NetworkCapabilities
                ) {
                    val callbackWifiInfo = capabilities.transportInfo as? WifiInfo
                    Log.d(
                        TAG,
                        "onCapabilitiesChanged: network=$network, wifi=${capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)}, " +
                            "ssid=${resolveSsid(callbackWifiInfo)}, validated=${capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)}, " +
                            "captive=${capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)}"
                    )
                    handleCapabilities(network, capabilities)
                }

                override fun onLost(network: Network) {
                    if (collegeWifiNetwork == network) {
                        collegeWifiNetwork = null
                        if (autoLoginAttemptedNetwork == network) {
                            autoLoginAttemptedNetwork = null
                        }
                        handleNetworkLost()
                    }
                }
            }
        }

        try {
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build()

            connectivityManager.registerNetworkCallback(request, callback)
            networkCallback = callback
        } catch (e: Exception) {
            Log.e(TAG, "Could not register Wi-Fi network callback.", e)
            sendToFlutter(mapOf(
                "state" to "monitorError",
                "message" to (e.message ?: "Could not monitor Wi-Fi.")
            ))
        }
    }

    /**
     * SSID can temporarily be redacted from NetworkCapabilities even when the
     * device is connected. Fall back to WifiManager's connection info rather
     * than treating that transient value as a different/non-college network.
     */
    @Suppress("DEPRECATION")
    private fun resolveSsid(capabilityWifiInfo: WifiInfo?): String {
        fun clean(value: String?): String? {
            val cleaned = value
                ?.removeSurrounding("\"")
                ?.trim()
                ?: return null
            return cleaned.takeIf {
                it.isNotBlank() &&
                    it != "<unknown ssid>" &&
                    it != "unknown" &&
                    it != "0x"
            }
        }

        clean(capabilityWifiInfo?.ssid)?.let {
            Log.d(TAG, "SSID resolved from NetworkCapabilities WifiInfo: $it")
            return it
        }

        Log.d(TAG, "NetworkCapabilities WifiInfo SSID unavailable; trying WifiManager.connectionInfo")
        return try {
            val wifiManager = applicationContext
                .getSystemService(Context.WIFI_SERVICE) as WifiManager
            val fallbackSsid = clean(wifiManager.connectionInfo?.ssid) ?: "Unknown"
            Log.d(TAG, "SSID resolved from WifiManager.connectionInfo: $fallbackSsid")
            fallbackSsid
        } catch (e: Exception) {
            Log.w(TAG, "Could not resolve the current Wi-Fi SSID.", e)
            "Unknown"
        }
    }

    /**
     * Re-read Wi-Fi networks when the app returns to foreground.
     *
     * Do NOT use ConnectivityManager.activeNetwork here: while an unvalidated
     * college Wi-Fi waits for portal login, Android can keep mobile data as
     * the default/active network. The Wi-Fi network still exists separately
     * and must be found through allNetworks.
     */
    @Suppress("DEPRECATION")
    private fun refreshCurrentWifiState(source: String = "unspecified") {
        try {
            val allNetworks = connectivityManager.allNetworks
            Log.d(TAG, "refreshCurrentWifiState($source): allNetworks=${allNetworks.size}")
            val wifiNetworks = allNetworks.mapNotNull { network ->
                val capabilities = connectivityManager.getNetworkCapabilities(network)
                    ?: return@mapNotNull null
                if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    val info = capabilities.transportInfo as? WifiInfo
                    val resolvedSsid = resolveSsid(info)
                    Log.d(
                        TAG,
                        "refresh($source): WIFI network=$network, ssid=$resolvedSsid, " +
                            "transportInfo=${info != null}, validated=${capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)}, " +
                            "captive=${capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)}"
                    )
                    Pair(network, capabilities)
                } else {
                    Log.d(TAG, "refresh($source): ignoring non-Wi-Fi network=$network")
                    null
                }
            }

            Log.d(TAG, "refresh($source): wifiNetworks=${wifiNetworks.size}")
            if (wifiNetworks.isEmpty()) {
                Log.d(TAG, "No Wi-Fi network is currently available; default network may be mobile data.")
                sendToFlutter(mapOf(
                    "state" to "checking",
                    "ssid" to "None",
                    "isWifi" to false,
                    "isCollegeWifi" to false,
                    "message" to "Waiting for a Wi-Fi connection."
                ))
                return
            }

            // Prefer the college SSID if more than one Wi-Fi network is exposed.
            // Each request is evaluated against its own Network, not mobile data.
            val orderedNetworks = wifiNetworks.sortedByDescending { (_, capabilities) ->
                val info = capabilities.transportInfo as? WifiInfo
                val name = resolveSsid(info)
                name == "BIT-PUBLIC" || name.startsWith("BIT-")
            }

            orderedNetworks.forEach { (network, capabilities) ->
                handleCapabilities(network, capabilities)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Could not refresh current Wi-Fi state.", e)
            sendToFlutter(mapOf("state" to "checking"))
        }
    }

    private fun handleCapabilities(
        network: Network,
        capabilities: NetworkCapabilities
    ) {
        val isWifi = capabilities.hasTransport(
            NetworkCapabilities.TRANSPORT_WIFI
        )

        val wifiInfo = capabilities.transportInfo as? WifiInfo
        val ssid = if (isWifi) {
            resolveSsid(wifiInfo)
        } else {
            "Not connected to Wi-Fi"
        }

        val ssidHidden = isWifi && ssid == "Unknown"
        val isCollegeBySsid = isWifi &&
            (ssid == "BIT-PUBLIC" || ssid.startsWith("BIT-"))

        // Background services often get "<unknown ssid>" from Android. In that
        // case the portal probe below can confirm this Network is college
        // Wi-Fi (it sets collegeWifiNetwork), so keep that confirmation.
        val isCollegeByPortal = ssidHidden && collegeWifiNetwork == network
        val isCollegeWifi = isCollegeBySsid || isCollegeByPortal

        if (isCollegeBySsid) {
            collegeWifiNetwork = network
        } else if (!ssidHidden && collegeWifiNetwork == network) {
            collegeWifiNetwork = null
        }

        val captivePortalDetected = capabilities.hasCapability(
            NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL
        )
        val internetValidated = capabilities.hasCapability(
            NetworkCapabilities.NET_CAPABILITY_VALIDATED
        )
        // Android may keep mobile data as the default network and omit the
        // CAPTIVE_PORTAL capability for the connected college Wi-Fi. For this
        // app's known college SSIDs, lack of VALIDATED internet is sufficient
        // to start the portal login on this exact Wi-Fi Network.
        val loginRequired = isCollegeWifi && !internetValidated

        Log.d(
            TAG,
            "handleCapabilities: network=$network, isWifi=$isWifi, ssid=$ssid, college=$isCollegeWifi, " +
                "validated=$internetValidated, captive=$captivePortalDetected, loginRequired=$loginRequired"
        )

        // A validated connection is a new clean state. If this same Wi-Fi
        // later becomes captive again, it is eligible for another auto-login.
        if (internetValidated || !isCollegeWifi) {
            if (autoLoginAttemptedNetwork == network) {
                autoLoginAttemptedNetwork = null
            }
        }

        if (loginRequired) {
            startAutomaticLoginIfNeeded(network)
        } else if (ssidHidden && !internetValidated && !isCollegeWifi) {
            Log.d(TAG, "SSID hidden for network=$network; probing college portal instead.")
            probePortalAndStartLogin(network)
        }

        sendToFlutter(mapOf(
            "state" to "updated",
            "ssid" to ssid,
            "isWifi" to isWifi,
            "isCollegeWifi" to isCollegeWifi,
            "captivePortalDetected" to captivePortalDetected,
            "internetValidated" to internetValidated,
            "loginRequired" to loginRequired
        ))
    }

    /**
     * SSID-independent college Wi-Fi detection.
     *
     * When Android hides the SSID from the background service, try to reach
     * the college portal through this exact Wi-Fi Network. If it answers, this
     * is college Wi-Fi and the normal automatic login is started. This only
     * changes WHEN login starts; old-session deletion still needs the
     * notification tap.
     */
    private fun probePortalAndStartLogin(network: Network) {
        val shouldProbe = synchronized(this) {
            if (portalProbeInProgressNetwork == network ||
                autoLoginAttemptedNetwork == network ||
                autoLoginInProgressNetwork == network
            ) {
                false
            } else {
                portalProbeInProgressNetwork = network
                true
            }
        }
        if (!shouldProbe) return

        wifiRefreshExecutor.execute {
            try {
                // Give the gateway a moment to come up after association.
                Thread.sleep(800)
                var reachable = false
                for (attempt in 1..3) {
                    reachable = isCollegePortalReachable(network)
                    Log.d(TAG, "Portal probe attempt $attempt on $network: reachable=$reachable")
                    if (reachable) break
                    Thread.sleep(1500)
                }
                if (reachable) {
                    collegeWifiNetwork = network
                    Log.d(TAG, "College portal reachable on hidden-SSID network=$network; starting login.")
                    startAutomaticLoginIfNeeded(network)
                }
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
            } catch (e: Exception) {
                Log.w(TAG, "Portal probe failed.", e)
            } finally {
                synchronized(this) {
                    if (portalProbeInProgressNetwork == network) {
                        portalProbeInProgressNetwork = null
                    }
                }
            }
        }
    }

    private fun isCollegePortalReachable(network: Network): Boolean {
        return try {
            network.socketFactory.createSocket().use { socket ->
                socket.connect(InetSocketAddress("172.16.0.200", 2280), 2500)
                true
            }
        } catch (e: Exception) {
            false
        }
    }

    /**
     * Starts one background login when a known college Wi-Fi network has no
     * validated internet. Repeated NetworkCallback updates for the same
     * network are ignored, preventing duplicate portal POSTs.
     */
    private fun startAutomaticLoginIfNeeded(network: Network) {
        val shouldStart = synchronized(this) {
            if (autoLoginAttemptedNetwork == network ||
                autoLoginInProgressNetwork == network
            ) {
                false
            } else {
                autoLoginAttemptedNetwork = network
                autoLoginInProgressNetwork = network
                true
            }
        }
        if (!shouldStart) {
            Log.d(TAG, "Automatic login skipped: already attempted/in progress for network=$network")
            return
        }

        Log.d(TAG, "Automatic login queued for Wi-Fi network=$network")
        networkExecutor.execute {
            try {
                // Allow association and the portal gateway to settle.
                Thread.sleep(1200)

                refreshCredentialsFromVault()
                val username = lastLoginUsername
                val password = lastLoginPassword

                if (username.isNullOrBlank() || password.isNullOrEmpty()) {
                    val message = "Save your college Wi-Fi credentials in the app first."
                    showResultNotification(
                        "College Wi-Fi credentials missing",
                        message,
                        false
                    )
                    sendToFlutter(mapOf(
                        "state" to "autoLoginFailed",
                        "message" to message
                    ))
                    return@execute
                }

                Log.d(TAG, "Unvalidated college Wi-Fi detected; starting background login.")
                var loginResult = performLogin(network, username, password)

                // Retry only normal login if the portal is not ready. If the
                // portal reports a concurrent-session limit, preserve the
                // notification confirmation flow; never delete automatically.
                if (loginResult["sessionLimit"] != true &&
                    loginResult["success"] != true
                ) {
                    for (retryIndex in 0 until 2) {
                        Log.d(
                            TAG,
                            "Background login attempt ${retryIndex + 1} failed; retrying."
                        )
                        Thread.sleep(3000)
                        loginResult = performLogin(network, username, password)
                        if (loginResult["success"] == true ||
                            loginResult["sessionLimit"] == true
                        ) {
                            break
                        }
                    }
                }

                val success = loginResult["success"] == true
                val sessionLimit = loginResult["sessionLimit"] == true

                if (success) {
                    NotificationManagerCompat.from(this)
                        .cancel(SESSION_LIMIT_NOTIFICATION_ID)
                }

                // Session-limit notifications remain actionable and require
                // the user to confirm old-session deletion.
                if (!sessionLimit) {
                    val message = loginResult["message"]?.toString()
                        ?: "Automatic login process finished."
                    showResultNotification(
                        if (success) {
                            "College Wi-Fi connected"
                        } else {
                            "Automatic Wi-Fi login failed"
                        },
                        message,
                        success
                    )
                }

                val state = when {
                    success -> "autoLoginSucceeded"
                    sessionLimit -> "sessionLimit"
                    else -> "autoLoginFailed"
                }
                sendToFlutter(loginResult + mapOf("state" to state))
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                Log.w(TAG, "Background login was interrupted.", e)
            } catch (e: Exception) {
                Log.e(TAG, "Unexpected background login error.", e)
                sendToFlutter(mapOf(
                    "state" to "autoLoginFailed",
                    "message" to "Background login could not be completed."
                ))
            } finally {
                synchronized(this) {
                    if (autoLoginInProgressNetwork == network) {
                        autoLoginInProgressNetwork = null
                    }
                }
            }
        }
    }

    private fun handleNetworkLost() {
        sendToFlutter(mapOf(
            "state" to "disconnected",
            "ssid" to "None",
            "isWifi" to false,
            "isCollegeWifi" to false,
            "captivePortalDetected" to false,
            "internetValidated" to false,
            "loginRequired" to false
        ))
    }

    private fun stopMonitoring() {
        val callback = networkCallback
        if (callback != null) {
            try {
                connectivityManager.unregisterNetworkCallback(callback)
            } catch (_: Exception) {
                // The callback may already have been unregistered.
            }
        }
        networkCallback = null
        collegeWifiNetwork = null
    }

    // ---------------------------------------------------------------------
    // COOKIE HELPERS
    // ---------------------------------------------------------------------

    private fun applyPortalCookies(
        connection: HttpURLConnection,
        url: URL
    ) {
        val cookies = portalCookieManager.get(url.toURI(), emptyMap())
        cookies.forEach { (key, values) ->
            values.forEach { value ->
                connection.addRequestProperty(key, value)
            }
        }
    }

    private fun savePortalCookies(
        connection: HttpURLConnection,
        url: URL
    ) {
        portalCookieManager.put(url.toURI(), connection.headerFields)
    }

    // ---------------------------------------------------------------------
    // PORTAL LOGIN
    // ---------------------------------------------------------------------

    private fun performLogin(
        network: Network,
        username: String,
        password: String
    ): Map<String, Any> {
        var connection: HttpURLConnection? = null

        return try {
            val url = URL(
                "http://172.16.0.200:2280/submit/user_login.php"
            )
            connection = network.openConnection(url) as HttpURLConnection
            connection.requestMethod = "POST"
            connection.connectTimeout = 15000
            connection.readTimeout = 15000
            connection.doOutput = true
            connection.doInput = true
            connection.useCaches = false
            connection.instanceFollowRedirects = false
            connection.setRequestProperty(
                "Content-Type",
                "application/x-www-form-urlencoded"
            )
            connection.setRequestProperty("Accept", "text/html,*/*")
            applyPortalCookies(connection, url)

            fun encode(value: String): String =
                URLEncoder.encode(value, "UTF-8")

            val postData = listOf(
                "usrname" to username,
                "newpasswd" to password,
                "terms" to "on",
                "page_sid" to "internal",
                "org_url" to "http://www.msftconnecttest.com/redirect"
            ).joinToString("&") {
                "${encode(it.first)}=${encode(it.second)}"
            }

            OutputStreamWriter(
                connection.outputStream,
                Charsets.UTF_8
            ).use { writer ->
                writer.write(postData)
                writer.flush()
            }

            val responseCode = connection.responseCode
            val responseBody = (
                if (responseCode in 200..299) {
                    connection.inputStream
                } else {
                    connection.errorStream
                }
            )?.bufferedReader()?.use { it.readText() } ?: ""

            savePortalCookies(connection, url)

            if (responseBody.contains(
                    "Concurrent logins exceeded configured limit",
                    ignoreCase = true
                )
            ) {
                Log.d(TAG, "Concurrent login limit detected.")
                android.os.Handler(mainLooper).post {
                    showSessionLimitNotification()
                }
                return mapOf(
                    "success" to false,
                    "sessionLimit" to true,
                    "httpCode" to responseCode,
                    "message" to "Another session is already active."
                )
            }

            val loginSuccessful = responseCode in 200..299 &&
                responseBody.contains("Login successful.", ignoreCase = true)

            if (!loginSuccessful) {
                return mapOf(
                    "success" to false,
                    "sessionLimit" to false,
                    "httpCode" to responseCode,
                    "message" to "Portal did not confirm successful login."
                )
            }

            // Follow the portal's JavaScript redirect using the same cookies.
            val redirectUrl =
                "http://172.16.0.200:2281/submit/direct_me.php" +
                    "?url=http://www.msftconnecttest.com/redirect"
            val redirectURL = URL(redirectUrl)
            val redirectConnection =
                network.openConnection(redirectURL) as HttpURLConnection

            try {
                redirectConnection.requestMethod = "GET"
                redirectConnection.instanceFollowRedirects = false
                redirectConnection.connectTimeout = 15000
                redirectConnection.readTimeout = 15000
                applyPortalCookies(redirectConnection, redirectURL)

                val redirectCode = redirectConnection.responseCode
                savePortalCookies(redirectConnection, redirectURL)

                Log.d(TAG, "Redirect response code: $redirectCode")
                Log.d(
                    TAG,
                    "Redirect location: ${redirectConnection.getHeaderField("Location")}"
                )
            } finally {
                redirectConnection.disconnect()
            }

            connectivityManager.reportNetworkConnectivity(network, true)
            Log.d(TAG, "Requested Android to recheck Wi-Fi connectivity.")

            mapOf(
                "success" to true,
                "sessionLimit" to false,
                "httpCode" to responseCode,
                "message" to "Portal accepted the login request."
            )
        } catch (e: Exception) {
            Log.e(TAG, "Login error", e)
            mapOf(
                "success" to false,
                "sessionLimit" to false,
                "httpCode" to -1,
                "message" to "Could not reach the college login portal."
            )
        } finally {
            connection?.disconnect()
        }
    }

    // ---------------------------------------------------------------------
    // DELETE OLD PORTAL SESSION
    // ---------------------------------------------------------------------

    private fun deleteOldSession(
        network: Network,
        username: String,
        password: String
    ): Map<String, Any> {
        return try {
            fun encode(value: String): String =
                URLEncoder.encode(value, "UTF-8")

            // First request: open the old-session deletion page.
            val pageUrl = URL(
                "http://172.16.0.200:2280/cportal/ip/del_old_session_by_auth.php"
            )
            val getConnection =
                network.openConnection(pageUrl) as HttpURLConnection

            try {
                getConnection.requestMethod = "GET"
                getConnection.connectTimeout = 15000
                getConnection.readTimeout = 15000
                getConnection.instanceFollowRedirects = false
                applyPortalCookies(getConnection, pageUrl)

                val getCode = getConnection.responseCode
                val getBody = (
                    if (getCode in 200..299) {
                        getConnection.inputStream
                    } else {
                        getConnection.errorStream
                    }
                )?.bufferedReader()?.use { it.readText() } ?: ""

                savePortalCookies(getConnection, pageUrl)

                if (getCode !in 200..299 ||
                    !getBody.contains(
                        "Hotspot Logout User Sessions",
                        ignoreCase = true
                    )
                ) {
                    return mapOf(
                        "success" to false,
                        "message" to "Could not open the old-session deletion page."
                    )
                }
            } finally {
                getConnection.disconnect()
            }

            // Second request: submit the deletion form.
            val postUrl = URL(
                "http://172.16.0.200:2280/submit/del_old_user_session.php"
            )
            val postConnection =
                network.openConnection(postUrl) as HttpURLConnection

            try {
                postConnection.requestMethod = "POST"
                postConnection.connectTimeout = 15000
                postConnection.readTimeout = 15000
                postConnection.doOutput = true
                postConnection.doInput = true
                postConnection.useCaches = false
                postConnection.instanceFollowRedirects = false
                postConnection.setRequestProperty(
                    "Content-Type",
                    "application/x-www-form-urlencoded"
                )
                postConnection.setRequestProperty("Accept", "text/html,*/*")
                applyPortalCookies(postConnection, postUrl)

                val postData = listOf(
                    "pcomp" to "hotspot",
                    "usrname" to username,
                    "newpasswd" to password
                ).joinToString("&") {
                    "${encode(it.first)}=${encode(it.second)}"
                }

                OutputStreamWriter(
                    postConnection.outputStream,
                    Charsets.UTF_8
                ).use { writer ->
                    writer.write(postData)
                    writer.flush()
                }

                val responseCode = postConnection.responseCode
                val responseBody = (
                    if (responseCode in 200..299) {
                        postConnection.inputStream
                    } else {
                        postConnection.errorStream
                    }
                )?.bufferedReader()?.use { it.readText() } ?: ""

                savePortalCookies(postConnection, postUrl)
                Log.d(TAG, "Old session deletion HTTP code: $responseCode")

                val deleted = responseCode in 200..299 &&
                    responseBody.contains(
                        "Deleted 1 old session.",
                        ignoreCase = true
                    )

                if (deleted) {
                    Log.d(TAG, "Old session deleted successfully.")
                    mapOf(
                        "success" to true,
                        "message" to "Old session deleted successfully."
                    )
                } else {
                    Log.e(TAG, "Portal did not confirm old-session deletion.")
                    mapOf(
                        "success" to false,
                        "message" to "The portal did not confirm old-session deletion."
                    )
                }
            } finally {
                postConnection.disconnect()
            }
        } catch (e: Exception) {
            Log.e(TAG, "Old session deletion failed", e)
            mapOf(
                "success" to false,
                "message" to "Could not delete the old session."
            )
        }
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    override fun onDestroy() {
        stopMonitoring()
        wifiRefreshExecutor.shutdownNow()
        networkExecutor.shutdown()
        super.onDestroy()
    }
}
