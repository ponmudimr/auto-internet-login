import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:local_notifier/local_notifier.dart';
import 'package:tray_manager/legacy.dart';
import 'package:tray_manager/tray_manager.dart' hide MenuItem, Menu;
import 'package:window_manager/legacy.dart';
import 'package:window_manager/window_manager.dart';

import 'package:nw_man/services/wifi_service.dart';
import 'package:nw_man/services/windows_wifi_monitor.dart';

/// Windows-only shell around the app:
///  - keeps one instance running (second launch just opens the first)
///  - closing the window hides it to the system tray instead of quitting
///  - tray icon with Open / Quit
///  - toast notifications for automatic login results
///
/// Old sessions are NEVER deleted automatically. The "Another session is
/// active" toast has a "Delete old session" button, and only tapping that
/// button runs the deletion (same rule as the Android notification).
class DesktopShell with TrayListener, WindowListener {
  DesktopShell._();

  static final DesktopShell instance = DesktopShell._();

  // Loopback port used only to detect an already-running copy of the app.
  static const int _instancePort = 47653;

  ServerSocket? _instanceServer;
  StreamSubscription<Map<String, dynamic>>? _updatesSub;
  LocalNotification? _currentToast;
  String? _lastTooltip;

  /// Returns false when another copy is already running (caller should exit).
  static Future<bool> init({required bool startHidden}) {
    return instance._init(startHidden: startHidden);
  }

  Future<bool> _init({required bool startHidden}) async {
    log('Startup: init begins (startHidden=$startHidden).');

    if (!await _acquireSingleInstance()) {
      log('Another nw_man is already running; this copy will exit.');
      return false;
    }

    // Each step is isolated: if one fails or hangs (tray, toasts, window
    // options), the app must still open instead of staying on a white screen.
    await _guard('window', () async {
      await windowManager.ensureInitialized();
      await windowManager.setPreventClose(true);
      windowManager.addListener(this);

      await windowManager.waitUntilReadyToShow(
        WindowOptions(
          size: const Size(460, 840),
          minimumSize: const Size(380, 560),
          center: true,
          title: 'nw_man',
        ),
        () async {
          if (startHidden) {
            await windowManager.hide();
          } else {
            await windowManager.show();
            await windowManager.focus();
          }
        },
      );
    });

    await _guard('tray', _setUpTray);

    await _guard('notifications', () async {
      await localNotifier.setup(
        appName: 'nw_man',
        shortcutPolicy: ShortcutPolicy.requireCreate,
      );
    });

    _updatesSub = WindowsWifiMonitor.instance.updates.listen(_onUpdate);

    log('Startup: init finished.');
    return true;
  }

  Future<void> _guard(String name, Future<void> Function() step) async {
    try {
      await step().timeout(const Duration(seconds: 8));
      log('Startup: $name ready.');
    } catch (e, st) {
      log('Startup: $name FAILED: $e\n$st');
    }
  }

  /// Appends a line to %TEMP%\nw_man_log.txt (useful because release builds
  /// show no console).
  static void log(String message) {
    try {
      final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}nw_man_log.txt',
      );
      file.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $message\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  // ---------------------------------------------------------------------
  // Single instance
  // ---------------------------------------------------------------------

  Future<bool> _acquireSingleInstance() async {
    try {
      final server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        _instancePort,
      );
      _instanceServer = server;
      server.listen((client) {
        client.listen(
          (_) => showWindow(),
          onError: (_) {},
          onDone: client.destroy,
        );
      });
      return true;
    } on SocketException {
      // Another copy owns the port: ask it to show its window, then quit.
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          _instancePort,
          timeout: const Duration(seconds: 1),
        );
        socket.write('show');
        await socket.flush();
        socket.destroy();
      } catch (_) {}
      return false;
    }
  }

  // ---------------------------------------------------------------------
  // Window + tray
  // ---------------------------------------------------------------------

  Future<void> showWindow() async {
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _setUpTray() async {
    // Register the click listener FIRST. Before, a failing setIcon() threw
    // and the listener was never added, so the tray icon did nothing.
    trayManager.addListener(this);

    await _applyTrayIcon();

    try {
      await trayManager.setToolTip('nw_man');
      await trayManager.setContextMenu(
        Menu(
          items: [
            MenuItem(key: 'open', label: 'Open nw_man'),
            MenuItem.separator(),
            MenuItem(key: 'quit', label: 'Quit'),
          ],
        ),
      );
    } catch (e) {
      log('Tray menu failed: $e');
    }
  }

  Future<void> _applyTrayIcon() async {
    final sep = Platform.pathSeparator;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      'assets/tray_icon.ico',
      '$exeDir${sep}data${sep}flutter_assets${sep}assets${sep}tray_icon.ico',
    ];
    for (final path in candidates) {
      try {
        await trayManager.setIcon(path);
        log('Tray icon loaded from $path');
        return;
      } catch (e) {
        log('Tray icon failed for $path: $e');
      }
    }
  }

  Future<void> _quit() async {
    await _updatesSub?.cancel();
    WindowsWifiMonitor.instance.stop();
    try {
      await trayManager.destroy();
    } catch (_) {}
    await _instanceServer?.close();
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
    exit(0);
  }

  // WindowListener: closing the window only hides it.
  @override
  void onWindowClose() async {
    final preventClose = await windowManager.isPreventClose();
    if (preventClose) {
      await windowManager.hide();
    }
  }

  // TrayListener
  @override
  void onTrayIconMouseDown() {
    showWindow();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'open':
        showWindow();
        break;
      case 'quit':
        _quit();
        break;
    }
  }

  // ---------------------------------------------------------------------
  // Monitor events -> tray tooltip + toasts
  // ---------------------------------------------------------------------

  void _onUpdate(Map<String, dynamic> data) {
    final state = data['state']?.toString();

    _updateTooltip(state);

    switch (state) {
      case 'sessionLimit':
        _toast(
          title: 'Another session is active',
          body: 'Your Wi-Fi account is already signed in on another device. '
              'Nothing was deleted.',
          actionText: 'Delete old session',
          onAction: _deleteOldSessionFromToast,
        );
        break;

      case 'autoLoginSucceeded':
        _toast(
          title: 'College Wi-Fi connected',
          body: data['message']?.toString() ?? 'You are signed in.',
        );
        break;

      case 'autoLoginFailed':
        _toast(
          title: 'Automatic Wi-Fi login failed',
          body: data['message']?.toString() ?? 'Could not sign in.',
        );
        break;
    }
  }

  void _updateTooltip(String? state) {
    String tip;
    switch (state) {
      case 'collegeOnline':
        tip = 'nw_man - connected to college Wi-Fi';
        break;
      case 'loginRequired':
        tip = 'nw_man - sign-in needed';
        break;
      case 'sessionLimit':
        tip = 'nw_man - another session is active';
        break;
      default:
        return; // keep the previous tooltip for transient states
    }

    if (tip == _lastTooltip) return;
    _lastTooltip = tip;
    trayManager.setToolTip(tip);
  }

  // Runs ONLY when the user taps the toast's "Delete old session" button.
  Future<void> _deleteOldSessionFromToast() async {
    final result = await WifiService.deleteOldSessionAndLogin();
    final ok = result['success'] == true;

    await _toast(
      title: ok ? 'College Wi-Fi connected' : 'Could not delete old session',
      body: result['message']?.toString() ??
          (ok ? 'Old session deleted and signed in.' : 'Please try again.'),
    );
  }

  Future<void> _toast({
    required String title,
    required String body,
    String? actionText,
    Future<void> Function()? onAction,
  }) async {
    try {
      await _currentToast?.close();
    } catch (_) {}

    final notification = LocalNotification(
      title: title,
      body: body,
      actions: actionText == null
          ? null
          : [LocalNotificationAction(text: actionText)],
    );

    notification.onClick = () {
      showWindow();
    };

    if (onAction != null) {
      notification.onClickAction = (actionIndex) {
        onAction();
      };
    }

    // Keep a reference so the callbacks stay alive.
    _currentToast = notification;

    try {
      await notification.show();
    } catch (e) {
      debugPrint('Could not show notification: $e');
    }
  }
}