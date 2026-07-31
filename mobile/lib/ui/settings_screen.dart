import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import '../theme/locale_controller.dart';
import '../theme/theme_mode_controller.dart';
import 'blocked_contacts_screen.dart';
import 'debug_log_screen.dart';
import 'recovery_phrase_screen.dart';

/// Manual light/dark override, persisted via [ThemeModeController]. The
/// pill toggle mirrors `.toggle`/`.toggle-dot` in
/// design/amaan-design-system.html.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  /// Manual escape hatch for a device stuck with an unusable encrypted
  /// store (see SecureStore's docstring — most cases now self-heal
  /// automatically, this is for whatever that doesn't catch, e.g. a
  /// local DB file left orphaned by a key that no longer matches it).
  /// Destructive and irreversible, so this requires an explicit
  /// confirmation, same pattern as RestoreIdentityScreen's overwrite
  /// guard.
  Future<void> _resetEncryption(BuildContext context) async {
    final loc = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.settingsResetEncryptionConfirmTitle),
        content: Text(loc.settingsResetEncryptionConfirmContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.colors.maroon),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(loc.settingsResetEncryptionConfirmButton),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    await context.read<AppState>().resetEncryption();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(loc.settingsResetEncryptionDoneSnackbar)));
    // resetEncryption() makes AppState.connected false, so _AppRoot
    // (main.dart) is already showing SetupScreen underneath — this just
    // pops Settings (and anything above it) off the stack to reveal it.
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ThemeModeController>();
    final localeController = context.watch<LocaleController>();
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final useSystem = controller.mode == ThemeMode.system;
    final isDark = controller.mode == ThemeMode.dark ||
        (useSystem && MediaQuery.platformBrightnessOf(context) == Brightness.dark);

    final useSystemLocale = localeController.locale == null;
    final isArabic = (localeController.locale ?? Localizations.localeOf(context)).languageCode == 'ar';

    return Scaffold(
      appBar: AppBar(title: Text(loc.settingsTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(loc.settingsAppearance, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(loc.settingsMatchSystemAppearance),
              value: useSystem,
              onChanged: (value) => controller.setMode(
                value ? ThemeMode.system : (isDark ? ThemeMode.dark : ThemeMode.light),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _TogglePill(
            enabled: !useSystem,
            active: isDark,
            activeLabel: loc.settingsDarkMode,
            inactiveLabel: loc.settingsLightMode,
            onChanged: (dark) =>
                controller.setMode(dark ? ThemeMode.dark : ThemeMode.light),
          ),
          const SizedBox(height: 28),
          Text(loc.settingsLanguage, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(loc.settingsMatchSystemLanguage),
              value: useSystemLocale,
              onChanged: (value) => localeController.setLocale(
                value ? null : Locale(isArabic ? 'ar' : 'en'),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _TogglePill(
            enabled: !useSystemLocale,
            active: isArabic,
            activeLabel: loc.settingsLanguageArabic,
            inactiveLabel: loc.settingsLanguageEnglish,
            onChanged: (arabic) =>
                localeController.setLocale(Locale(arabic ? 'ar' : 'en')),
          ),
          const SizedBox(height: 28),
          Text(loc.settingsBackup, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              leading: Icon(Icons.key_outlined, color: c.gold),
              title: Text(loc.settingsRecoveryPhraseTile),
              subtitle: Text(loc.settingsRecoveryPhraseSubtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const RecoveryPhraseScreen()),
              ),
            ),
          ),
          const SizedBox(height: 28),
          Text(loc.settingsVoiceMessages, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(loc.settingsVoiceRetentionLabel),
              trailing: DropdownButton<int>(
                value: context.watch<AppState>().voiceRetentionDays,
                underline: const SizedBox.shrink(),
                items: [
                  DropdownMenuItem(value: 0, child: Text(loc.settingsVoiceRetentionNever)),
                  DropdownMenuItem(value: 1, child: Text(loc.settingsVoiceRetentionOneDay)),
                  DropdownMenuItem(value: 3, child: Text(loc.settingsVoiceRetentionDays(3))),
                  DropdownMenuItem(value: 7, child: Text(loc.settingsVoiceRetentionDays(7))),
                  DropdownMenuItem(value: 30, child: Text(loc.settingsVoiceRetentionDays(30))),
                ],
                onChanged: (days) {
                  if (days != null) context.read<AppState>().setVoiceRetentionDays(days);
                },
              ),
            ),
          ),
          const SizedBox(height: 28),
          Container(
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              leading: Icon(Icons.block, color: c.maroon),
              title: Text(loc.settingsBlockedContactsTile),
              subtitle: Text(loc.settingsBlockedContactsSubtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const BlockedContactsScreen()),
              ),
            ),
          ),
          const SizedBox(height: 28),
          Text(loc.settingsTroubleshooting, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              leading: Icon(Icons.restart_alt, color: c.maroon),
              title: Text(loc.settingsResetEncryptionTile),
              subtitle: Text(loc.settingsResetEncryptionSubtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _resetEncryption(context),
            ),
          ),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              leading: Icon(Icons.bug_report_outlined, color: c.primary),
              title: Text(loc.settingsDebugLogsTile),
              subtitle: Text(loc.settingsDebugLogsSubtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const DebugLogScreen()),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Generic pill toggle used for both the appearance and language switches
/// — [active]/[onChanged] name the "on" state, [activeLabel]/[inactiveLabel]
/// are shown for each. The sliding dot uses [AlignmentDirectional] (not
/// plain left/right) so it slides toward the correct visual side in RTL.
class _TogglePill extends StatelessWidget {
  const _TogglePill({
    required this.enabled,
    required this.active,
    required this.activeLabel,
    required this.inactiveLabel,
    required this.onChanged,
  });

  final bool enabled;
  final bool active;
  final String activeLabel;
  final String inactiveLabel;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: GestureDetector(
        onTap: enabled ? () => onChanged(!active) : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: c.divider),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  active ? activeLabel : inactiveLabel,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeOut,
                width: 34,
                height: 18,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: c.primary,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: AnimatedAlign(
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOut,
                  alignment: active
                      ? AlignmentDirectional.centerEnd
                      : AlignmentDirectional.centerStart,
                  child: Container(
                    width: 14,
                    height: 14,
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
