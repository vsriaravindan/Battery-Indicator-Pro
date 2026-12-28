import 'dart:math' as math;

import 'package:batterybot_pro/core/learning_engine.dart';
import 'package:batterybot_pro/core/models.dart';
import 'package:batterybot_pro/core/telemetry.dart';

const int kBaseTs = 1800000000000; // fixed clock used across the test-suite

TelemetrySample sample({
  required int id,
  required int ts,
  required int level,
  bool screen = true,
  String? fg,
  int status = BbStatus.discharging,
  int plugged = 0,
  bool saver = false,
  double temp = 31,
  int bright = 128,
  int boot = 1000,
  String net = 'wifi',
  int? currentMa,
  int voltageMv = 3900,
}) {
  return TelemetrySample(
    id: id,
    ts: ts,
    level: level,
    status: status,
    plugged: plugged,
    tempC: temp,
    voltageMv: voltageMv,
    currentMa: currentMa,
    chargeMah: null,
    screenOn: screen,
    fg: fg,
    saver: saver,
    brightness: bright,
    net: net,
    doze: false,
    boot: boot,
  );
}

BatterySnapshot snap({
  required int percent,
  required int status,
  int plugged = 0,
  double tempC = 31,
  int ts = 0,
}) {
  return BatterySnapshot(
    percent: percent,
    level: percent,
    scale: 100,
    status: status,
    plugged: plugged,
    tempC: tempC,
    voltageMv: 3900,
    health: BbHealth.good,
    technology: 'Li-ion',
    currentMa: null,
    chargeMah: null,
    present: true,
    timestampMs: ts == 0 ? kBaseTs : ts,
  );
}

/// Builds unplugged screen-on windows that alternate between apps, each with
/// a known drain rate in % per hour. Ends with a charging boundary sample so
/// the final window closes.
List<TelemetrySample> buildOnSim({
  required Map<String, double> rates,
  required int ts0,
  int startLevel = 92,
  int windowsPerApp = 10,
  int winMin = 10,
}) {
  var ts = ts0;
  var level = startLevel;
  var id = 1;
  final out = <TelemetrySample>[];
  final apps = rates.keys.toList();
  for (var i = 0; i < windowsPerApp * apps.length; i++) {
    final app = apps[i % apps.length];
    final r = rates[app]!;
    for (var m = 0; m < winMin; m++) {
      final lv = (level - r * (m / 60.0)).round();
      out.add(sample(id: id++, ts: ts + m * 60000, level: lv, fg: app));
    }
    ts += winMin * 60000;
    level -= (r * winMin / 60.0).round();
    if (level < 8) break;
  }
  out.add(sample(
    id: id++,
    ts: ts,
    level: level,
    fg: apps.last,
    status: BbStatus.charging,
    plugged: BbPlugged.ac,
  ));
  return out;
}

/// Builds unplugged screen-off windows of [winMin] minutes each at [ratePctH].
List<TelemetrySample> buildOffSim({
  required double ratePctH,
  required int ts0,
  int startLevel = 92,
  int windows = 12,
  int winMin = 120,
}) {
  var ts = ts0;
  var level = startLevel;
  var id = 1;
  final out = <TelemetrySample>[];
  for (var w = 0; w < windows; w++) {
    for (var m = 0; m < winMin; m += 5) {
      final lv = (level - ratePctH * (m / 60.0)).round();
      out.add(sample(id: id++, ts: ts + m * 60000, level: lv, screen: false, fg: null));
    }
    ts += winMin * 60000;
    level -= (ratePctH * winMin / 60.0).round();
    // A brief screen-on blip separates consecutive screen-off windows.
    out.add(sample(id: id++, ts: ts, level: level, screen: true, fg: 'com.example.launcher'));
    out.add(sample(id: id++, ts: ts + 1000, level: level, screen: false, fg: null));
    ts += 1000;
    level = level;
  }
  return out;
}



/// Simulates a charging session from [startLevel] to [endLevel] following
/// per-band ms/% [bands]; current/voltage give a battery-side wattage.
List<TelemetrySample> buildChargeSim({
  required List<double> bands,
  required int startTs,
  int startId = 1,
  int startLevel = 20,
  int endLevel = 100,
  int step = 5,
  int? currentMa = 5000,
  int voltageMv = 4400,
  bool fullEnd = true,
  bool unplug = true,
}) {
  final out = <TelemetrySample>[];
  var ts = startTs;
  var id = startId;
  var level = startLevel;
  out.add(sample(
    id: id++,
    ts: ts,
    level: level,
    status: BbStatus.charging,
    plugged: BbPlugged.ac,
    currentMa: currentMa,
    voltageMv: voltageMv,
  ));
  while (level < endLevel) {
    final next = math.min(endLevel, level + step);
    var dt = 0.0;
    for (var p = level; p < next; p++) {
      dt += bands[LearningEngine.bandFor(p)];
    }
    ts += dt.round();
    level = next;
    final end = fullEnd && level >= 100;
    out.add(sample(
      id: id++,
      ts: ts,
      level: level,
      status: end ? BbStatus.full : BbStatus.charging,
      plugged: BbPlugged.ac,
      currentMa: currentMa,
      voltageMv: voltageMv,
    ));
  }
  if (unplug) {
    out.add(sample(id: id++, ts: ts + 60000, level: level, currentMa: currentMa, voltageMv: voltageMv));
  }
  return out;
}
