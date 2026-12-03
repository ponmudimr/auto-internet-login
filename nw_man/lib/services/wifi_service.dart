import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:nw_man/services/portal_client.dart';
import 'package:nw_man/services/windows_wifi_monitor.dart';

import 'cred_service.dart';


class WifiService {
  static const EventChannel _channel =
      EventChannel('com.example.nw_man/wifi_events');

  static const MethodChannel _loginChannel =
      MethodChannel('com.example.nw_man/login');

  static bool get _isWindows => Platform.isWindows;

  static Stream<Map<String, dynamic>> get wifiUpdates {
    // Windows: events come from the Dart monitor instead of the Android service.
    if (_isWindows) {
      return WindowsWifiMonitor.instance.updates;
    }

    return _channel.receiveBroadcastStream().map(
      (event) => Map<String, dynamic>.from(event),
    );
  }

  // Normal login using securely saved credentials
  static Future<Map<String, dynamic>> login() async {
    final credentials = await CredentialService.getCredentials();

    if (credentials == null) {
      return {
        'success': false,
        'message': 'No saved Wi-Fi credentials found.',
      };
    }

    try {
      if (_isWindows) {
        final result = await PortalClient.instance.login(
          credentials['username']!,
          credentials['password']!,
        );
        WindowsWifiMonitor.instance.refreshSoon();
        return result;
      }

      final result =
          await _loginChannel.invokeMapMethod<String, dynamic>(
        'login',
        {
          'username': credentials['username'],
          'password': credentials['password'],
        },
      );

      return result ?? {
        'success': false,
        'message': 'Empty response from Android.',
      };
    } on PlatformException catch (e) {
      return {
        'success': false,
        'message': e.message ?? 'Login request failed.',
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'Unexpected error occurred.',
      };
    }
  }

  // Delete old session and automatically attempt a new login.
  // Callers must only use this after the user has confirmed.
  static Future<Map<String, dynamic>> deleteOldSessionAndLogin() async {
    final credentials = await CredentialService.getCredentials();

    if (credentials == null) {
      return {
        'success': false,
        'message': 'No saved Wi-Fi credentials found.',
      };
    }

    try {
      if (_isWindows) {
        final result = await PortalClient.instance.deleteOldSessionAndLogin(
          credentials['username']!,
          credentials['password']!,
        );
        WindowsWifiMonitor.instance.refreshSoon();
        return result;
      }

      final result =
          await _loginChannel.invokeMapMethod<String, dynamic>(
        'deleteOldSessionAndLogin',
        {
          'username': credentials['username'],
          'password': credentials['password'],
        },
      );

      return result ?? {
        'success': false,
        'message': 'Empty response from Android.',
      };
    } on PlatformException catch (e) {
      return {
        'success': false,
        'message': e.message ?? 'Old session deletion failed.',
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'Unexpected error occurred.',
      };
    }
  }
}