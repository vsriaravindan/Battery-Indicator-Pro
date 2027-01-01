import 'dart:math' as math;

import 'learning_engine.dart';
import 'models.dart';
import 'telemetry.dart';

/// Usage of one app over today / 7 days / 30 days, derived from Android's
/// usage-access foreground sessions.
class AppUsageSummary {
  const AppUsageSummary({
    required this.pkg,
    required this.label,
    required this.todayMs,
    required this.weekMs,
    required this.monthMs,
  });

  final String pkg;
  final String label;
  final int todayMs;
  final int weekMs;
  final int monthMs;
}

class DailyAccuracy {
  const DailyAccuracy({
    required this.dayIndex,
    required this.count,
    required this.meanAbsErrorMs,
    required this.coveragePct,
  });

  final int dayIndex;
  final int count;
  final double meanAbsErrorMs;
  final double coveragePct;
}

class ChargePlugSummary {
  const ChargePlugSummary({
    required this.plug,
    required this.label,
    required this.learnedPoints,
    required this.ms0to50,
    required this.ms50to80,
    required this.ms80to100,
    required this.ms20to100,
  });

  final int plug;
  final String label;
  final int learnedPoints;
  final int ms0to50;
  final int ms50to80;
  final int ms80to100;
  final int ms20to100;
}

/// Turns `com.instagram.android` into a readable "Instagram" fallback when no
/// launcher label is known.
String humanizePackage(String pkg) {
  if (pkg.isEmpty) return 'Unknown app';
  final parts = pkg.split('.').where((p) => p.isNotEmpty).toList();
  final skip = {'com', 'org', 'net', 'android', 'app', 'apps', 'mobile', 'client'};
  var pick = '';
  for (final p in parts) {
    if (!skip.contains(p.toLowerCase())) {
      pick = p;
    }
  }
  if (pick.isEmpty) pick = parts.last;
  pick = pick.replaceAll('_', ' ');
  if (pick.isEmpty) return pkg;
  return pick[0].toUpperCase() + pick.substring(1);
}

String appLabelFor(Map<String, String> labels, String? pkg) {
  if (pkg == null || pkg.isEmpty) return 'No app in front';
  final l = labels[pkg];
  if (l != null && l.trim().isNotEmpty) return l;
  return humanizePackage(pkg);
}

/// Foreground time per package inside each time window.
class UsageWindows {
  UsageWindows({required this.todayMs, required this.weekMs, required this.monthMs});
  final Map<String, int> todayMs;
  final Map<String, int> weekMs;
  final Map<String, int> monthMs;
}

int _overlap(int aStart, int aEnd, int bStart, int bEnd) {
  final s = math.max(aStart, bStart);
  final e = math.min(aEnd, bEnd);
  return e > s ? e - s : 0;
}

UsageWindows aggregateUsage(List<UsageSessionRow> sessions, {required int nowMs}) {
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final todayStart = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
  final weekStart = nowMs - 7 * 86400000;
  final monthStart = nowMs - 30 * 86400000;
  final today = <String, int>{};
  final week = <String, int>{};
  final month = <String, int>{};
  for (final s in sessions) {
    if (s.pkg.isEmpty || s.endTs <= s.startTs) continue;
    final end = math.min(s.endTs, nowMs);
    if (end <= s.startTs) continue;
    final t = _overlap(s.startTs, end, todayStart, nowMs);
    if (t > 0) today[s.pkg] = (today[s.pkg] ?? 0) + t;
    final w = _overlap(s.startTs, end, weekStart, nowMs);
    if (w > 0) week[s.pkg] = (week[s.pkg] ?? 0) + w;
    final m = _overlap(s.startTs, end, monthStart, nowMs);
    if (m > 0) month[s.pkg] = (month[s.pkg] ?? 0) + m;
  }
  return UsageWindows(todayMs: today, weekMs: week, monthMs: month);
}

List<AppUsageSummary> summarizeAppUsage(
  List<UsageSessionRow> sessions,
  Map<String, String> labels, {
  required int nowMs,
  int limit = 12,
}) {
  final agg = aggregateUsage(sessions, nowMs: nowMs);
  final pkgs = <String>{
    ...agg.todayMs.keys,
    ...agg.weekMs.keys,
    ...agg.monthMs.keys,
  };
  final out = pkgs
      .map((p) => AppUsageSummary(
            pkg: p,
            label: appLabelFor(labels, p),
            todayMs: agg.todayMs[p] ?? 0,
            weekMs: agg.weekMs[p] ?? 0,
            monthMs: agg.monthMs[p] ?? 0,
          ))
      .toList()
    ..sort((a, b) => b.weekMs.compareTo(a.weekMs));
  return out.take(limit).toList();
}

int totalUsageMs(Map<String, int> byPkg) => byPkg.values.fold(0, (a, b) => a + b);

/// Per-day accuracy for the trailing [days] days (oldest first). Days without
/// scored forecasts are omitted.
List<DailyAccuracy> accuracyHistory(LearningEngine engine, {required int nowMs, int days = 14}) {
  final today = utcDayIndex(nowMs);
  final out = <DailyAccuracy>[];
  for (var d = today - days + 1; d <= today; d++) {
    final bucket = engine.accDays[d];
    if (bucket == null || bucket[0] <= 0) continue;
    out.add(DailyAccuracy(
      dayIndex: d,
      count: bucket[0],
      meanAbsErrorMs: bucket[1] / bucket[0],
      coveragePct: 100.0 * bucket[2] / bucket[0],
    ));
  }
  return out;
}

List<ChargePlugSummary> chargeSummaries(LearningEngine engine) {
  const plugs = [
    (plug: BbPlugged.ac, label: 'AC charger'),
    (plug: BbPlugged.usb, label: 'USB'),
    (plug: BbPlugged.wireless, label: 'Wireless'),
  ];
  int sum(int cat, int from, int to) {
    var ms = 0.0;
    for (var p = from; p < to; p++) {
      ms += engine.chargeRates[cat][LearningEngine.bandFor(p)];
    }
    return ms.round();
  }

  final out = <ChargePlugSummary>[];
  for (final pl in plugs) {
    final cat = LearningEngine.plugCategory(pl.plug);
    var learned = 0;
    for (var b = 0; b < 5; b++) {
      learned += math.max(0, engine.chargeNs[cat][b] - kChargePriorN);
    }
    out.add(ChargePlugSummary(
      plug: pl.plug,
      label: pl.label,
      learnedPoints: learned,
      ms0to50: sum(cat, 0, 50),
      ms50to80: sum(cat, 50, 80),
      ms80to100: sum(cat, 80, 100),
      ms20to100: sum(cat, 20, 100),
    ));
  }
  return out;
}

/// Average absolute error over the last 7 days vs the 7 days before, from
/// the engine's permanent per-day accuracy buckets.
({double? last7, double? prev7}) accuracyTrend(LearningEngine engine, {required int nowMs}) {
  final today = utcDayIndex(nowMs);
  var n1 = 0;
  var s1 = 0;
  var n0 = 0;
  var s0 = 0;
  engine.accDays.forEach((d, b) {
    if (d > today - 7 && d <= today) {
      n1 += b[0];
      s1 += b[1];
    } else if (d > today - 14 && d <= today - 7) {
      n0 += b[0];
      s0 += b[1];
    }
  });
  return (last7: n1 > 0 ? s1 / n1 : null, prev7: n0 > 0 ? s0 / n0 : null);
}


/// Short human label for a charging speed tier.
String chargeTierLabel(String tier) {
  switch (tier) {
    case 'standard':
      return 'Standard';
    case 'fast':
      return 'Fast';
    case 'super':
      return 'Super fast';
    case 'ultra':
      return 'Ultra fast';
    default:
      return 'Measuring';
  }
}

/// Saved charger profile with its learned time bands.
class ChargerProfileSummary {
  const ChargerProfileSummary({
    required this.id,
    required this.name,
    required this.userNamed,
    required this.tier,
    required this.sessions,
    required this.points,
    required this.peakWatts,
    required this.avgWatts,
    required this.lastTs,
    required this.ms0to50,
    required this.ms50to80,
    required this.ms80to100,
    required this.ms20to100,
    required this.active,
  });

  final int id;
  final String name;
  final bool userNamed;
  final String tier;
  final int sessions;
  final int points;
  final double? peakWatts;
  final double? avgWatts;
  final int lastTs;
  final int ms0to50;
  final int ms50to80;
  final int ms80to100;
  final int ms20to100;
  final bool active;
}

/// Charger profiles, most recently used first.
List<ChargerProfileSummary> chargerProfiles(LearningEngine engine, {int activeProfileId = 0}) {
  final sorted = [...engine.profiles]..sort((a, b) => b.lastTs.compareTo(a.lastTs));
  final out = <ChargerProfileSummary>[];
  final live = engine.chargeTrail;
  for (final p in sorted) {
    final bands = engine.profileBands(p);
    final liveHere = live != null && live.profileId == p.id && live.observedPoints > 0;
    int sum(int from, int to) {
      var ms = 0.0;
      for (var pct = from; pct < to; pct++) {
        ms += bands[LearningEngine.bandFor(pct)];
      }
      return ms.round();
    }

    var pts = 0;
    for (final n in p.n) {
      pts += n;
    }
    out.add(ChargerProfileSummary(
      id: p.id,
      name: engine.chargerDisplayName(p),
      userNamed: p.name != null && p.name!.trim().isNotEmpty,
      tier: LearningEngine.chargeTierForWatts(
        p.powerN > 0
            ? p.powerSum / p.powerN
            : (liveHere && live.powerSamples > 0
                ? live.avgW
                : (liveHere && live.powerSamples > 0 ? live.powerEwma : null)),
      ),
      sessions: p.sessions + (liveHere ? 1 : 0),
      points: pts + (liveHere ? live.observedPoints : 0),
      peakWatts: p.powerN > 0 ? p.peakW : (liveHere && live.powerSamples > 0 ? live.peakW : null),
      avgWatts: p.powerN > 0
          ? p.powerSum / p.powerN
          : (liveHere && live.powerSamples > 0 ? live.avgW : null),
      lastTs: p.lastTs,
      ms0to50: sum(0, 50),
      ms50to80: sum(50, 80),
      ms80to100: sum(80, 100),
      ms20to100: sum(20, 100),
      active: p.id == activeProfileId,
    ));
  }
  return out;
}
