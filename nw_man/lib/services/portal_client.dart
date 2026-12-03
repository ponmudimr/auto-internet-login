import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Dart port of the portal logic in WifiMonitorService.kt (Android).
///
/// Same endpoints, same form fields, same success / session-limit checks.
/// Old sessions are only deleted when [deleteOldSessionAndLogin] is called,
/// which the UI/toast must do after the user confirms.
class PortalClient {
  PortalClient._();

  static final PortalClient instance = PortalClient._();

  static const String _host = '172.16.0.200';
  static const int _portalPort = 2280;
  static const int _redirectPort = 2281;
  static const Duration _requestTimeout = Duration(seconds: 15);

  static const String _originalUrl = 'http://www.msftconnecttest.com/redirect';

  // The portal sets session cookies that must be sent on later requests
  // (host-wide, like the CookieManager used in the Kotlin service).
  final Map<String, String> _cookies = {};

  // ---------------------------------------------------------------------
  // Detection helpers
  // ---------------------------------------------------------------------

  /// True when the college portal answers on this machine's network.
  /// This replaces the SSID check: no location permission is needed.
  static Future<bool> isPortalReachable() async {
    try {
      final socket = await Socket.connect(
        _host,
        _portalPort,
        timeout: const Duration(milliseconds: 2500),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// True when real internet works (the Windows connectivity-test page
  /// returns its expected text instead of being hijacked by the portal).
  static Future<bool> hasInternet() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client
          .getUrl(Uri.parse('http://www.msftconnecttest.com/connecttest.txt'))
          .timeout(const Duration(seconds: 5));
      request.followRedirects = false;
      final response =
          await request.close().timeout(const Duration(seconds: 5));
      final body = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 5));
      return response.statusCode == 200 &&
          body.contains('Microsoft Connect Test');
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  // ---------------------------------------------------------------------
  // Login
  // ---------------------------------------------------------------------

  Future<Map<String, dynamic>> login(String username, String password) async {
    try {
      final response = await _send(
        method: 'POST',
        url: Uri.parse('http://$_host:$_portalPort/submit/user_login.php'),
        form: {
          'usrname': username,
          'newpasswd': password,
          'terms': 'on',
          'page_sid': 'internal',
          'org_url': _originalUrl,
        },
      );

      // Debug builds only: show what the portal answered (tags stripped,
      // first 400 characters). Never includes the password.
      assert(() {
        final text = response.body
            .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ')
            .replaceAll(RegExp(r'<[^>]*>'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        // ignore: avoid_print
        print('Portal response (HTTP ${response.statusCode}): '
            '${text.length > 400 ? text.substring(0, 400) : text}');
        return true;
      }());

      if (response.body
          .toLowerCase()
          .contains('concurrent logins exceeded configured limit')) {
        return {
          'success': false,
          'sessionLimit': true,
          'httpCode': response.statusCode,
          'message': 'Another session is already active.',
        };
      }

      final loginSuccessful =
          response.isOk && response.body.toLowerCase().contains('login successful.');

      if (!loginSuccessful) {
        return {
          'success': false,
          'sessionLimit': false,
          'httpCode': response.statusCode,
          'message': 'Portal did not confirm successful login.',
        };
      }

      // Follow the portal's JavaScript redirect using the same cookies.
      // The login is already confirmed, so a failure here is not fatal.
      try {
        await _send(
          method: 'GET',
          url: Uri.parse(
            'http://$_host:$_redirectPort/submit/direct_me.php?url=$_originalUrl',
          ),
        );
      } catch (_) {}

      return {
        'success': true,
        'sessionLimit': false,
        'httpCode': response.statusCode,
        'message': 'Portal accepted the login request.',
      };
    } catch (_) {
      return {
        'success': false,
        'sessionLimit': false,
        'httpCode': -1,
        'message': 'Could not reach the college login portal.',
      };
    }
  }

  // ---------------------------------------------------------------------
  // Delete old session (call ONLY after the user confirmed)
  // ---------------------------------------------------------------------

  Future<Map<String, dynamic>> deleteOldSession(
    String username,
    String password,
  ) async {
    try {
      // First request: open the old-session deletion page.
      final page = await _send(
        method: 'GET',
        url: Uri.parse(
          'http://$_host:$_portalPort/cportal/ip/del_old_session_by_auth.php',
        ),
      );

      if (!page.isOk ||
          !page.body.toLowerCase().contains('hotspot logout user sessions')) {
        return {
          'success': false,
          'message': 'Could not open the old-session deletion page.',
        };
      }

      // Second request: submit the deletion form.
      final result = await _send(
        method: 'POST',
        url: Uri.parse(
          'http://$_host:$_portalPort/submit/del_old_user_session.php',
        ),
        form: {
          'pcomp': 'hotspot',
          'usrname': username,
          'newpasswd': password,
        },
      );

      final deleted = result.isOk &&
          result.body.toLowerCase().contains('deleted 1 old session.');

      if (deleted) {
        return {
          'success': true,
          'message': 'Old session deleted successfully.',
        };
      }

      return {
        'success': false,
        'message': 'The portal did not confirm old-session deletion.',
      };
    } catch (_) {
      return {
        'success': false,
        'message': 'Could not delete the old session.',
      };
    }
  }

  Future<Map<String, dynamic>> deleteOldSessionAndLogin(
    String username,
    String password,
  ) async {
    final deletion = await deleteOldSession(username, password);

    if (deletion['success'] == true) {
      final loginResult = await login(username, password);
      return {...loginResult, 'oldSessionDeleted': true};
    }

    return {...deletion, 'oldSessionDeleted': false};
  }

  // ---------------------------------------------------------------------
  // HTTP helper
  // ---------------------------------------------------------------------

  Future<_PortalResponse> _send({
    required String method,
    required Uri url,
    Map<String, String>? form,
  }) async {
    final client = HttpClient()..connectionTimeout = _requestTimeout;

    try {
      final request = await client.openUrl(method, url).timeout(_requestTimeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'text/html,*/*');

      if (_cookies.isNotEmpty) {
        request.headers.set(
          HttpHeaders.cookieHeader,
          _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
        );
      }

      if (form != null) {
        final bytes = utf8.encode(
          form.entries
              .map((e) =>
                  '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
              .join('&'),
        );
        request.headers.contentType = ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        );
        // Fixed Content-Length (like HttpURLConnection), not chunked.
        request.contentLength = bytes.length;
        request.add(bytes);
      }

      final response = await request.close().timeout(_requestTimeout);

      for (final cookie in response.cookies) {
        _cookies[cookie.name] = cookie.value;
      }

      final body = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(_requestTimeout);

      return _PortalResponse(response.statusCode, body);
    } finally {
      client.close(force: true);
    }
  }
}

class _PortalResponse {
  const _PortalResponse(this.statusCode, this.body);

  final int statusCode;
  final String body;

  bool get isOk => statusCode >= 200 && statusCode <= 299;
}