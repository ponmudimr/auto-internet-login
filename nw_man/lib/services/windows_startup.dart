import 'dart:io';

/// "Start with Windows" using the per-user Run registry key (no admin needed).
/// The app is started with --background so it stays hidden in the tray.
class WindowsStartup {
  WindowsStartup._();

  static const String _key =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _name = 'nw_man';

  static Future<bool> isEnabled() async {
    try {
      final result = await Process.run('reg', ['query', _key, '/v', _name]);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> setEnabled(bool enabled) async {
    try {
      if (enabled) {
        final exe = Platform.resolvedExecutable;
        final result = await Process.run('reg', [
          'add',
          _key,
          '/v',
          _name,
          '/t',
          'REG_SZ',
          '/d',
          '"$exe" --background',
          '/f',
        ]);
        return result.exitCode == 0;
      } else {
        final result =
            await Process.run('reg', ['delete', _key, '/v', _name, '/f']);
        return result.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
  }
}