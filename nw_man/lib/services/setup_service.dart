import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Android setup helpers (battery restriction check + request).
/// Uses the "setup" channel added to MainActivity.kt.
class SetupService {
  SetupService._();

  static const MethodChannel _channel =
      MethodChannel('com.example.nw_man/setup');

  static const FlutterSecureStorage _storage = FlutterSecureStorage();
  static const String _firstRunShownKey = 'first_run_shown';

  /// True when battery optimisation is off for nw_man (or when we cannot tell,
  /// so the user is never nagged by mistake). Always true outside Android.
  static Future<bool> isBatteryUnrestricted() async {
    if (!Platform.isAndroid) return true;
    try {
      final status =
          await _channel.invokeMapMethod<String, dynamic>('getSetupStatus');
      return status?['batteryUnrestricted'] == true;
    } catch (_) {
      return true;
    }
  }

  /// Opens the system "allow unrestricted battery" dialog.
  /// Returns false if it could not be opened (caller falls back to settings).
  static Future<bool> requestBatteryUnrestricted() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('requestBatteryUnrestricted') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Opens this app's system settings page.
  static Future<void> openAppSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openAppSettings');
    } catch (_) {}
  }

  static Future<bool> wasFirstRunShown() async {
    try {
      return await _storage.read(key: _firstRunShownKey) == 'true';
    } catch (_) {
      return false;
    }
  }

  static Future<void> markFirstRunShown() async {
    try {
      await _storage.write(key: _firstRunShownKey, value: 'true');
    } catch (_) {}
  }
}