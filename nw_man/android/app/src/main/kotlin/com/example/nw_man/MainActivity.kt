package com.example.nw_man

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.ResultReceiver
import android.content.ActivityNotFoundException
import android.provider.Settings
import androidx.core.location.LocationManagerCompat
import android.location.LocationManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter/Android bridge only.
 *
 * Wi-Fi monitoring, portal requests, cookies, and notifications are owned by
 * WifiMonitorService. This Activity forwards Flutter commands to that service
 * and forwards service events/results back to Flutter.
 */
class MainActivity : FlutterActivity() {

    companion object {
        private const val EVENT_CHANNEL =
            "com.example.nw_man/wifi_events"
        private const val METHOD_CHANNEL =
            "com.example.nw_man/login"
        private const val CREDENTIAL_CHANNEL =
            "com.example.nw_man/credentials"
        private const val SETUP_CHANNEL =
            "com.example.nw_man/setup"

        private const val PERMISSION_REQUEST_CODE = 1003
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        requestRequiredPermissions()
    }

    override fun onResume() {
        super.onResume()

        // Request a fresh Wi-Fi snapshot whenever the app returns to foreground.
        val locationGranted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        if (locationGranted) {
            refreshMonitoringService()
        }
    }

    // ---------------------------------------------------------------------
    // RUNTIME PERMISSIONS AND SERVICE STARTUP
    // ---------------------------------------------------------------------

    private fun requestRequiredPermissions() {
        val permissions = mutableListOf(
            Manifest.permission.ACCESS_FINE_LOCATION
        )

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            permissions.add(Manifest.permission.POST_NOTIFICATIONS)
        }

        val missingPermissions = permissions.filter {
            ContextCompat.checkSelfPermission(this, it) !=
                PackageManager.PERMISSION_GRANTED
        }

        if (missingPermissions.isEmpty()) {
            startMonitoringService()
        } else {
            ActivityCompat.requestPermissions(
                this,
                missingPermissions.toTypedArray(),
                PERMISSION_REQUEST_CODE
            )
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(
            requestCode,
            permissions,
            grantResults
        )

        if (requestCode == PERMISSION_REQUEST_CODE) {
            val locationGranted =
                ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.ACCESS_FINE_LOCATION
                ) == PackageManager.PERMISSION_GRANTED

            if (locationGranted) {
                startMonitoringService()
            }
        }
    }

    private fun startMonitoringService() {
        val serviceIntent = Intent(
            this,
            WifiMonitorService::class.java
        ).apply {
            action = WifiMonitorService.ACTION_START_MONITORING
        }

        try {
            ContextCompat.startForegroundService(this, serviceIntent)
        } catch (e: Exception) {
            android.util.Log.e(
                "CollegeLogin",
                "Could not start Wi-Fi monitoring service.",
                e
            )
        }
    }

    private fun refreshMonitoringService() {
        val serviceIntent = Intent(
            this,
            WifiMonitorService::class.java
        ).apply {
            action = WifiMonitorService.ACTION_REFRESH_WIFI_STATE
        }

        try {
            ContextCompat.startForegroundService(this, serviceIntent)
        } catch (e: Exception) {
            android.util.Log.e(
                "CollegeLogin",
                "Could not refresh Wi-Fi monitoring state.",
                e
            )
        }
    }

    // ---------------------------------------------------------------------
    // FLUTTER CHANNELS
    // ---------------------------------------------------------------------

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            EVENT_CHANNEL
        ).setStreamHandler(object : EventChannel.StreamHandler {

            override fun onListen(
                arguments: Any?,
                events: EventChannel.EventSink
            ) {
                // The service owns its lifecycle. Listening only attaches the
                // Flutter sink; cancelling the stream must not stop monitoring.
                WifiMonitorService.attachEventSink(events)
            }

            override fun onCancel(arguments: Any?) {
                WifiMonitorService.attachEventSink(null)
            }
        })

        // Flutter Secure Storage remains the primary credential store.
        // This channel mirrors credentials into the Android Keystore vault so
        // the native foreground service can use them without a Flutter UI.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CREDENTIAL_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "saveCredentials" -> {
                    val username = call.argument<String>("username")
                    val password = call.argument<String>("password")

                    if (username.isNullOrBlank() || password.isNullOrBlank()) {
                        result.error(
                            "INVALID_CREDENTIALS",
                            "Username and password are required.",
                            null
                        )
                    } else {
                        try {
                            CredentialVault.save(this, username, password)
                            result.success(null)
                        } catch (e: Exception) {
                            android.util.Log.e(
                                "CollegeLogin",
                                "Could not save encrypted Wi-Fi credentials.",
                                e
                            )
                            result.error(
                                "CREDENTIAL_SAVE_FAILED",
                                "Could not securely save Wi-Fi credentials.",
                                null
                            )
                        }
                    }
                }

                "deleteCredentials" -> {
                    try {
                        CredentialVault.delete(this)
                        result.success(null)
                    } catch (e: Exception) {
                        android.util.Log.e(
                            "CollegeLogin",
                            "Could not delete encrypted Wi-Fi credentials.",
                            e
                        )
                        result.error(
                            "CREDENTIAL_DELETE_FAILED",
                            "Could not delete the saved Wi-Fi credentials.",
                            null
                        )
                    }
                }

                else -> result.notImplemented()
            }
        }

        // Setup/onboarding helpers: permission, location-service and battery
        // status, plus shortcuts into the right Android settings screens.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SETUP_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getSetupStatus" -> result.success(getSetupStatus())

                "requestPermissions" -> {
                    requestRequiredPermissions()
                    result.success(null)
                }

                "openLocationSettings" -> {
                    openSettingsSafely(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
                    result.success(null)
                }

                "requestBatteryUnrestricted" -> {
                    val direct = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                        .setData(Uri.parse("package:$packageName"))
                    val opened = openSettingsSafely(direct) ||
                        openSettingsSafely(
                            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        )
                    result.success(opened)
                }

                "openAppSettings" -> {
                    openSettingsSafely(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                            .setData(Uri.parse("package:$packageName"))
                    )
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            METHOD_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "login" -> {
                    val username = call.argument<String>("username")
                    val password = call.argument<String>("password")

                    if (username.isNullOrBlank() || password.isNullOrEmpty()) {
                        result.error(
                            "INVALID_CREDENTIALS",
                            "Username and password are required.",
                            null
                        )
                    } else {
                        sendServiceCommand(
                            action = WifiMonitorService.ACTION_LOGIN,
                            username = username,
                            password = password,
                            result = result
                        )
                    }
                }

                "deleteOldSessionAndLogin" -> {
                    val username = call.argument<String>("username")
                    val password = call.argument<String>("password")

                    if (username.isNullOrBlank() || password.isNullOrEmpty()) {
                        result.error(
                            "INVALID_CREDENTIALS",
                            "Username and password are required.",
                            null
                        )
                    } else {
                        sendServiceCommand(
                            action = WifiMonitorService.ACTION_DELETE_OLD_SESSION_AND_LOGIN,
                            username = username,
                            password = password,
                            result = result
                        )
                    }
                }

                else -> result.notImplemented()
            }
        }
    }

    // ---------------------------------------------------------------------
    // SETUP HELPERS
    // ---------------------------------------------------------------------

    private fun getSetupStatus(): Map<String, Boolean> {
        val locationPermission = ContextCompat.checkSelfPermission(
            this, Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        val notificationPermission =
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                ContextCompat.checkSelfPermission(
                    this, Manifest.permission.POST_NOTIFICATIONS
                ) == PackageManager.PERMISSION_GRANTED

        val locationManager =
            getSystemService(LOCATION_SERVICE) as LocationManager
        val locationServiceOn = LocationManagerCompat.isLocationEnabled(locationManager)

        val powerManager = getSystemService(POWER_SERVICE) as PowerManager
        val batteryUnrestricted =
            powerManager.isIgnoringBatteryOptimizations(packageName)

        return mapOf(
            "locationPermission" to locationPermission,
            "notificationPermission" to notificationPermission,
            "locationServiceOn" to locationServiceOn,
            "batteryUnrestricted" to batteryUnrestricted
        )
    }

    private fun openSettingsSafely(intent: Intent): Boolean {
        return try {
            startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            false
        } catch (e: Exception) {
            android.util.Log.e("CollegeLogin", "Could not open settings screen.", e)
            false
        }
    }

    // ---------------------------------------------------------------------
    // SERVICE COMMAND/RESULT BRIDGE
    // ---------------------------------------------------------------------

    private fun sendServiceCommand(
        action: String,
        username: String,
        password: String,
        result: MethodChannel.Result
    ) {
        val resultReceiver = object : ResultReceiver(mainHandler) {
            override fun onReceiveResult(
                resultCode: Int,
                resultData: Bundle?
            ) {
                if (resultData == null) {
                    result.error(
                        "EMPTY_SERVICE_RESULT",
                        "The Wi-Fi service returned no result.",
                        null
                    )
                    return
                }

                val response = mutableMapOf<String, Any?>()
                for (key in resultData.keySet()) {
                    response[key] = resultData.get(key)
                }
                result.success(response)
            }
        }

        val serviceIntent = Intent(
            this,
            WifiMonitorService::class.java
        ).apply {
            this.action = action
            putExtra(WifiMonitorService.EXTRA_USERNAME, username)
            putExtra(WifiMonitorService.EXTRA_PASSWORD, password)
            putExtra(WifiMonitorService.EXTRA_RESULT_RECEIVER, resultReceiver)
        }

        try {
            ContextCompat.startForegroundService(this, serviceIntent)
        } catch (e: Exception) {
            android.util.Log.e(
                "CollegeLogin",
                "Could not send command to Wi-Fi service.",
                e
            )
            result.error(
                "SERVICE_START_FAILED",
                "Could not start the Wi-Fi monitoring service.",
                e.message
            )
        }
    }
}