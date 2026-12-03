import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:nw_man/services/cred_service.dart';

import 'portal_client.dart';

/// Windows replacement for the Android WifiMonitorService.
///
/// Event-driven: it re-checks only when Windows reports a network change
/// (plus one tiny safety check every few minutes, see [_safetyCheckInterval]).
/// It never deletes an old session by itself. When the portal reports a
/// concurrent-login limit it only records it and emits state "sessionLimit";
/// the user must confirm before PortalClient.deleteOldSessionAndLogin runs.
class WindowsWifiMonitor {
  WindowsWifiMonitor._();

  static final WindowsWifiMonitor instance = WindowsWifiMonitor._();

  // One cheap TCP connect + one tiny HTTP request. Set to null to disable and
  // rely only on Windows network-change events.
  static const Duration? _safetyCheckInterval = Duration(minutes: 2);

  final StreamController<Map<String, dynamic>> _controller =
      StreamController<Map<String, dynamic>>.broadcast();

  Map<String, dynamic>? _last;
  StreamSubscription<dynamic>? _connectivitySub;
  Timer? _debounce;
  Timer? _safetyTimer;

  bool _started = false;
  bool _evaluating = false;
  bool _rerunRequested = false;
  bool _autoLoginAttempted = false;

  /// True after an automatic login hit the concurrent-session limit and is
  /// waiting for the user's confirmation.
  bool sessionLimitPending = false;

  /// Same shape as the Android event stream. Replays the latest value to new
  /// listeners so the UI never sits on "Checking network".
  Stream<Map<String, dynamic>> get updates {
    return Stream<Map<String, dynamic>>.multi((controller) {
      final last = _last;
      if (last != null) controller.add(last);
      final sub = _controller.stream.listen(
        controller.add,
        onError: controller.addError,
      );
      controller.onCancel = sub.cancel;
    }, isBroadcast: true);
  }

  void start() {
    if (_started) return;
    _started = true;

    _emit({'state': 'checking'});

    _connectivitySub = Connectivity().onConnectivityChanged.listen((_) {
      _schedule(const Duration(milliseconds: 1500));
    });

    final interval = _safetyCheckInterval;
    if (interval != null) {
      _safetyTimer = Timer.periodic(interval, (_) => _evaluate());
    }

    _schedule(const Duration(milliseconds: 300));
  }

  void stop() {
    _connectivitySub?.cancel();
    _safetyTimer?.cancel();
    _debounce?.cancel();
    _started = false;
  }

  /// Ask for a fresh check soon (for example after a manual sign-in).
  void refreshSoon() => _schedule(const Duration(milliseconds: 800));

  void _schedule(Duration delay) {
    _debounce?.cancel();
    _debounce = Timer(delay, _evaluate);
  }

  Future<void> _evaluate() async {
    if (_evaluating) {
      _rerunRequested = true;
      return;
    }
    _evaluating = true;

    try {
      final portalReachable = await PortalClient.isPortalReachable();
      final internetWorks =
          portalReachable ? await PortalClient.hasInternet() : false;

      var onWifi = portalReachable;
      try {
        final results = await Connectivity().checkConnectivity();
        onWifi = onWifi || results.contains(ConnectivityResult.wifi);
      } catch (_) {}

      final loginRequired = portalReachable && !internetWorks;

      if (!loginRequired) {
        // New network or already signed in: allow a fresh automatic attempt
        // the next time sign-in is needed.
        _autoLoginAttempted = false;
        if (internetWorks) sessionLimitPending = false;
      }

      _emit({
        'state': !portalReachable
            ? (onWifi ? 'otherNetwork' : 'offline')
            : (internetWorks ? 'collegeOnline' : 'loginRequired'),
        'ssid': portalReachable ? 'College Wi-Fi' : 'Unknown',
        'isWifi': onWifi,
        'isCollegeWifi': portalReachable,
        'captivePortalDetected': loginRequired,
        'internetValidated': internetWorks,
        'loginRequired': loginRequired,
        'sessionLimit': sessionLimitPending,
      });

      if (loginRequired && !_autoLoginAttempted) {
        _autoLoginAttempted = true;
        // Not awaited: login runs while further checks can still be queued.
        unawaited(_autoLogin());
      }
    } finally {
      _evaluating = false;
      if (_rerunRequested) {
        _rerunRequested = false;
        _schedule(const Duration(milliseconds: 500));
      }
    }
  }

  Future<void> _autoLogin() async {
    try {
      // Let the connection and portal gateway settle.
      await Future<void>.delayed(const Duration(milliseconds: 1200));

      final credentials = await CredentialService.getCredentials();
      final username = credentials?['username'];
      final password = credentials?['password'];

      if (username == null || username.isEmpty || password == null || password.isEmpty) {
        _emit({
          'state': 'autoLoginFailed',
          'message': 'Save your college Wi-Fi credentials in the app first.',
        });
        return;
      }

      var result = await PortalClient.instance.login(username, password);

      // Retry only a normal login failure. A session limit is never retried
      // and never auto-deleted.
      for (var retry = 0;
          retry < 2 &&
              result['success'] != true &&
              result['sessionLimit'] != true;
          retry++) {
        await Future<void>.delayed(const Duration(seconds: 3));
        result = await PortalClient.instance.login(username, password);
      }

      if (result['sessionLimit'] == true) {
        sessionLimitPending = true;
        _emit({
          ...?_last,
          ...result,
          'state': 'sessionLimit',
          'sessionLimit': true,
        });
      } else {
        sessionLimitPending = false;
        _emit({
          ...?_last,
          ...result,
          'state': result['success'] == true
              ? 'autoLoginSucceeded'
              : 'autoLoginFailed',
        });
      }
    } catch (_) {
      _emit({
        'state': 'autoLoginFailed',
        'message': 'Background login could not be completed.',
      });
    } finally {
      refreshSoon();
    }
  }

  void _emit(Map<String, dynamic> data) {
    _last = data;
    if (!_controller.isClosed) _controller.add(data);
  }
}