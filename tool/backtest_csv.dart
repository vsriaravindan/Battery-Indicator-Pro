// ignore_for_file: avoid_print
//
// Replays an exported Battery brain telemetry CSV through the learning engine
// and reports what it learned and how accurate its forecasts were.
//
// Usage:
//   dart run tool/backtest_csv.dart path/to/batterybot-brain-*.csv
//
// The CSV is read locally; nothing is uploaded.
import 'dart:io';

import 'package:batterybot_pro/core/learning_engine.dart';
import 'package:batterybot_pro/core/models.dart';
import 'package:batterybot_pro/core/telemetry.dart';

List<List<String>> _parseCsv(String raw) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cur = StringBuffer();
  var inQuotes = false;
  for (var i = 0; i < raw.length; i++) {
    final c = raw[i];
    if (inQuotes) {
      if (c == '"') {
        if (i + 1 < raw.length && raw[i + 1] == '"') {
          cur.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        cur.write(c);
      }
      continue;
    }
    if (c == '"') {
      inQuotes = true;
    } else if (c == ',') {
      row.add(cur.toString());
      cur.clear();
    } else if (c == '\n' || c == '\r') {
      if (c == '\r' && i + 1 < raw.length && raw[i + 1] == '\n') i++;
      row.add(cur.toString());
      cur.clear();
      if (row.any((v) => v.isNotEmpty)) rows.add(row);
      row = <String>[];
    } else {
      cur.write(c);
    }
  }
  row.add(cur.toString());
  if (row.any((v) => v.isNotEmpty)) rows.add(row);
  return rows;
}

TelemetrySample _sampleFromRow(Map<String, String> r) {
  int i(String k, [int fallback = 0]) => int.tryParse(r[k] ?? '') ?? fallback;
  double d(String k, [double fallback = 0]) => double.tryParse(r[k] ?? '') ?? fallback;
  final curRaw = int.tryParse(r['current_ma'] ?? '');
  final chargeRaw = double.tryParse(r['charge_mah'] ?? '');
  return TelemetrySample(
    id: i('id'),
    ts: i('ts'),
    level: i('level'),
    status: i('status', BbStatus.unknown),
    plugged: i('plugged'),
    tempC: d('temp_c'),
    voltageMv: normalizeVoltageMv(i('voltage_mv')),
    currentMa: curRaw,
    chargeMah: chargeRaw,
    screenOn: i('screen') == 1,
    fg: (r['foreground_app'] ?? '').isEmpty ? null : r['foreground_app'],
    saver: i('battery_saver') == 1,
    brightness: i('brightness', -1),
    net: (r['network'] ?? 'none').isEmpty ? 'none' : r['network']!,
    doze: i('doze') == 1,
    boot: i('boot'),
  );
}

String _dur(num ms) {
  if (ms.isNaN || !ms.isFinite) return 'n/a';
  final m = (ms / 60000).round();
  if (m < 60) return '${m}m';
  return '${m ~/ 60}h ${m % 60}m';
}

double _mean(List<double> v) => v.isEmpty ? double.nan : v.reduce((a, b) => a + b) / v.length;

double _median(List<double> v) {
  if (v.isEmpty) return double.nan;
  final s = [...v]..sort();
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}

class _Ck {
  _Ck(this.index, this.requireSameApp);
  final int index;
  final bool requireSameApp;
}

void main(List<String> args) {
  if (args.isEmpty) {
    stderr.writeln('usage: dart run tool/backtest_csv.dart <export.csv>');
    exit(2);
  }
  final rows = _parseCsv(File(args.first).readAsStringSync());
  final header = rows.first;
  final samples = <TelemetrySample>[];
  for (final r in rows.skip(1)) {
    final m = <String, String>{};
    for (var i = 0; i < header.length && i < r.length; i++) {
      m[header[i]] = r[i];
    }
    samples.add(_sampleFromRow(m));
  }
  samples.sort((a, b) => a.ts.compareTo(b.ts));

  const horizonMin = 20;
  const horizonMax = 30;
  const stepMin = 5;

  // Checkpoints: every 5 minutes of an unplugged discharge span whose screen
  // state stays the same for the next 20-30 minutes and whose level falls.
  // "any" allows app switches (real mixed use), "same" keeps the same app.
  bool validHorizon(int i, bool requireSameApp) {
    final s = samples[i];
    if (!s.dischargingUnplugged || s.level <= 3 || s.level >= 97) return false;
    for (var j = i + 1; j < samples.length; j++) {
      final f = samples[j];
      final dt = f.ts - s.ts;
      if (!f.dischargingUnplugged || f.screenOn != s.screenOn) return false;
      if (requireSameApp && (f.fg ?? '') != (s.fg ?? '')) return false;
      if (f.level > s.level) return false;
      if (dt >= horizonMin * 60000) {
        return dt <= horizonMax * 60000 && f.level < s.level;
      }
    }
    return false;
  }

  final cks = <_Ck>[];
  var lastTs = -1;
  for (var i = 0; i < samples.length; i++) {
    final s = samples[i];
    if (lastTs >= 0 && s.ts - lastTs < stepMin * 60000) continue;
    if (validHorizon(i, false)) {
      lastTs = s.ts;
      cks.add(_Ck(i, false));
      if (validHorizon(i, true)) cks.add(_Ck(i, true));
    }
  }
  final byIndex = <int, List<bool>>{};
  for (final c in cks) {
    byIndex.putIfAbsent(c.index, () => []).add(c.requireSameApp);
  }

  final engine = LearningEngine();
  final pending = <_Pending>[];
  final relAll = <double>[];
  final absAll = <double>[];
  final biasAll = <double>[];
  final relSame = <double>[];
  final absSame = <double>[];
  final relAny = <double>[];
  final absAny = <double>[];
  final predRates = <double>[];
  final actRates = <double>[];
  final globalRel = <double>[];
  final appRel = <double>[];
  var gSum = 0.0, gW = 0.0;
  final appSum = <String, double>{}, appW = <String, double>{};
  var readyAt = -1;

  for (var i = 0; i < samples.length; i++) {
    final s = samples[i];
    engine.processSamples([s]);
    if (readyAt < 0 && engine.dischargeReady) readyAt = s.ts;

    final due = pending.where((c) => s.ts - c.ts >= horizonMin * 60000).toList();
    for (final c in due) {
      pending.remove(c);
      if (s.ts - c.ts > horizonMax * 60000 || !s.dischargingUnplugged) continue;
      if (s.screenOn != c.screenOn) continue;
      if (c.requireSameApp && (s.fg ?? '') != c.fg) continue;
      if (s.level >= c.level) continue;
      final hours = (s.ts - c.ts) / 3600000.0;
      final actualRate = (c.level - s.level) / hours;
      if (actualRate <= 0.05) continue;
      final rel = (c.rate - actualRate).abs() / actualRate;
      relAll.add(rel);
      absAll.add((c.rate - actualRate).abs());
      biasAll.add((c.rate - actualRate) / actualRate);
      predRates.add(c.rate);
      actRates.add(actualRate);
      if (c.requireSameApp) {
        relSame.add(rel);
        absSame.add((c.rate - actualRate).abs());
      } else {
        relAny.add(rel);
        absAny.add((c.rate - actualRate).abs());
      }
      // Simple online baselines trained on resolved checkpoints only.
      if (c.globalRate != null) {
        globalRel.add((c.globalRate! - actualRate).abs() / actualRate);
        appRel.add((c.appRate! - actualRate).abs() / actualRate);
      }
      final key = s.fg ?? '';
      gSum += actualRate * hours;
      gW += hours;
      appSum[key] = (appSum[key] ?? 0) + actualRate * hours;
      appW[key] = (appW[key] ?? 0) + hours;
    }

    if (byIndex.containsKey(i)) {
      final snap = BatterySnapshot(
        percent: s.level,
        level: s.level,
        scale: 100,
        status: s.status,
        plugged: s.plugged,
        tempC: s.tempC,
        voltageMv: s.voltageMv,
        health: BbHealth.good,
        technology: 'Li-ion',
        currentMa: s.currentMa,
        chargeMah: s.chargeMah?.round(),
        present: true,
        timestampMs: s.ts,
      );
      final f = engine.forecastForSnapshot(snap, nowMs: s.ts);
      final gMean = gW > 0 ? gSum / gW : null;
      final key = s.fg ?? '';
      final w = appW[key] ?? 0;
      final aMean = gMean == null ? null : (w > 0 ? ((appSum[key] ?? 0) + 60 * gMean) / (w + 60) : gMean);
      for (final same in byIndex[i]!) {
        if (f != null && f.ready && f.kind == 'discharge' && f.rate > 0) {
          final inst = s.screenOn
              ? engine.onRateAt(
                  level: s.level.toDouble(),
                  brightness: s.brightness01,
                  saver: s.saver,
                  tempC: s.tempC,
                  fg: s.fg,
                )
              : engine.offRateAt(level: s.level.toDouble(), saver: s.saver, tempC: s.tempC);
          pending.add(_Pending(
            ts: s.ts,
            level: s.level,
            rate: inst,
            screenOn: s.screenOn,
            fg: s.fg,
            requireSameApp: same,
            globalRate: gMean,
            appRate: aMean,
          ));
        }
      }
    }
  }

  final first = samples.first;
  final last = samples.last;
  final spanDays = (last.ts - first.ts) / 86400000.0;

  print('=== Battery brain backtest ===');
  print('samples: ${samples.length} over ${spanDays.toStringAsFixed(2)} days');
  print('telemetry days: ${engine.telemetryDays.length}, totalSamples: ${engine.totalSamples}');
  print('screen-on drain readings learned: ${engine.onWindows} (min $kMinOnWindows)');
  print('standby drain readings learned: ${engine.offWindows} (min $kMinOffWindows)');
  if (readyAt > 0) {
    print('discharge forecast became ready after ${_dur(readyAt - first.ts)} of replay');
  } else {
    print('discharge forecast NEVER became ready');
  }
  print('apps observed: ${engine.appObs.length}, with slots: ${engine.slotOf.length}');
  final effects = engine.appEffects();
  for (final e in effects.take(10)) {
    print('  app ${e.pkg.padRight(42)} ${e.totalPctPerHour.toStringAsFixed(1)}%/h '
        '(${e.extraPctPerHour >= 0 ? '+' : ''}${e.extraPctPerHour.toStringAsFixed(1)} vs avg, ${e.windows} readings)');
  }
  for (final pkg in const [
    'com.openmausbot.companion',
    'app.morphe.android.youtube',
    'com.android.launcher',
  ]) {
    final e = effects.where((x) => x.pkg == pkg).firstOrNull;
    print('  key $pkg: ${e == null ? 'no effect yet' : '${e.totalPctPerHour.toStringAsFixed(1)}%/h (${e.extraPctPerHour.toStringAsFixed(1)}, ${e.windows} readings)'}; obs=${engine.appObs[pkg] ?? 0}');
  }
  print('charging points learned: ${engine.chargeLearnedPoints}, charger profiles: ${engine.profiles.length}');
  for (final p in engine.profiles) {
    print('  charger ${engine.chargerDisplayName(p).padRight(28)} sessions=${p.sessions} '
        'peakW=${p.peakW.toStringAsFixed(1)} avgW=${p.powerN > 0 ? (p.powerSum / p.powerN).toStringAsFixed(1) : '-'}');
  }
  final th = engine.onModel.theta;
  print('on model theta: base=${th[0].toStringAsFixed(2)} bright=${th[1].toStringAsFixed(2)} '
      'saver=${th[2].toStringAsFixed(2)} level=${th[3].toStringAsFixed(2)} temp=${th[4].toStringAsFixed(2)} '
      'other=${th[5].toStringAsFixed(2)}');
  print('on resid var ${engine.onResidVar.toStringAsFixed(1)}, off resid var ${engine.offResidVar.toStringAsFixed(1)}');

  final lastSnap = BatterySnapshot(
    percent: last.level,
    level: last.level,
    scale: 100,
    status: last.status,
    plugged: last.plugged,
    tempC: last.tempC,
    voltageMv: last.voltageMv,
    health: BbHealth.good,
    technology: 'Li-ion',
    currentMa: last.currentMa,
    chargeMah: last.chargeMah?.round(),
    present: true,
    timestampMs: last.ts + 1000,
  );
  final lf = engine.forecastForSnapshot(lastSnap, nowMs: last.ts + 1000);
  print('final forecast: ${lf == null ? 'none' : '${lf.kind} ready=${lf.ready} rate=${lf.rate.toStringAsFixed(2)}%/h '
      'eta=${_dur(lf.predMs)} range=${_dur(lf.loMs)}..${_dur(lf.hiMs)} windows=${lf.windows}'}');

  print('');
  print('engine scored forecasts: n=${engine.accN} mean=${_dur(engine.meanAbsErrorMs ?? double.nan)} '
      'median=${_dur(engine.medianAbsErrorMs ?? double.nan)} '
      'coverage=${engine.coveragePct == null ? 'n/a' : '${engine.coveragePct!.toStringAsFixed(0)}%'}');
  double qOf(List<double> v, double f) {
    if (v.isEmpty) return double.nan;
    final s = [...v]..sort();
    return s[((s.length - 1) * f).round().clamp(0, s.length - 1)];
  }
  print('  q needs: on n=${engine.onQNeed.length} p50=${qOf(engine.onQNeed, .5).toStringAsFixed(2)} '
      'p80=${qOf(engine.onQNeed, .8).toStringAsFixed(2)} p90=${qOf(engine.onQNeed, .9).toStringAsFixed(2)} '
      '=> qOn=${engine.qOn.toStringAsFixed(2)}; off n=${engine.offQNeed.length} qOff=${engine.qOff.toStringAsFixed(2)}');
  final engAbs = engine.accRecent.map((e) => e.errorMs.abs().toDouble()).toList()..sort();
  if (engAbs.isNotEmpty) {
    print('  p90=${_dur(engAbs[((engAbs.length - 1) * 0.9).round()])}');
  }
  print('end-to-end checkpoints (20-30 min ahead): ${relAll.length} '
      '(any-app ${relAny.length}, same-app ${relSame.length})');
  if (relAll.isNotEmpty) {
    print('  predicted rate ${_mean(predRates).toStringAsFixed(2)} %/h vs actual ${_mean(actRates).toStringAsFixed(2)} %/h '
        '(mean bias ${(_mean(biasAll) * 100).toStringAsFixed(1)}%)');
    print('  ANY-APP drain rate: median abs ${_median(absAny).toStringAsFixed(2)} %/h, median rel ${(_median(relAny) * 100).toStringAsFixed(1)}%');
    print('  SAME-APP drain rate: median abs ${_median(absSame).toStringAsFixed(2)} %/h, median rel ${(_median(relSame) * 100).toStringAsFixed(1)}%');
    print('  simple baselines (same-app subset): global mean ${(_median(globalRel) * 100).toStringAsFixed(1)}%, '
        'per-app mean ${(_median(appRel) * 100).toStringAsFixed(1)}% (n=${globalRel.length})');
  }
}

class _Pending {
  _Pending({
    required this.ts,
    required this.level,
    required this.rate,
    required this.screenOn,
    required this.fg,
    required this.requireSameApp,
    required this.globalRate,
    required this.appRate,
  });
  final int ts;
  final int level;
  final double rate;
  final bool screenOn;
  final String? fg;
  final bool requireSameApp;
  final double? globalRate;
  final double? appRate;
}
