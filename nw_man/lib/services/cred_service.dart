import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class CredentialService {
  static const FlutterSecureStorage _storage =
      FlutterSecureStorage();

  // Keep these keys unchanged to preserve existing saved credentials.
  static const String _usernameKey = 'college_wifi_username';
  static const String _passwordKey = 'college_wifi_password';

  // Private bridge used to mirror credentials into Android Keystore-backed
  // encrypted storage for WifiMonitorService.
  static const MethodChannel _nativeCredentialChannel =
      MethodChannel('com.example.nw_man/credentials');

  // Save or update credentials in Flutter Secure Storage, then mirror them
  // into Android's encrypted native store.
  static Future<void> saveCredentials({
    required String username,
    required String password,
  }) async {
    await _storage.write(
      key: _usernameKey,
      value: username,
    );

    await _storage.write(
      key: _passwordKey,
      value: password,
    );

    await _syncCredentialsToNative(
      username: username,
      password: password,
    );
  }

  // Retrieve credentials from Flutter Secure Storage. Also refresh the native
  // encrypted copy so previously saved credentials are migrated on first use.
  static Future<Map<String, String>?> getCredentials() async {
    final username = await _storage.read(key: _usernameKey);
    final password = await _storage.read(key: _passwordKey);

    if (username == null || password == null) {
      return null;
    }

    await _syncCredentialsToNative(
      username: username,
      password: password,
    );

    return {
      'username': username,
      'password': password,
    };
  }

  static Future<void> _syncCredentialsToNative({
    required String username,
    required String password,
  }) async {
    // The native Keystore vault only exists on Android.
    if (!Platform.isAndroid) return;

    await _nativeCredentialChannel.invokeMethod<void>(
      'saveCredentials',
      {
        'username': username,
        'password': password,
      },
    );
  }

  // Check whether credentials are saved.
  static Future<bool> hasCredentials() async {
    final username = await _storage.read(key: _usernameKey);
    final password = await _storage.read(key: _passwordKey);
    return username != null && password != null;
  }

  // Delete the native copy first, then remove the original Flutter copy.
  static Future<void> deleteCredentials() async {
    if (Platform.isAndroid) {
      await _nativeCredentialChannel.invokeMethod<void>(
        'deleteCredentials',
      );
    }

    await _storage.delete(key: _usernameKey);
    await _storage.delete(key: _passwordKey);
  }
}