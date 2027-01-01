import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/app_controller.dart';
import '../core/brain.dart';
import '../core/format.dart';
import '../core/learning_engine.dart';
import '../core/models.dart';
import 'charger_dialogs.dart';
import 'kit.dart';
import 'theme.dart';

/// "Battery brain": everything the on-device learning engine knows, why it
/// thinks so, how accurate it has been, and the controls for its data.
class BrainPage extends StatelessWidget {
  const BrainPage({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return RefreshIndicator(
      color: p.accentInk,
      backgroundColor: p.surface,
      onRefresh: controller.refreshLearning,
      child: ListView(
        key: const Key('brain_list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(top: 8, bottom: 28),
        children: [
          const ScreenHeader(
            title: 'Battery brain',
            subtitle: 'Learns your phone, your apps and your chargers — on this device',
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ForecastHero(controller: controller),
                if (!controller.usageAccess) ...[
                  const SizedBox(height: 12),
                  _UsageAccessCard(controller: controller),
                ],
                const SectionLabel('Why this estimate'),
                _WhyCard(controller: controller),
                SectionLabel(
                  'Apps',
                  trailing: controller.usageAccess
                      ? Text(
                          _screenTimeLine(controller),
                          style: manrope(11.5, weight: FontWeight.w700, color: p.muted),
                        )
                      : null,
                ),
                _AppsCard(controller: controller),
                const SectionLabel('Accuracy'),
                _AccuracyCard(controller: controller),
                const SectionLabel('Charging'),
                _ChargingCard(controller: controller),
                const SectionLabel('On-device data'),
                _DataCard(controller: controller),
                const SizedBox(height: 18),
                Center(
                  child: Text(
                    'Computed on this phone · Nothing is uploaded',
                    style: manrope(11.5, color: p.faint),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _screenTimeLine(AppController c) {
    final now = c.snapshot.timestampMs;
    if (now <= 0) return '';
    final agg = aggregateUsage(c.usageSessions, nowMs: now);
    final today = totalUsageMs(agg.todayMs);
    if (today <= 0) return '';
    return '${formatDurationShort(today)} today';
  }
}

String _clockAt(int tsMs) => formatClock(DateTime.fromMillisecondsSinceEpoch(tsMs));

String _signedPct(double v) {
  final sign = v >= 0 ? '+' : '−';
  return '$sign${v.abs().toStringAsFixed(1)}%/h';
}

String _errLabel(int ms) {
  final a = ms.abs();
  if (a < 60000) return '<1m';
  return formatDurationShort(a);
}

// ---------------------------------------------------------------------------
// Hero: the learned forecast, its range and the warm-up progress
// ---------------------------------------------------------------------------

class _ForecastHero extends StatelessWidget {
  const _ForecastHero({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final lf = controller.learnedForecast;
    final snap = controller.snapshot;
    final days = controller.engine.telemetryDays.length;

    Color tone;
    String pillText;
    IconData pillIcon;
    if (lf == null) {
      tone = p.muted;
      pillText = 'NO FORECAST';
      pillIcon = Icons.hourglass_empty_rounded;
    } else if (!lf.ready) {
      tone = p.amber;
      pillText = 'LEARNING';
      pillIcon = Icons.auto_awesome_outlined;
    } else {
      tone = p.mint;
      pillText = 'LEARNED FORECAST';
      pillIcon = Icons.psychology_rounded;
    }

    String big;
    String range;
    String basis;
    String detail;
    Widget? extra;
    String? confidence;
    Color confTone = p.sky;

    if (lf == null) {
      big = 'Waiting for the battery';
      range = snap.full || snap.pluggedIn
          ? 'Unplug the charger or start a discharge to see a learned estimate.'
          : 'A forecast appears as soon as the battery reports its state.';
      basis = '';
      detail = '';
    } else if (lf.kind == 'charge') {
      final plug = snap.pluggedLabel;
      final ci = lf.charge;
      if (lf.ready) {
        big = 'Full in ${formatDurationShort(lf.predMs)}';
        range = 'Likely ${formatDurationShort(lf.loMs)} – ${formatDurationShort(lf.hiMs)} · 80% range';
        final bits = <String>['$plug charger'];
        final named = ci?.profileName;
        if (named != null) bits.add(named);
        final watts = ci?.watts;
        // Automatic names already carry the wattage ("Fast charger · ~22 W");
        // custom names don't, so append the measured watts for those.
        if (watts != null && watts > 0 && (named == null || !named.contains(' W'))) {
          bits.add('~${watts.toStringAsFixed(watts >= 10 ? 0 : 1)} W into battery');
        }
        basis = bits.join(' · ');
        detail = '${_clockAt(lf.ts + lf.predMs)} at the current pace'
            '${ci?.matched == true ? '' : ' · plug-type curve, charger still learning'}';
        confidence = _confidenceLabel(lf.q, lf.windows, 40);
      } else {
        big = 'Learning this charger';
        range = '${lf.windows} of ${lf.windowsNeeded} charge points learned';
        basis = 'Classic estimate stays active until then.';
        detail = '';
        extra = Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _Progress(value: lf.windows / lf.windowsNeeded),
        );
      }
    } else if (lf.screenOn) {
      final appName = appLabelFor(controller.appLabels, lf.fg);
      if (lf.ready) {
        big = '${formatDurationShort(lf.predMs)} left';
        range = 'Likely ${formatDurationShort(lf.loMs)} – ${formatDurationShort(lf.hiMs)} · 80% range';
        basis = 'Screen on · $appName · about ${lf.rate.toStringAsFixed(1)}%/h';
        detail = 'Empty around ${_clockAt(lf.ts + lf.predMs)} if you keep using it like this';
        confidence = _confidenceLabel(lf.q, lf.windows, 14);
        if (lf.idleMs != null) {
          extra = Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Container(
              key: const Key('brain_idle'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: p.bg.withValues(alpha: context.isDark ? 0.45 : 0.5),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                children: [
                  Icon(Icons.bedtime_outlined, size: 16, color: p.sky),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Put it down now: ${formatDurationShort(lf.idleMs!)} (${formatDurationShort(lf.idleLoMs!)} – ${formatDurationShort(lf.idleHiMs!)})',
                      style: manrope(12, weight: FontWeight.w700, color: p.text, height: 1.25),
                    ),
                  ),
                ],
              ),
            ),
          );
        }
      } else {
        big = 'Still learning';
        range = '${lf.windows} of ${lf.windowsNeeded} screen-on drain readings learned';
        basis = 'Use a few apps while on battery — the classic estimate stays active until then.';
        detail = '';
        extra = Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _Progress(value: lf.windows / lf.windowsNeeded),
        );
      }
    } else {
      if (lf.ready) {
        big = '${formatDurationShort(lf.predMs)} left';
        range = 'Likely ${formatDurationShort(lf.loMs)} – ${formatDurationShort(lf.hiMs)} · 80% range';
        basis = 'Screen off · standby ${lf.rate.toStringAsFixed(1)}%/h';
        detail = 'Empty around ${_clockAt(lf.ts + lf.predMs)} if the phone stays idle';
        confidence = _confidenceLabel(lf.q, lf.windows, 14);
      } else {
        big = 'Still learning standby';
        range = '${lf.windows} of ${lf.windowsNeeded} screen-off drain readings learned';
        basis = 'Keep the background monitor on — the classic estimate stays active until then.';
        detail = '';
        extra = Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _Progress(value: lf.windows / lf.windowsNeeded),
        );
      }
    }

    return BbCard(
      key: const Key('brain_hero'),
      radius: 30,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [p.surfaceAlt, p.surface],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ShadePill(
                pillText,
                key: const Key('brain_source_pill'),
                icon: pillIcon,
                fg: tone,
                bg: tone.withValues(alpha: 0.14),
                border: tone.withValues(alpha: 0.32),
              ),
              const Spacer(),
              if (confidence != null)
                ShadePill(
                  confidence,
                  key: const Key('brain_confidence'),
                  fg: confTone,
                  bg: confTone.withValues(alpha: 0.14),
                ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            big,
            key: const Key('brain_eta'),
            style: sora(32, weight: FontWeight.w700, color: p.text, letterSpacing: -1.0, height: 1.05),
          ),
          if (range.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              range,
              key: const Key('brain_range'),
              style: manrope(13, weight: FontWeight.w600, color: p.muted, height: 1.3),
            ),
          ],
          if (basis.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              basis,
              key: const Key('brain_basis'),
              style: manrope(12.5, color: p.text.withValues(alpha: 0.82), height: 1.35),
            ),
          ],
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(detail, style: manrope(12, color: p.muted, height: 1.35)),
          ],
          ?extra,
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(Icons.memory_rounded, size: 13, color: p.faint),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  days > 0
                      ? 'Learned from $days ${days == 1 ? 'day' : 'days'} of history (${controller.engine.totalSamples} samples)'
                      : 'Telemetry starts with the background monitor',
                  style: manrope(11.5, color: p.faint),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _confidenceLabel(double q, int windows, int plenty) {
    if (windows >= plenty && q <= 0.3) return 'High confidence';
    if (q <= 0.5) return 'Medium confidence';
    return 'Wide range';
  }
}

class _Progress extends StatelessWidget {
  const _Progress({required this.value});
  final double value;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final v = value.isFinite ? value.clamp(0.0, 1.0) : 0.0;
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: Stack(
        children: [
          Container(height: 8, color: p.bg.withValues(alpha: context.isDark ? 0.5 : 0.55)),
          FractionallySizedBox(
            widthFactor: v,
            child: Container(
              height: 8,
              decoration: BoxDecoration(
                gradient: LinearGradient(colors: [p.accent, p.mint]),
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _UsageAccessCard extends StatelessWidget {
  const _UsageAccessCard({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return BbCard(
      key: const Key('usage_access_card'),
      radius: 24,
      padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
      border: Border.all(color: p.accent.withValues(alpha: 0.45)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(Icons.query_stats_rounded, color: p.accentInk, size: 21),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Text(
                  'See which apps drain your battery',
                  style: sora(15, weight: FontWeight.w700, color: p.text, letterSpacing: -0.2),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Allow usage access so BatteryBrain can read which app is in front and for how long — the same data Digital Wellbeing uses. '
            'It stays on this phone and is used only to learn your drain per app.',
            style: manrope(12.5, color: p.muted, height: 1.4),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              key: const Key('allow_usage_access'),
              onPressed: controller.openUsageAccessSettings,
              icon: const Icon(Icons.check_circle_outline_rounded, size: 18),
              label: const Text('Allow usage access'),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Why: additive breakdown of the predicted drain rate / charge taper
// ---------------------------------------------------------------------------

class _WhyCard extends StatelessWidget {
  const _WhyCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final snap = controller.snapshot;
    final lf = controller.learnedForecast;
    final engine = controller.engine;

    List<RatePart>? parts;
    String? totalLabel;
    double? total;
    String hint = '';

    if (lf != null && lf.kind == 'discharge' && lf.ready) {
      if (lf.screenOn) {
        final ls = engine.lastSample;
        final fresh = ls != null && snap.timestampMs - ls.ts <= 15 * 60 * 1000;
        parts = engine.explainOn(
          level: snap.percent,
          brightness: fresh ? ls.brightness01 : 0.45,
          saver: fresh && ls.saver,
          tempC: snap.tempC,
          fg: lf.fg,
        );
        totalLabel = 'Predicted screen-on drain';
        total = lf.rate;
      } else {
        final ls = engine.lastSample;
        final fresh = ls != null && snap.timestampMs - ls.ts <= 15 * 60 * 1000;
        parts = engine.explainOff(
          level: snap.percent,
          saver: fresh && ls.saver,
          tempC: snap.tempC,
        );
        totalLabel = 'Predicted standby drain';
        total = lf.rate;
      }
    } else if (lf != null && lf.kind == 'charge' && lf.ready) {
      parts = _chargeParts(engine, snap.plugged, snap.percent);
      totalLabel = 'Predicted time to full';
      final ms = lf.predMs;
      hint = 'Minutes per 20% band from your own charging sessions.';
      return BbCard(
        key: const Key('brain_why_card'),
        radius: 24,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Charging taper', style: manrope(13.5, weight: FontWeight.w700, color: p.text)),
                ),
                Text('${formatDurationShort(ms)} to full', style: manrope(12.5, weight: FontWeight.w700, color: p.mint)),
              ],
            ),
            const SizedBox(height: 10),
            for (final part in parts) ...[
              _PartRow(label: part.label, valueLabel: '${part.pctPerHour.round()} min', fraction: 0, positive: true, showBar: false),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 2),
            Text(hint, style: manrope(11.5, color: p.muted, height: 1.35)),
          ],
        ),
      );
    } else {
      hint = lf == null || !lf.ready
          ? 'The breakdown appears once the forecast is ready. Each term below is a weight the engine learned from your own discharge windows, in % per hour.'
          : '';
    }

    return BbCard(
      key: const Key('brain_why_card'),
      radius: 24,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: parts == null
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.tune_rounded, size: 18, color: p.muted),
                const SizedBox(width: 10),
                Expanded(child: Text(hint, style: manrope(12.5, color: p.muted, height: 1.4))),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final part in parts) ...[
                  _PartRow(
                    label: part.label,
                    valueLabel: _signedPct(part.pctPerHour),
                    fraction: _fraction(part.pctPerHour, parts),
                    positive: part.pctPerHour >= 0,
                  ),
                  const SizedBox(height: 9),
                ],
                Divider(height: 18, color: p.border.withValues(alpha: 0.7)),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        totalLabel ?? '',
                        style: manrope(13, weight: FontWeight.w800, color: p.text),
                      ),
                    ),
                    Text(
                      total != null ? '${total.toStringAsFixed(1)}%/h' : '',
                      key: const Key('brain_why_total'),
                      style: sora(14, weight: FontWeight.w700, color: p.accentInk),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Learned weights, % per hour. Apps are compared with your typical screen-on baseline; negative terms save battery.',
                  style: manrope(11.5, color: p.muted, height: 1.35),
                ),
              ],
            ),
    );
  }

  static double _fraction(double value, List<RatePart> parts) {
    var maxAbs = 0.0;
    for (final p in parts) {
      maxAbs = math.max(maxAbs, p.pctPerHour.abs());
    }
    if (maxAbs <= 0) return 0;
    return (value.abs() / maxAbs).clamp(0.0, 1.0);
  }

  static List<RatePart> _chargeParts(LearningEngine engine, int plug, int level) {
    final bands = engine.effectiveChargeBands(plug);
    final out = <RatePart>[];
    for (var b = 0; b < 5; b++) {
      final lo = b * 20;
      final hi = b == 4 ? 100 : (b + 1) * 20;
      final minutes = bands[b] * 20 / 60000.0;
      final current = level >= lo && level < hi;
      out.add(RatePart(
        key: 'band$b',
        label: '$lo–$hi%${current ? ' · current' : ''}',
        pctPerHour: minutes,
      ));
    }
    return out;
  }
}

class _PartRow extends StatelessWidget {
  const _PartRow({
    required this.label,
    required this.valueLabel,
    required this.fraction,
    required this.positive,
    this.showBar = true,
  });

  final String label;
  final String valueLabel;
  final double fraction;
  final bool positive;
  final bool showBar;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final negligible = fraction < 0.004;
    final tone = negligible ? p.muted : (positive ? p.coral : p.mint);
    return Row(
      children: [
        Expanded(
          flex: 5,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: manrope(12.5, weight: FontWeight.w600, color: p.text)),
              if (showBar) ...[
                const SizedBox(height: 4),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: Stack(
                    children: [
                      Container(height: 5, color: p.surfaceAlt),
                      if (!negligible)
                        FractionallySizedBox(
                          widthFactor: fraction.clamp(0.02, 1.0),
                          child: Container(height: 5, color: tone.withValues(alpha: 0.85)),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 12),
        SizedBox(
          width: 76,
          child: Text(
            valueLabel,
            textAlign: TextAlign.right,
            style: manrope(12.5, weight: FontWeight.w700, color: tone, height: 1.1),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Apps: usage from usage-access sessions + learned drain impact per app
// ---------------------------------------------------------------------------

class _AppsCard extends StatelessWidget {
  const _AppsCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final now = controller.snapshot.timestampMs > 0
        ? controller.snapshot.timestampMs
        : DateTime.now().millisecondsSinceEpoch;
    final usage = summarizeAppUsage(
      controller.usageSessions,
      controller.appLabels,
      nowMs: now,
      limit: 6,
    );
    final effects = {for (final e in controller.engine.appEffects()) e.pkg: e};
    final engine = controller.engine;

    if (!controller.usageAccess) {
      return BbCard(
        key: const Key('brain_apps_card'),
        radius: 24,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Text(
          'App names, screen time and drain per app need usage access. Until it is granted the engine still learns your overall screen-on and standby drain.',
          style: manrope(12.5, color: p.muted, height: 1.4),
        ),
      );
    }

    if (usage.isEmpty) {
      return BbCard(
        key: const Key('brain_apps_card'),
        radius: 24,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Row(
          children: [
            Icon(Icons.apps_rounded, size: 20, color: p.muted),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Usage access is on. Open a few apps and come back — screen time and drain per app appear here.',
                style: manrope(12.5, color: p.muted, height: 1.4),
              ),
            ),
          ],
        ),
      );
    }

    return BbCard(
      key: const Key('brain_apps_card'),
      radius: 24,
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < usage.length; i++) ...[
            if (i > 0) Divider(height: 1, color: p.border.withValues(alpha: 0.6)),
            _AppRow(
              key: Key('app_row_${usage[i].pkg}'),
              app: usage[i],
              effect: effects[usage[i].pkg],
              observed: engine.appObs[usage[i].pkg] ?? 0,
            ),
          ],
          const SizedBox(height: 6),
          Text(
            'Drain per app is estimated from how fast the battery fell while that app was in front — not from system power stats. '
            'Apps earn a personal estimate after a few sessions.',
            style: manrope(11.5, color: p.muted, height: 1.35),
          ),
        ],
      ),
    );
  }
}

class _AppRow extends StatelessWidget {
  const _AppRow({super.key, required this.app, required this.effect, required this.observed});

  final AppUsageSummary app;
  final AppEffect? effect;
  final int observed;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final initials = _initials(app.label);
    final swatches = [p.accent, p.sky, p.mint, p.amber, p.coral];
    final swatch = swatches[app.pkg.hashCode.abs() % swatches.length];
    final eff = effect;
    String impact;
    String impactSub;
    Color tone;
    if (eff != null) {
      impact = '${eff.totalPctPerHour.toStringAsFixed(1)}%/h';
      impactSub = '${_signedPct(eff.extraPctPerHour)} vs avg';
      tone = eff.totalPctPerHour >= 16 ? p.coral : (eff.totalPctPerHour >= 11 ? p.amber : p.mint);
    } else if (observed > 0) {
      impact = 'Learning';
      impactSub = '$observed ${observed == 1 ? 'reading' : 'readings'}';
      tone = p.muted;
    } else {
      impact = '—';
      impactSub = 'no drain data';
      tone = p.faint;
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: swatch.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              initials,
              style: sora(13, weight: FontWeight.w700, color: p.text),
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  app.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: manrope(13.5, weight: FontWeight.w700, color: p.text),
                ),
                const SizedBox(height: 1),
                Text(
                  '${formatDurationShort(app.todayMs)} today · ${formatDurationShort(app.weekMs)} this week',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: manrope(11.5, color: p.muted),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(impact, style: sora(13, weight: FontWeight.w700, color: tone)),
              const SizedBox(height: 1),
              Text(impactSub, style: manrope(10.5, weight: FontWeight.w600, color: p.muted)),
            ],
          ),
        ],
      ),
    );
  }

  static String _initials(String label) {
    final words = label.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (words.isEmpty) return '?';
    if (words.length == 1) return words.first.substring(0, 1).toUpperCase();
    return (words.first.substring(0, 1) + words[1].substring(0, 1)).toUpperCase();
  }
}

// ---------------------------------------------------------------------------
// Accuracy: scored forecasts, adaptive range coverage and the daily trend
// ---------------------------------------------------------------------------

class _AccuracyCard extends StatelessWidget {
  const _AccuracyCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final engine = controller.engine;
    final now = controller.snapshot.timestampMs > 0
        ? controller.snapshot.timestampMs
        : DateTime.now().millisecondsSinceEpoch;

    if (engine.accN == 0) {
      final warming = controller.learnedForecast == null || !controller.learnedForecast!.ready;
      return BbCard(
        key: const Key('brain_accuracy_card'),
        radius: 24,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.fact_check_outlined, size: 20, color: p.muted),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                warming
                    ? 'No scored forecasts yet. After warm-up every learned forecast is saved and checked against the battery’s real drop, so the range you see is measured, not guessed.'
                    : 'No forecasts scored yet. The next learned forecast is checked against the battery’s real drop after about 15–20 minutes.',
                style: manrope(12.5, color: p.muted, height: 1.4),
              ),
            ),
          ],
        ),
      );
    }

    final median = engine.medianAbsErrorMs ?? 0;
    final coverage = engine.coveragePct ?? 0;
    final trend = accuracyTrend(engine, nowMs: now);
    final history = accuracyHistory(engine, nowMs: now, days: 14);
    final maxDay = history.fold<double>(0, (m, d) => math.max(m, d.meanAbsErrorMs));
    final byDay = {for (final d in history) d.dayIndex: d};
    final todayIdx = utcDayIndex(now);
    final slots = [for (var i = 13; i >= 0; i--) byDay[todayIdx - i]];
    final resolved = controller.recentForecasts
        .where((f) => f.kind != 'charge' && f.outcome == 'resolved' && f.errorMs != null && f.actualMs != null)
        .take(3)
        .toList();

    String? trendText;
    Color trendTone = p.muted;
    if (trend.last7 != null && trend.prev7 != null) {
      final diff = trend.last7! - trend.prev7!;
      if (diff.abs() < 30000) {
        trendText = 'About the same as the week before';
        trendTone = p.muted;
      } else if (diff < 0) {
        trendText = '${_errLabel(diff.round())} better than the week before';
        trendTone = p.mint;
      } else {
        trendText = '${_errLabel(diff.round())} wider than the week before';
        trendTone = p.amber;
      }
    }

    return BbCard(
      key: const Key('brain_accuracy_card'),
      radius: 24,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: _AccuracyStat(label: 'MEDIAN ERROR', value: _errLabel(median.toInt()), valueKey: const Key('acc_median')),
              ),
              _VLine(),
              Expanded(
                child: _AccuracyStat(label: '80% RANGE HIT', value: '${coverage.round()}%', valueKey: const Key('acc_coverage')),
              ),
              _VLine(),
              Expanded(
                child: _AccuracyStat(label: 'SCORED', value: '${engine.accN}', valueKey: const Key('acc_count')),
              ),
            ],
          ),
          if (history.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              'AVERAGE ERROR PER DAY · LAST 14 DAYS',
              style: manrope(10, weight: FontWeight.w800, color: p.muted, letterSpacing: 1.0),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 58,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < 14; i++)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            if (slots[i] == null)
                              Container(
                                width: 5,
                                height: 5,
                                margin: const EdgeInsets.only(bottom: 2),
                                decoration: BoxDecoration(color: p.border, shape: BoxShape.circle),
                              )
                            else
                              Container(
                                height: 6 + 34 * (maxDay > 0 ? slots[i]!.meanAbsErrorMs / maxDay : 0),
                                decoration: BoxDecoration(
                                  color: slots[i]!.dayIndex == todayIdx
                                      ? p.accent
                                      : p.accent.withValues(alpha: context.isDark ? 0.45 : 0.55),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            const SizedBox(height: 4),
                            Text(
                              '${DateTime.fromMillisecondsSinceEpoch((todayIdx - 13 + i) * 86400000, isUtc: true).day}',
                              style: manrope(9, weight: FontWeight.w700, color: p.faint),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (trendText != null) ...[
              const SizedBox(height: 10),
              ShadePill(trendText, key: const Key('acc_trend'), fg: trendTone, bg: trendTone.withValues(alpha: 0.13)),
            ],
          ],
          if (resolved.isNotEmpty) ...[
            const SizedBox(height: 12),
            for (final f in resolved) ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 78,
                      child: Text(
                        formatRelative(f.ts, nowMs: now),
                        style: manrope(11, color: p.muted),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        'said ${formatDurationShort(f.predMs)}, was ${formatDurationShort(f.actualMs!)}',
                        style: manrope(11.5, weight: FontWeight.w600, color: p.text),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      (f.errorMs!.abs() < 60000 ? '<1m' : formatDurationShort(f.errorMs!.abs())),
                      style: manrope(11.5, weight: FontWeight.w700, color: (f.covered ?? false) ? p.mint : p.amber),
                    ),
                  ],
                ),
              ),
            ],
          ],
          const SizedBox(height: 8),
          Text(
            'How it works: every learned forecast is saved, then compared with how far the battery really fell about 15–20 minutes later. '
            'The 80% range widens when your phone is unpredictable and tightens as the engine learns. '
            '${engine.chargeAccN > 0 ? 'Charging: ${engine.chargeAccN} scored, ${_errLabel((engine.chargeMeanAbsErrorMs ?? 0).round())} average error. ' : ''}'
            'Green = the real result landed inside the predicted range.',
            style: manrope(11.5, color: p.muted, height: 1.4),
          ),
        ],
      ),
    );
  }
}

class _AccuracyStat extends StatelessWidget {
  const _AccuracyStat({required this.label, required this.value, this.valueKey});

  final String label;
  final String value;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      children: [
        Text(
          value,
          key: valueKey,
          style: sora(20, weight: FontWeight.w700, color: p.text, letterSpacing: -0.5, height: 1.1),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          textAlign: TextAlign.center,
          style: manrope(9.5, weight: FontWeight.w800, color: p.muted, letterSpacing: 0.9, height: 1.2),
        ),
      ],
    );
  }
}

class _VLine extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 34,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      color: context.palette.border.withValues(alpha: 0.7),
    );
  }
}

// ---------------------------------------------------------------------------
// Charging: per-plug learned curves
// ---------------------------------------------------------------------------

class _ChargingCard extends StatelessWidget {
  const _ChargingCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final snap = controller.snapshot;
    final lf = controller.learnedForecast;
    final ci = lf != null && lf.kind == 'charge' ? lf.charge : null;
    final charging = snap.charging && snap.pluggedIn;
    final profiles = chargerProfiles(
      controller.engine,
      activeProfileId: charging ? (ci?.profileId ?? 0) : 0,
    );
    final summaries = chargeSummaries(controller.engine);
    return BbCard(
      key: const Key('brain_charging_card'),
      radius: 24,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (charging && ci != null && lf != null) ...[
            _LiveChargeBlock(controller: controller, forecast: lf, info: ci),
            const SizedBox(height: 6),
            Divider(height: 18, color: p.border.withValues(alpha: 0.6)),
          ],
          Text(
            'SAVED CHARGERS',
            style: manrope(9.5, weight: FontWeight.w800, color: p.muted, letterSpacing: 1.1),
          ),
          const SizedBox(height: 2),
          if (profiles.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'No chargers learned yet. Plug in and charge — every charger gets its own learned curve and a name once it has charged for a few minutes.',
                style: manrope(12, color: p.muted, height: 1.4),
              ),
            )
          else
            for (var i = 0; i < profiles.length; i++) ...[
              if (i > 0) Divider(height: 1, color: p.border.withValues(alpha: 0.55)),
              _ChargerRow(
                key: Key('charger_row_${profiles[i].id}'),
                summary: profiles[i],
                onRename: () => showChargerRenameDialog(context, controller, profiles[i].id),
              ),
            ],
          const SizedBox(height: 10),
          Text(
            'PLUG-TYPE FALLBACK',
            style: manrope(9.5, weight: FontWeight.w800, color: p.muted, letterSpacing: 1.1),
          ),
          const SizedBox(height: 2),
          for (var i = 0; i < summaries.length; i++) ...[
            if (i > 0) Divider(height: 1, color: p.border.withValues(alpha: 0.6)),
            _ChargePlugRow(
              key: Key('charge_plug_${summaries[i].plug}'),
              summary: summaries[i],
              active: charging && snap.plugged == summaries[i].plug,
            ),
          ],
          const SizedBox(height: 6),
          Text(
            'Time-to-full blends three layers: your plug-type curve, the matched charger profile, and the pace of the current session. '
            'Watts are measured at the battery (voltage × current) — wall power is higher, and a hot phone charges slower.',
            style: manrope(11.5, color: p.muted, height: 1.35),
          ),
        ],
      ),
    );
  }
}

class _LiveChargeBlock extends StatelessWidget {
  const _LiveChargeBlock({required this.controller, required this.forecast, required this.info});

  final AppController controller;
  final LearningForecast forecast;
  final ChargeInfo info;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final tone = chargerTierColors(p, info.tier);
    final watts = info.watts;
    final speed = watts != null && watts > 0
        ? '~${watts.toStringAsFixed(watts >= 10 ? 0 : 1)} W'
        : 'Measuring…';
    final name = info.profileName ?? 'Identifying charger…';
    final pace = info.pctPerMin != null ? '${info.pctPerMin!.toStringAsFixed(1)} %/min' : null;
    final eta = forecast.ready ? '${formatDurationShort(forecast.predMs)} to full' : null;
    final detail = [?pace, ?eta].join(' · ');
    final gain = info.sessionGainPct;
    final mins = info.sessionMinutes;
    final session = gain != null && mins != null && gain >= 1
        ? 'This session +${gain.round()}% in ${formatDurationShort((mins * 60000).round())}'
        : 'Into battery, not wall';
    final profileId = info.profileId;
    return Column(
      key: const Key('charge_live'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(color: tone.bg, borderRadius: BorderRadius.circular(13)),
              child: Icon(Icons.bolt_rounded, size: 22, color: tone.fg),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    key: const Key('charge_live_name'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: sora(15.5, weight: FontWeight.w700, color: p.text, letterSpacing: -0.2),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    detail.isEmpty ? 'Measuring charging speed…' : detail,
                    key: const Key('charge_live_detail'),
                    style: manrope(12, color: p.muted),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            ShadePill(
              chargeTierLabel(info.tier),
              key: const Key('charge_live_tier'),
              dense: true,
              fg: tone.fg,
              bg: tone.bg,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Text(
              speed,
              key: const Key('charge_live_watts'),
              style: sora(26, weight: FontWeight.w700, color: p.text, letterSpacing: -0.8, height: 1.05),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Text(session, style: manrope(11.5, color: p.muted, height: 1.3)),
            ),
            if (profileId != null && !info.userNamed)
              TextButton(
                key: const Key('name_charger_live'),
                onPressed: () => showChargerRenameDialog(context, controller, profileId),
                child: const Text('Name'),
              ),
          ],
        ),
      ],
    );
  }
}

class _ChargerRow extends StatelessWidget {
  const _ChargerRow({super.key, required this.summary, required this.onRename});

  final ChargerProfileSummary summary;
  final VoidCallback onRename;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final tone = chargerTierColors(p, summary.tier);
    final detail = [
      if (summary.avgWatts != null) 'typical ~${summary.avgWatts!.round()} W',
      if (summary.peakWatts != null && (summary.avgWatts == null || (summary.peakWatts! - summary.avgWatts!).abs() >= 3))
        'peak ~${summary.peakWatts!.round()} W',
      '${summary.sessions} ${summary.sessions == 1 ? 'session' : 'sessions'}',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: tone.bg, borderRadius: BorderRadius.circular(11)),
            child: Icon(Icons.power_rounded, size: 18, color: tone.fg),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        summary.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: manrope(13.5, weight: FontWeight.w700, color: p.text),
                      ),
                    ),
                    if (summary.active) ...[
                      const SizedBox(width: 6),
                      ShadePill('NOW', dense: true, fg: p.onAccent, bg: p.accent),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Expanded(
                      child: Text(detail, style: manrope(11.5, color: p.muted, height: 1.3)),
                    ),
                    const SizedBox(width: 6),
                    ShadePill(chargeTierLabel(summary.tier), dense: true, fg: tone.fg, bg: tone.bg),
                  ],
                ),
                const SizedBox(height: 1),
                Text(
                  '${formatDurationShort(summary.ms0to50)} to 50%  ·  50–80% ${formatDurationShort(summary.ms50to80)}  ·  80–100% ${formatDurationShort(summary.ms80to100)}',
                  style: manrope(11.5, color: p.muted, height: 1.3),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    key: Key('rename_charger_${summary.id}'),
                    onPressed: onRename,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      minimumSize: const Size(0, 30),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(summary.userNamed ? 'Rename' : 'Name this charger'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ChargePlugRow extends StatelessWidget {
  const _ChargePlugRow({super.key, required this.summary, required this.active});

  final ChargePlugSummary summary;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final learned = summary.learnedPoints >= kMinChargePoints;
    final IconData icon = summary.plug == BbPlugged.ac
        ? Icons.power_rounded
        : summary.plug == BbPlugged.usb
            ? Icons.usb_rounded
            : Icons.battery_charging_full_rounded;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: (active ? p.accent : p.surfaceAlt).withValues(alpha: active ? 0.25 : 1),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(icon, size: 18, color: active ? p.accentInk : p.muted),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(summary.label, style: manrope(13.5, weight: FontWeight.w700, color: p.text)),
                    if (active) ...[
                      const SizedBox(width: 6),
                      ShadePill('NOW', dense: true, fg: p.onAccent, bg: p.accent),
                    ],
                    const Spacer(),
                    ShadePill(
                      learned ? 'Learned' : 'Default',
                      dense: true,
                      fg: learned ? p.mint : p.muted,
                      bg: (learned ? p.mint : p.muted).withValues(alpha: 0.13),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '${formatDurationShort(summary.ms0to50)} to 50%  ·  50–80% in ${formatDurationShort(summary.ms50to80)}  ·  80–100% in ${formatDurationShort(summary.ms80to100)}',
                  style: manrope(11.5, color: p.muted, height: 1.35),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Data: what is stored, export and clear
// ---------------------------------------------------------------------------

class _DataCard extends StatelessWidget {
  const _DataCard({required this.controller});

  final AppController controller;

  Future<void> _export(BuildContext context) async {
    final path = await controller.exportLearningCsv();
    if (!context.mounted) return;
    showNotice(context, path.isEmpty ? 'Nothing to export yet.' : 'Learning history prepared for sharing.');
  }

  Future<void> _clear(BuildContext context) async {
    final p = context.palette;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear learning data?'),
        content: const Text(
          'This deletes the recorded battery telemetry, app usage sessions, scored forecasts and the trained model. '
          'Your settings, alarms and battery history log stay. The engine starts learning from scratch.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            style: TextButton.styleFrom(foregroundColor: p.muted),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('confirm_clear_learning'),
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: p.coral, foregroundColor: Colors.white, minimumSize: const Size(88, 44)),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await controller.clearLearningData();
    if (context.mounted) showNotice(context, 'Learning data cleared.');
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final stats = controller.learningStats;
    final engine = controller.engine;
    final days = engine.telemetryDays.length;
    return BbCard(
      key: const Key('brain_data_card'),
      radius: 24,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _DataLine(
            icon: Icons.timeline_rounded,
            iconBg: p.accent,
            title: 'Learning history',
            value: '${stats.telemetry} samples · $days ${days == 1 ? 'day' : 'days'}',
            sub: 'Raw telemetry is kept until you clear it — nothing is auto-deleted.',
          ),
          _DataLine(
            icon: Icons.apps_rounded,
            iconBg: p.sky,
            title: 'App usage',
            value: '${stats.usage} sessions',
            sub: controller.usageAccess
                ? 'From Android usage access; newest sessions first.'
                : (stats.usage > 0
                    ? 'Usage access is off; existing sessions stay until you clear learning data.'
                    : 'Usage access is off, so no app sessions are recorded.'),
          ),
          _DataLine(
            icon: Icons.fact_check_outlined,
            iconBg: p.mint,
            title: 'Forecast log',
            value: '${stats.forecasts} forecasts · ${engine.onWindows + engine.offWindows} drain readings',
            sub: '${engine.onWindows} screen-on, ${engine.offWindows} screen-off, ${engine.chargeLearnedPoints} charge points learned.',
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('brain_export'),
                  onPressed: stats.telemetry == 0 ? null : () => _export(context),
                  icon: const Icon(Icons.ios_share_rounded, size: 17),
                  label: const Text('Export CSV'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('brain_clear'),
                  onPressed: () => _clear(context),
                  style: OutlinedButton.styleFrom(foregroundColor: p.coral, side: BorderSide(color: p.coral.withValues(alpha: 0.5))),
                  icon: const Icon(Icons.delete_outline_rounded, size: 17),
                  label: const Text('Clear data'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DataLine extends StatelessWidget {
  const _DataLine({
    required this.icon,
    required this.iconBg,
    required this.title,
    required this.value,
    required this.sub,
  });

  final IconData icon;
  final Color iconBg;
  final String title;
  final String value;
  final String sub;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: iconBg.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(icon, size: 18, color: iconBg),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(title, style: manrope(13.5, weight: FontWeight.w700, color: p.text))),
                    Text(value, style: manrope(12, weight: FontWeight.w700, color: p.muted)),
                  ],
                ),
                const SizedBox(height: 2),
                Text(sub, style: manrope(11.5, color: p.muted, height: 1.3)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
