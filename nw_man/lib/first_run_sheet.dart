import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:nw_man/cred_page.dart';
import 'package:nw_man/services/cred_service.dart';
import 'package:nw_man/services/setup_service.dart';

/// Shown once after installation. It guides the user but never forces them:
/// "Continue" is always available.
class FirstRunSheet {
  FirstRunSheet._();

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      showDragHandle: false,
      useSafeArea: true,
      builder: (_) => const _FirstRunBody(),
    );
  }
}

class _FirstRunBody extends StatefulWidget {
  const _FirstRunBody();

  @override
  State<_FirstRunBody> createState() => _FirstRunBodyState();
}

class _FirstRunBodyState extends State<_FirstRunBody>
    with WidgetsBindingObserver {
  bool _hasCredentials = false;
  bool? _batteryUnrestricted; // null = unknown / not applicable

  bool get _isAndroid => Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Re-check after the user returns from a system settings dialog.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final hasCredentials = await CredentialService.hasCredentials();
    final battery = await SetupService.isBatteryUnrestricted();
    if (!mounted) return;
    setState(() {
      _hasCredentials = hasCredentials;
      _batteryUnrestricted = battery;
    });
  }

  Future<void> _openCredentials() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const CredentialsPage()),
    );
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;

    final allDone = _hasCredentials &&
        (!_isAndroid || _batteryUnrestricted != false);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Welcome to nw_man',
            style: text.headlineSmall?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _isAndroid
                ? 'Two quick things so it can sign in to college Wi-Fi for you.'
                : 'One quick thing so it can sign in to college Wi-Fi for you.',
            style: text.bodyLarge?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 20),

          _StepCard(
            icon: Icons.key_rounded,
            title: 'Enter your Wi-Fi login',
            body: 'Your college Wi-Fi username and password. They are '
                'stored securely on this device, and nw_man cannot sign '
                'in without them.',
            done: _hasCredentials,
            actionLabel: _hasCredentials ? 'Change' : 'Enter credentials',
            onAction: _openCredentials,
          ),

          if (_isAndroid) ...[
            const SizedBox(height: 12),
            _StepCard(
              icon: Icons.battery_charging_full_rounded,
              title: 'Remove battery restrictions',
              body: 'Choose "Unrestricted" so Android does not stop nw_man '
                  'while the app is closed. You can skip this, but then '
                  'please open nw_man every now and then so it can connect '
                  'for you.',
              done: _batteryUnrestricted == true,
              actionLabel: 'Allow',
              onAction: () async {
                final ok = await SetupService.requestBatteryUnrestricted();
                if (!ok) await SetupService.openAppSettings();
              },
              secondaryLabel: 'Open app settings',
              onSecondary: SetupService.openAppSettings,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
              child: Text(
                'Some phones (Xiaomi, Oppo, Vivo, Samsung) also have an '
                '"Auto-start" or "Sleeping apps" setting. Allow nw_man there '
                'as well.',
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ] else ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
              child: Text(
                'Tip: turn on "Start with Windows" on the home screen so '
                'nw_man runs quietly in the tray and signs in for you.',
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],

          const SizedBox(height: 24),
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
            ),
            onPressed: () => Navigator.of(context).pop(),
            child: Text(allDone ? 'All set' : 'Continue'),
          ),
        ],
      ),
    );
  }
}

class _StepCard extends StatelessWidget {
  const _StepCard({
    required this.icon,
    required this.title,
    required this.body,
    required this.done,
    required this.actionLabel,
    required this.onAction,
    this.secondaryLabel,
    this.onSecondary,
  });

  final IconData icon;
  final String title;
  final String body;
  final bool done;
  final String actionLabel;
  final VoidCallback onAction;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    const okColor = Color(0xFF1E8E5A);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: done ? okColor.withAlpha(120) : scheme.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: done ? okColor : scheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: text.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (done)
                const Icon(Icons.check_circle_rounded, color: okColor),
            ],
          ),
          const SizedBox(height: 8),
          Text(body, style: text.bodyMedium),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              done
                  ? OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 44),
                      ),
                      onPressed: onAction,
                      child: Text(actionLabel),
                    )
                  : FilledButton.tonal(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 44),
                      ),
                      onPressed: onAction,
                      child: Text(actionLabel),
                    ),
              if (secondaryLabel != null && !done)
                TextButton(
                  onPressed: onSecondary,
                  child: Text(secondaryLabel!),
                ),
            ],
          ),
        ],
      ),
    );
  }
}