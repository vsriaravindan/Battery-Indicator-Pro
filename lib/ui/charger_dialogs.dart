import 'package:material_ui/material_ui.dart';

import '../core/app_controller.dart';
import '../core/learning_engine.dart';
import 'kit.dart';
import 'theme.dart';

/// Colours for a charging speed tier pill.
({Color fg, Color bg}) chargerTierColors(BbPalette p, String tier) {
  switch (tier) {
    case 'standard':
      return (fg: p.sky, bg: p.sky.withValues(alpha: 0.16));
    case 'fast':
      return (fg: p.mint, bg: p.mint.withValues(alpha: 0.16));
    case 'super':
      return (fg: p.accentInk, bg: p.accent.withValues(alpha: 0.24));
    case 'ultra':
      return (fg: p.coral, bg: p.coral.withValues(alpha: 0.16));
    default:
      return (fg: p.muted, bg: p.surfaceAlt);
  }
}

/// The charging gauge's colours and pulse speed for a measured speed tier.
({Color start, Color end, int pulseMs}) chargerGaugeStyle(BbPalette p, String tier) {
  switch (tier) {
    case 'standard':
      return (start: p.sky, end: Color.lerp(p.sky, p.mint, 0.55)!, pulseMs: 2600);
    case 'fast':
      return (start: p.mint, end: p.accent, pulseMs: 2100);
    case 'super':
      return (start: p.accent, end: p.amber, pulseMs: 1500);
    case 'ultra':
      return (start: p.amber, end: p.coral, pulseMs: 1000);
    default:
      return (start: p.accent, end: p.mint, pulseMs: 2100);
  }
}

/// Dialog to name (or rename) a learned charger. Leaving the field blank
/// restores the automatic label such as "Fast charger · ~22 W".
Future<void> showChargerRenameDialog(BuildContext context, AppController controller, int profileId) async {
  final profile = controller.engine.profileById(profileId);
  if (profile == null) return;
  final ctrl = TextEditingController(text: profile.name ?? '');
  final autoName = controller.engine.autoChargerName(profile);
  final avg = profile.powerN > 0 ? profile.powerSum / profile.powerN : null;
  final peak = profile.powerN > 0 ? profile.peakW : null;
  final detail = [
    autoName,
    if (avg != null) 'typical ~${avg.round()} W into battery',
    if (peak != null) 'peak ~${peak.round()} W',
    '${profile.sessions} ${profile.sessions == 1 ? 'session' : 'sessions'} learned',
  ].join(' · ');

  final saved = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final p = ctx.palette;
      return AlertDialog(
        title: const Text('Name this charger'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(detail, style: manrope(12, color: p.muted, height: 1.35)),
            const SizedBox(height: 12),
            TextField(
              key: const Key('charger_name_field'),
              controller: ctrl,
              autofocus: true,
              maxLength: 40,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                labelText: 'Charger name',
                hintText: autoName,
                helperText: 'Leave blank to use the automatic name',
              ),
              onSubmitted: (_) => Navigator.pop(ctx, true),
            ),
          ],
        ),
        actions: [
          TextButton(
            key: const Key('charger_name_cancel'),
            onPressed: () => Navigator.pop(ctx, false),
            style: TextButton.styleFrom(foregroundColor: p.muted),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('charger_name_save'),
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(minimumSize: const Size(88, 44)),
            child: const Text('Save'),
          ),
        ],
      );
    },
  );
  // The controller is intentionally left to the garbage collector: disposing
  // it here can race with the dialog's closing animation still using it.
  if (saved != true) return;
  final name = ctrl.text;
  final ok = await controller.renameCharger(profileId, name);
  if (!context.mounted) return;
  if (ok) {
    final updated = controller.engine.profileById(profileId);
    final label = updated == null ? '' : controller.engine.chargerDisplayName(updated);
    showNotice(context, 'Charger saved as “$label”.');
  } else {
    showNotice(context, 'That charger is no longer available.');
  }
}

/// Small helper reused by the Brain charging card for live session lines.
String chargeSessionLine(LearningEngine engine, int profileId) {
  final p = engine.profileById(profileId);
  return p == null ? '' : engine.chargerDisplayName(p);
}
