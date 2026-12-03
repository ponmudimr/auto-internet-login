import 'dart:io' show Platform, exit;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:nw_man/cred_page.dart';
import 'package:nw_man/first_run_sheet.dart';

import 'package:nw_man/services/cred_service.dart';
import 'package:nw_man/services/desktop_shell.dart';
import 'package:nw_man/services/setup_service.dart';
import 'package:nw_man/services/wifi_service.dart';
import 'package:nw_man/services/windows_startup.dart';
import 'package:nw_man/services/windows_wifi_monitor.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Windows has no Android service: the tray shell and the Dart network
  // monitor keep auto-login running in the background instead.
  if (Platform.isWindows) {
    // Release builds have no console: write errors to %TEMP%\nw_man_log.txt.
    FlutterError.onError = (details) {
      DesktopShell.log('Flutter error: ${details.exceptionAsString()}');
      FlutterError.presentError(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      DesktopShell.log('Uncaught error: $error\n$stack');
      return false;
    };

    var isFirstInstance = true;
    try {
      isFirstInstance = await DesktopShell.init(
        startHidden: args.contains('--background'),
      );
    } catch (e, st) {
      // Never block the UI because the tray/window setup failed.
      DesktopShell.log('DesktopShell.init failed: $e\n$st');
    }
    if (!isFirstInstance) exit(0);

    try {
      WindowsWifiMonitor.instance.start();
    } catch (e, st) {
      DesktopShell.log('Monitor start failed: $e\n$st');
    }
  }

  runApp(const MyApp());
}

// ---------------------------------------------------------------------------
// Theme
// ---------------------------------------------------------------------------

const Color _seed = Color(0xFF0E6F73);
const Color _okColor = Color(0xFF1E8E5A);
const Color _warnColor = Color(0xFFD98200);

ThemeData _buildTheme(Brightness brightness) {
  final scheme = ColorScheme.fromSeed(
    seedColor: _seed,
    brightness: brightness,
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(54),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(50),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'nw_man',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      home: const WifiHomePage(),
    );
  }
}

// ---------------------------------------------------------------------------
// Status model
// ---------------------------------------------------------------------------

class _StatusInfo {
  const _StatusInfo({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.color,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
}

String _cleanSsid(dynamic raw, String fallback) {
  final value = (raw?.toString() ?? '').replaceAll('"', '').trim();
  if (value.isEmpty || value.toLowerCase().contains('unknown')) {
    return fallback;
  }
  return value;
}

String _yesNo(dynamic value) => value == true ? 'Yes' : 'No';

_StatusInfo _statusFor(Map<String, dynamic>? data, ColorScheme scheme) {
  if (data == null || data['state'] == 'checking') {
    return _StatusInfo(
      title: 'Checking network',
      subtitle: 'Looking for your Wi-Fi connection.',
      icon: Icons.wifi_find_rounded,
      color: scheme.outline,
    );
  }

  final isWifi = data['isWifi'] == true;
  final isCollege = data['isCollegeWifi'] == true;
  final internetWorks = data['internetValidated'] == true;

  if (!isWifi) {
    return _StatusInfo(
      title: 'Not on Wi-Fi',
      subtitle: 'Connect to your college network and nw_man will sign in.',
      icon: Icons.wifi_off_rounded,
      color: scheme.outline,
    );
  }

  if (isCollege && internetWorks) {
    return _StatusInfo(
      title: 'Connected',
      subtitle: _cleanSsid(data['ssid'], 'College Wi-Fi'),
      icon: Icons.wifi_rounded,
      color: _okColor,
    );
  }

  if (isCollege) {
    return _StatusInfo(
      title: 'Sign-in needed',
      subtitle:
          '${_cleanSsid(data['ssid'], 'College Wi-Fi')} is connected, but you are not signed in yet.',
      icon: Icons.lock_outline_rounded,
      color: _warnColor,
    );
  }

  return _StatusInfo(
    title: 'Other Wi-Fi',
    subtitle:
        '${_cleanSsid(data['ssid'], 'This network')} is not a college network.',
    icon: Icons.wifi_rounded,
    color: scheme.primary,
  );
}

// ---------------------------------------------------------------------------
// Page
// ---------------------------------------------------------------------------

class WifiHomePage extends StatefulWidget {
  const WifiHomePage({super.key});

  @override
  State<WifiHomePage> createState() => _WifiHomePageState();
}

class _WifiHomePageState extends State<WifiHomePage>
    with WidgetsBindingObserver {
  bool isLoading = false;
  bool sessionLimitDetected = false;
  bool? loginSucceeded;

  // Android only: false when battery restrictions may stop background login.
  bool batteryUnrestricted = true;

  String loginMessage = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshBattery();
    _loadCredentialsState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowFirstRun());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back from the Android battery screen: refresh the banner.
    if (state == AppLifecycleState.resumed) {
      _refreshBattery();
    }
  }

  Future<void> _refreshBattery() async {
    final unrestricted = await SetupService.isBatteryUnrestricted();
    if (!mounted) return;
    setState(() => batteryUnrestricted = unrestricted);
  }

  Future<void> _allowBattery() async {
    final ok = await SetupService.requestBatteryUnrestricted();
    if (!ok) await SetupService.openAppSettings();
  }

  // null = not checked yet
  bool? _hasCredentials;

  Future<void> _loadCredentialsState() async {
    bool saved;
    try {
      saved = await CredentialService.hasCredentials();
    } catch (_) {
      saved = true; // do not nag if storage cannot be read
    }
    if (!mounted) return;
    setState(() => _hasCredentials = saved);
  }

  // Shown once after installation (Android and Windows). Never forces the
  // user: "Continue" is always available.
  Future<void> _maybeShowFirstRun() async {
    if (await SetupService.wasFirstRunShown()) return;
    if (!mounted) return;
    await FirstRunSheet.show(context);
    await SetupService.markFirstRunShown();
    if (mounted) _loadCredentialsState();
  }

  // Normal login
  Future<void> connectWifi() async {
    setState(() {
      isLoading = true;
      sessionLimitDetected = false;
      loginSucceeded = null;
      loginMessage = 'Signing in...';
    });

    final result = await WifiService.login();

    if (!mounted) return;

    setState(() {
      isLoading = false;
      sessionLimitDetected = result['sessionLimit'] == true;
      loginSucceeded = result['success'] == true;
      loginMessage = result['message']?.toString() ??
          (result['success'] == true ? 'Signed in.' : 'Sign-in failed.');
    });

    debugPrint('Login result: $result');
  }

  // Delete old session and automatically login again.
  // The old session is only deleted after the user confirms here.
  Future<void> deleteOldSession() async {
    final shouldDelete = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          icon: const Icon(Icons.devices_other_rounded),
          title: const Text('Delete the old session?'),
          content: const Text(
            'Another session is already active with your Wi-Fi account.\n\n'
            'Delete it and sign in on this device?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 44),
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Delete & connect'),
            ),
          ],
        );
      },
    );

    // User cancelled
    if (shouldDelete != true || !mounted) return;

    setState(() {
      isLoading = true;
      loginSucceeded = null;
      loginMessage = 'Deleting old session and signing in...';
    });

    final result = await WifiService.deleteOldSessionAndLogin();

    if (!mounted) return;

    setState(() {
      isLoading = false;
      sessionLimitDetected = result['sessionLimit'] == true;
      loginSucceeded = result['success'] == true;
      loginMessage = result['message']?.toString() ??
          (result['success'] == true
              ? 'Old session deleted. Signed in.'
              : 'Could not complete sign-in.');
    });

    debugPrint('Delete old session result: $result');
  }

  Future<void> openCredentials() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CredentialsPage()),
    );
    if (mounted) _loadCredentialsState();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      body: SafeArea(
        child: StreamBuilder<Map<String, dynamic>>(
          stream: WifiService.wifiUpdates,
          builder: (context, snapshot) {
            final data = snapshot.data;
            final status = _statusFor(data, scheme);

            return ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: [
                _Header(onCredentials: isLoading ? null : openCredentials),
                const SizedBox(height: 16),
                _StatusHero(status: status),
                const SizedBox(height: 28),

                if (snapshot.hasError) ...[
                  _MessageCard(
                    icon: Icons.error_outline_rounded,
                    color: scheme.error,
                    text: 'Could not read the network state: '
                        '${snapshot.error}',
                  ),
                  const SizedBox(height: 12),
                ],

                // Reminder until the Wi-Fi login has been saved
                if (_hasCredentials == false) ...[
                  _NeedCredentialsCard(
                    onTap: isLoading ? null : openCredentials,
                  ),
                  const SizedBox(height: 14),
                ],

                // Normal sign-in button
                FilledButton.icon(
                  onPressed: isLoading ? null : connectWifi,
                  icon: const Icon(Icons.login_rounded),
                  label: const Text('Sign in now'),
                ),

                if (isLoading) ...[
                  const SizedBox(height: 14),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: const LinearProgressIndicator(minHeight: 6),
                  ),
                ],

                if (loginMessage.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  _MessageCard(
                    icon: isLoading
                        ? Icons.hourglass_top_rounded
                        : loginSucceeded == true
                            ? Icons.check_circle_rounded
                            : Icons.info_outline_rounded,
                    color: isLoading
                        ? scheme.primary
                        : loginSucceeded == true
                            ? _okColor
                            : _warnColor,
                    text: loginMessage,
                  ),
                ],

                // Only appears when a concurrent session is detected
                if (sessionLimitDetected || data?['sessionLimit'] == true) ...[
                  const SizedBox(height: 14),
                  _SessionLimitCard(
                    onDelete: isLoading ? null : deleteOldSession,
                  ),
                ],

                if (Platform.isAndroid && !batteryUnrestricted) ...[
                  const SizedBox(height: 14),
                  _BatteryBanner(
                    onAllow: _allowBattery,
                  ),
                ],

                const SizedBox(height: 24),

                _CredentialsTile(
                  onTap: isLoading ? null : openCredentials,
                ),

                if (Platform.isWindows) ...[
                  const SizedBox(height: 12),
                  const _StartupTile(),
                ],

                const SizedBox(height: 12),

                _DetailsCard(data: data),
              ],
            );
          },
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Widgets
// ---------------------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header({required this.onCredentials});

  final VoidCallback? onCredentials;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;

    return Row(
      children: [
        Expanded(
          child: Text(
            'nw_man',
            style: text.headlineSmall?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.5,
            ),
          ),
        ),
        IconButton(
          tooltip: 'Wi-Fi credentials',
          onPressed: onCredentials,
          icon: const Icon(Icons.key_rounded),
        ),
      ],
    );
  }
}

class _StatusHero extends StatelessWidget {
  const _StatusHero({required this.status});

  final _StatusInfo status;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;

    return Column(
      children: [
        AnimatedContainer(
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeOut,
          width: 168,
          height: 168,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: status.color.withAlpha(24),
            border: Border.all(color: status.color.withAlpha(70), width: 2),
          ),
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 450),
              curve: Curves.easeOut,
              width: 116,
              height: 116,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: status.color.withAlpha(52),
              ),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 250),
                child: Icon(
                  status.icon,
                  key: ValueKey(status.icon),
                  size: 54,
                  color: status.color,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        Text(
          status.title,
          textAlign: TextAlign.center,
          style: text.headlineMedium?.copyWith(
            fontWeight: FontWeight.w700,
            letterSpacing: -0.5,
          ),
        ),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Text(
            status.subtitle,
            textAlign: TextAlign.center,
            style: text.bodyLarge?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

class _MessageCard extends StatelessWidget {
  const _MessageCard({
    required this.icon,
    required this.color,
    required this.text,
  });

  final IconData icon;
  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withAlpha(28),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }
}

class _NeedCredentialsCard extends StatelessWidget {
  const _NeedCredentialsCard({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _warnColor.withAlpha(28),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _warnColor.withAlpha(90)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.key_rounded, color: _warnColor),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Add your Wi-Fi login',
                  style: text.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'nw_man needs your college Wi-Fi username and password before '
            'it can sign in for you.',
            style: text.bodyMedium,
          ),
          const SizedBox(height: 14),
          FilledButton.tonal(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 46)),
            onPressed: onTap,
            child: const Text('Enter credentials'),
          ),
        ],
      ),
    );
  }
}

class _SessionLimitCard extends StatelessWidget {
  const _SessionLimitCard({required this.onDelete});

  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _warnColor.withAlpha(28),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _warnColor.withAlpha(90)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.devices_other_rounded, color: _warnColor),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Account already in use',
                  style: text.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Another device is signed in with your Wi-Fi account. '
            'You can delete that session and use this device instead.',
            style: text.bodyMedium,
          ),
          const SizedBox(height: 14),
          OutlinedButton(
            onPressed: onDelete,
            child: const Text('Delete old session'),
          ),
        ],
      ),
    );
  }
}

class _BatteryBanner extends StatelessWidget {
  const _BatteryBanner({required this.onAllow});

  final Future<void> Function() onAllow;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _warnColor.withAlpha(28),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _warnColor.withAlpha(90)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.battery_alert_rounded, color: _warnColor),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Background sign-in may stop',
                  style: text.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Set battery usage to Unrestricted so nw_man can sign you in '
            'while the app is closed. Otherwise, open nw_man after you '
            'connect to college Wi-Fi.',
            style: text.bodyMedium,
          ),
          const SizedBox(height: 14),
          OutlinedButton(
            onPressed: onAllow,
            child: const Text('Allow unrestricted battery'),
          ),
        ],
      ),
    );
  }
}

class _CredentialsTile extends StatelessWidget {
  const _CredentialsTile({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        leading: Icon(Icons.key_rounded, color: scheme.primary),
        title: const Text('Wi-Fi credentials'),
        subtitle: const Text('Username and password used to sign in'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      ),
    );
  }
}

class _StartupTile extends StatefulWidget {
  const _StartupTile();

  @override
  State<_StartupTile> createState() => _StartupTileState();
}

class _StartupTileState extends State<_StartupTile> {
  bool _enabled = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final enabled = await WindowsStartup.isEnabled();
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _loaded = true;
    });
  }

  Future<void> _toggle(bool value) async {
    final ok = await WindowsStartup.setEnabled(value);
    if (!mounted) return;
    if (ok) {
      setState(() => _enabled = value);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not change the startup setting.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        secondary: Icon(Icons.power_settings_new_rounded, color: scheme.primary),
        title: const Text('Start with Windows'),
        subtitle: const Text('Runs quietly in the tray and signs in for you'),
        value: _enabled,
        onChanged: _loaded ? _toggle : null,
      ),
    );
  }
}

class _DetailsCard extends StatelessWidget {
  const _DetailsCard({required this.data});

  final Map<String, dynamic>? data;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final d = data ?? const <String, dynamic>{};

    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(horizontal: 16),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        leading: Icon(Icons.network_check_rounded, color: scheme.primary),
        title: const Text('Network details'),
        children: [
          _DetailRow(label: 'State', value: '${d['state'] ?? '-'}'),
          _DetailRow(label: 'Network name', value: '${d['ssid'] ?? '-'}'),
          _DetailRow(label: 'On Wi-Fi', value: _yesNo(d['isWifi'])),
          _DetailRow(
            label: 'College Wi-Fi',
            value: _yesNo(d['isCollegeWifi']),
          ),
          _DetailRow(
            label: 'Sign-in page detected',
            value: _yesNo(d['captivePortalDetected']),
          ),
          _DetailRow(
            label: 'Internet working',
            value: _yesNo(d['internetValidated']),
          ),
          _DetailRow(
            label: 'Sign-in required',
            value: _yesNo(d['loginRequired']),
          ),
        ],
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}