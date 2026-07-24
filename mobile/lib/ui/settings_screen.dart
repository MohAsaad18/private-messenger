import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../theme/app_colors.dart';
import '../theme/theme_mode_controller.dart';
import 'recovery_phrase_screen.dart';

/// Manual light/dark override, persisted via [ThemeModeController]. The
/// pill toggle mirrors `.toggle`/`.toggle-dot` in
/// design/amaan-design-system.html.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ThemeModeController>();
    final c = context.colors;
    final useSystem = controller.mode == ThemeMode.system;
    final isDark = controller.mode == ThemeMode.dark ||
        (useSystem && MediaQuery.platformBrightnessOf(context) == Brightness.dark);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Appearance', style: Theme.of(context).textTheme.titleMedium),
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
              title: const Text('Match system appearance'),
              value: useSystem,
              onChanged: (value) => controller.setMode(
                value ? ThemeMode.system : (isDark ? ThemeMode.dark : ThemeMode.light),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _ThemeTogglePill(
            enabled: !useSystem,
            isDark: isDark,
            onChanged: (dark) =>
                controller.setMode(dark ? ThemeMode.dark : ThemeMode.light),
          ),
          const SizedBox(height: 28),
          Text('Backup', style: Theme.of(context).textTheme.titleMedium),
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
              title: const Text('Recovery phrase'),
              subtitle: const Text('The only way to restore your identity on a new device'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const RecoveryPhraseScreen()),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ThemeTogglePill extends StatelessWidget {
  const _ThemeTogglePill({
    required this.enabled,
    required this.isDark,
    required this.onChanged,
  });

  final bool enabled;
  final bool isDark;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: GestureDetector(
        onTap: enabled ? () => onChanged(!isDark) : null,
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
                  isDark ? 'Dark mode' : 'Light mode',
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
                  alignment: isDark ? Alignment.centerRight : Alignment.centerLeft,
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
