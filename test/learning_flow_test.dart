import 'dart:convert';

import 'package:batterybot_pro/core/app_controller.dart';
import 'package:batterybot_pro/core/brain.dart';
import 'package:batterybot_pro/core/fake_bridge.dart';
import 'package:batterybot_pro/core/learning_engine.dart';
import 'package:batterybot_pro/core/models.dart';
import 'package:batterybot_pro/core/telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim_support.dart';

const heavy = 'com.example.heavy';
const light = 'com.example.light';

Future<void> flush() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> settleAsync() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// A bridge with 20 learned screen-on windows (10 per app), resolved forecast
/// history and two usage sessions. The snapshot sits one minute after the
/// recording so the light app is the current context at 44%.
FakeBatteryBridge seededBridge({bool usageAccess = true}) {
  final samples = buildOnSim(
    rates: {heavy: 24.0, light: 12.0},
    ts0: kBaseTs,
    startLevel: 94,
    windowsPerApp: 10,
  );
  final lastTs = samples.last.ts;
  final bridge = FakeBatteryBridge(
    snapshot: snap(percent: 44, status: BbStatus.discharging, ts: lastTs + 60000),
  );
  bridge.seedTelemetry(samples);
  bridge.usageAccess = usageAccess;
  bridge.seedApps({heavy: 'Heavy Game', light: 'Light Reader'});
  bridge.seedUsage([
    UsageSessionRow(id: 1, pkg: heavy, startTs: lastTs - 3600000, endTs: lastTs - 1800000),
    UsageSessionRow(id: 2, pkg: light, startTs: lastTs - 1700000, endTs: lastTs - 600000),
  ]);
  return bridge;
}

void main() {
  group('AppController learning flow', () {
    test('init loads telemetry, learns, predicts from the brain and logs forecasts', () async {
      final bridge = seededBridge();
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();

      expect(c.ready, isTrue);
      expect(c.usageAccess, isTrue);
      expect(c.engine.onWindows, 60);
      expect(c.engine.totalSamples, bridge.telemetry.length);
      expect(c.learningStats.telemetry, bridge.telemetry.length);

      final lf = c.learnedForecast!;
      expect(lf.ready, isTrue);
      expect(lf.kind, 'discharge');
      expect(lf.screenOn, isTrue);
      expect(lf.fg, light);
      expect(lf.idleMs, isNull, reason: 'no screen-off windows were recorded');
      expect(c.predictionSource, 'learned');
      expect(c.prediction, isNotNull);
      expect(c.prediction!.remainingMs, lf.predMs);
      expect(c.prediction!.charged, isFalse);
      expect(c.prediction!.nowMs, bridge.telemetry.last.ts + 60000);
      expect(c.classicPrediction, isNotNull);

      // Forecasts were logged and scored into the database.
      expect(bridge.forecasts, isNotEmpty);
      expect(bridge.forecasts.where((f) => f.outcome == 'resolved'), isNotEmpty);
      expect(c.recentForecasts, isNotEmpty);
      expect(c.recentForecasts.where((f) => f.resolvedTs != null), isNotEmpty);

      // Engine state persisted, and the learned ETA was pushed to the monitor.
      expect(bridge.stateWrites, greaterThan(0));
      expect(bridge.engineState, isNotEmpty);
      final eta = jsonDecode(bridge.lastEngineEta!) as Map<String, dynamic>;
      expect(eta['atMs'], c.prediction!.predictedAtMs);
      expect(eta['level'], 44);
      expect(eta['status'], BbStatus.discharging);
      expect(eta['plugged'], 0);
      expect(eta['charged'], false);

      // Usage windows and app labels are loaded for the UI.
      expect(c.appLabels[heavy], 'Heavy Game');
      expect(c.usageSessions, hasLength(2));
      c.dispose();
    });

    test('falls back to the classic estimator without telemetry', () async {
      final bridge = FakeBatteryBridge(
        snapshot: snap(percent: 55, status: BbStatus.discharging, ts: kBaseTs),
      );
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      expect(c.engine.onWindows, 0);
      expect(c.learnedForecast, isNotNull);
      expect(c.learnedForecast!.ready, isFalse);
      expect(c.predictionSource, 'classic');
      expect(c.prediction, isNotNull);
      expect(c.prediction!.remainingMs, greaterThan(0));
      expect(bridge.forecasts, isEmpty);
      expect(bridge.lastEngineEta, isNull);
      c.dispose();
    });

    test('restarting the app reuses the persisted engine state without double counting', () async {
      final bridge = seededBridge();
      final c1 = AppController(bridge: bridge);
      await c1.init();
      await flush();
      final windows = c1.engine.onWindows;
      final total = c1.engine.totalSamples;
      final accN = c1.engine.accN;
      final forecastCount = bridge.forecasts.length;
      expect(windows, 60);
      expect(accN, greaterThan(0));
      c1.dispose();

      final c2 = AppController(bridge: bridge);
      await c2.init();
      await flush();
      expect(c2.engine.onWindows, windows);
      expect(c2.engine.totalSamples, total);
      expect(c2.engine.accN, accN);
      expect(bridge.forecasts.length, forecastCount);
      expect(c2.predictionSource, 'learned');
      c2.dispose();
    });

    test('new telemetry is ingested incrementally and unlocks the learned forecast', () async {
      const a = 'com.example.alpha';
      const b = 'com.example.beta';
      // 6 short slow windows = 6 one-percent drain readings: not enough yet.
      final first = buildOnSim(rates: {a: 6.0, b: 6.0}, ts0: kBaseTs, startLevel: 96, windowsPerApp: 3);
      final bridge = FakeBatteryBridge(
        snapshot: snap(percent: 70, status: BbStatus.discharging, ts: first.last.ts + 60000),
      );
      bridge.seedTelemetry(first);
      bridge.usageAccess = true;
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      expect(c.engine.onWindows, 6);
      expect(c.learnedForecast!.ready, isFalse);
      expect(c.predictionSource, 'classic');

      // A later discharge session adds enough windows to become ready.
      final second = buildOnSim(
        rates: {a: 20.0, b: 20.0},
        ts0: first.last.ts + 3600000,
        startLevel: 88,
        windowsPerApp: 6,
      );
      bridge.seedTelemetry(second);
      final snapTs = second.last.ts + 60000;
      bridge.emitSnapshot(snap(percent: 40, status: BbStatus.discharging, ts: snapTs));
      await settleAsync();
      await flush();

      expect(c.engine.onWindows, greaterThanOrEqualTo(kMinOnWindows));
      expect(c.engine.totalSamples, bridge.telemetry.length);
      expect(c.learnedForecast!.ready, isTrue);
      expect(c.predictionSource, 'learned');
      expect(c.snapshot.percent, 40);
      expect(bridge.forecasts, isNotEmpty);
      c.dispose();
    });

    test('usage access can be granted later; labels and sessions refresh', () async {
      final bridge = seededBridge(usageAccess: false);
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      expect(c.usageAccess, isFalse);
      expect(c.usageSessions, hasLength(2), reason: 'sessions already recorded stay available');

      await c.openUsageAccessSettings();
      expect(bridge.calls, contains('openUsageAccessSettings'));

      bridge.usageAccess = true;
      bridge.seedApps({heavy: 'Heavy Game'});
      await c.refreshLearning();
      await flush();
      expect(c.usageAccess, isTrue);
      expect(c.appLabels[heavy], 'Heavy Game');
      c.dispose();
    });

    test('clearLearningData wipes telemetry, forecasts and the model but keeps alarms/settings', () async {
      final bridge = seededBridge();
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      expect(c.predictionSource, 'learned');
      await c.addAlarm(const BatteryAlarm(type: AlarmType.chargeDrops, threshold: 20));
      expect(c.alarms, hasLength(1));

      await c.clearLearningData();
      await flush();
      expect(bridge.calls, contains('clearLearningData'));
      expect(bridge.telemetry, isEmpty);
      expect(bridge.forecasts, isEmpty);
      expect(bridge.engineState, isEmpty);
      expect(bridge.lastEngineEta, '');
      expect(c.learningStats.telemetry, 0);
      expect(c.engine.onWindows, 0);
      expect(c.engine.totalSamples, 0);
      expect(c.learnedForecast!.ready, isFalse);
      expect(c.predictionSource, isNot('learned'));
      expect(c.alarms, hasLength(1));
      expect(c.settings.monitorEnabled, isTrue);
      c.dispose();
    });

    test('exportLearningCsv shares the AI-free telemetry CSV', () async {
      final bridge = seededBridge();
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      final path = await c.exportLearningCsv();
      expect(path, isNotEmpty);
      expect(bridge.calls, contains('exportLearningCsv'));
      expect(bridge.sharedFiles['batterybot-brain.csv'], contains('level,status,plugged,screen,foreground_app'));
      c.dispose();
    });

    test('charging uses the classic estimate until enough charge data is learned', () async {
      final bridge = FakeBatteryBridge(
        snapshot: snap(percent: 60, status: BbStatus.charging, plugged: BbPlugged.ac, ts: kBaseTs),
      );
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      expect(c.learnedForecast!.kind, 'charge');
      expect(c.learnedForecast!.ready, isFalse);
      expect(c.predictionSource, 'classic');
      expect(c.prediction!.charged, isTrue);
      expect(bridge.lastEngineEta ?? '', '');
      c.dispose();
    });
  });

  group('charging charger profiles', () {
    const fastBands = [30000.0, 30000.0, 32000.0, 35000.0, 60000.0];

    /// Snapshot charging at 62% (22 W into battery) with an active session
    /// that started at 20% on the fast charger.
    FakeBatteryBridge seededChargingBridge() {
      final sim = buildChargeSim(
        bands: fastBands,
        startTs: kBaseTs,
        startLevel: 20,
        endLevel: 62,
        step: 6,
        fullEnd: false,
        unplug: false,
      );
      final lastTs = sim.last.ts;
      final bridge = FakeBatteryBridge(
        snapshot: snap(percent: 62, status: BbStatus.charging, plugged: BbPlugged.ac, ts: lastTs + 5000),
      );
      bridge.seedTelemetry(sim);
      return bridge;
    }

    test('learned charging forecast uses the live charger profile, watts and tier', () async {
      final bridge = seededChargingBridge();
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();

      expect(c.engine.profiles, hasLength(1));
      final profile = c.engine.profiles.first;
      expect(profile.sessions, 0, reason: 'the session is still in progress');
      expect(c.predictionSource, 'learned');
      expect(c.prediction!.charged, isTrue);

      final lf = c.learnedForecast!;
      expect(lf.kind, 'charge');
      expect(lf.ready, isTrue);
      final info = lf.charge!;
      expect(info.matched, isTrue);
      expect(info.profileId, profile.id);
      expect(info.profileName, contains('Fast charger'));
      expect(info.userNamed, isFalse);
      expect(info.watts, closeTo(22.0, 0.5));
      expect(info.tier, 'fast');
      expect(info.pctPerMin, isNotNull);
      expect(info.sessionGainPct, 42);
      expect(lf.loMs, lessThan(lf.predMs));
      expect(lf.hiMs, greaterThan(lf.predMs));
      // 62 -> 100 on the fast curve is roughly 30 minutes.
      expect(lf.predMs, closeTo(44 * 60000, 14 * 60000));
      expect(bridge.lastEngineEta, isNotNull);
      final eta = jsonDecode(bridge.lastEngineEta!) as Map<String, dynamic>;
      expect(eta['charged'], true);
      expect(eta['atMs'], c.prediction!.predictedAtMs);
      c.dispose();
    });

    test('renameCharger stores the name in engine state and survives a restart', () async {
      final bridge = seededChargingBridge();
      final c = AppController(bridge: bridge);
      await c.init();
      await flush();
      final id = c.engine.profiles.first.id;

      expect(await c.renameCharger(id, '  My 67W Realme  '), isTrue);
      final p = c.engine.profileById(id)!;
      expect(p.name, 'My 67W Realme');
      expect(c.engine.chargerDisplayName(p), 'My 67W Realme');
      expect(c.learnedForecast!.charge!.profileName, 'My 67W Realme');
      expect(c.learnedForecast!.charge!.userNamed, isTrue);
      expect(bridge.engineState, contains('My 67W Realme'));

      expect(await c.renameCharger(999, 'Nope'), isFalse);
      c.dispose();

      final c2 = AppController(bridge: bridge);
      await c2.init();
      await flush();
      expect(c2.engine.profiles, hasLength(1));
      expect(c2.engine.chargerDisplayName(c2.engine.profiles.first), 'My 67W Realme');
      expect(c2.learnedForecast!.charge!.profileName, 'My 67W Realme');

      // A blank name falls back to the automatic label.
      expect(await c2.renameCharger(id, '   '), isTrue);
      expect(c2.engine.profiles.first.name, isNull);
      expect(c2.learnedForecast!.charge!.profileName, contains('Fast charger'));
      c2.dispose();
    });
  });

  group('brain report helpers', () {
    test('humanizePackage and appLabelFor produce friendly names', () {
      expect(humanizePackage('com.instagram.android'), 'Instagram');
      expect(humanizePackage('org.mozilla.firefox'), 'Firefox');
      expect(humanizePackage('com.example.my_app'), 'My app');
      expect(humanizePackage('single'), 'Single');
      expect(appLabelFor({heavy: 'Heavy Game'}, heavy), 'Heavy Game');
      expect(appLabelFor({}, 'com.whatsapp'), 'Whatsapp');
      expect(appLabelFor({}, null), 'No app in front');
    });

    test('usage aggregation clips sessions to today / week / month windows', () {
      final now = DateTime(2027, 1, 15, 12, 0).millisecondsSinceEpoch;
      final todayStart = DateTime(2027, 1, 15).millisecondsSinceEpoch;
      final sessions = [
        // Yesterday: only counts for week/month.
        UsageSessionRow(id: 1, pkg: heavy, startTs: todayStart - 3600000, endTs: todayStart - 1800000),
        // Today, fully inside today.
        UsageSessionRow(id: 2, pkg: light, startTs: todayStart + 3600000, endTs: todayStart + 5400000),
        // Straddles midnight: today gets only the part after midnight.
        UsageSessionRow(id: 3, pkg: heavy, startTs: todayStart - 600000, endTs: todayStart + 600000),
        // 20 days ago: month only.
        UsageSessionRow(id: 4, pkg: 'com.example.old', startTs: now - 20 * 86400000, endTs: now - 20 * 86400000 + 900000),
        // Ends in the future: clipped to now.
        UsageSessionRow(id: 5, pkg: light, startTs: now - 600000, endTs: now + 6000000),
      ];
      final agg = aggregateUsage(sessions, nowMs: now);
      expect(agg.todayMs[heavy], 600000);
      expect(agg.weekMs[heavy], 1200000 + 1800000);
      expect(agg.todayMs[light], 1800000 + 600000);
      expect(agg.monthMs['com.example.old'], 900000);
      expect(agg.todayMs['com.example.old'], isNull);
      expect(totalUsageMs(agg.todayMs), 600000 + 1800000 + 600000);

      final summary = summarizeAppUsage(sessions, {heavy: 'Heavy Game'}, nowMs: now, limit: 2);
      expect(summary, hasLength(2));
      expect(summary.first.pkg, heavy);
      expect(summary.first.label, 'Heavy Game');
      expect(summary.first.weekMs, 3000000);
    });

    test('chargeSummaries mirror the engine curve for every plug type', () {
      final engine = LearningEngine();
      final summaries = chargeSummaries(engine);
      expect(summaries.map((s) => s.plug), [BbPlugged.ac, BbPlugged.usb, BbPlugged.wireless]);
      for (final s in summaries) {
        expect(s.learnedPoints, 0);
        expect(s.ms20to100, engine.chargeMsToFull(s.plug, 20));
        expect(s.ms0to50 + s.ms50to80 + s.ms80to100, engine.chargeMsToFull(s.plug, 0));
        expect(s.ms20to100, greaterThan(30 * 60000));
        expect(s.ms20to100, lessThan(4 * 3600000));
      }
      expect(summaries[0].ms20to100, lessThan(summaries[1].ms20to100));
    });

    test('accuracyHistory and accuracyTrend read the daily buckets', () {
      final engine = LearningEngine();
      final now = kBaseTs;
      final today = utcDayIndex(now);
      engine.accDays[today] = [4, 8 * 60000, 3];
      engine.accDays[today - 1] = [2, 6 * 60000, 2];
      engine.accDays[today - 8] = [5, 40 * 60000, 4];
      engine.accDays[today - 10] = [5, 30 * 60000, 4];
      engine.accDays[today - 20] = [9, 1, 0];

      final history = accuracyHistory(engine, nowMs: now, days: 14);
      expect(history.map((d) => d.dayIndex), [today - 10, today - 8, today - 1, today]);
      expect(history.last.meanAbsErrorMs, 2 * 60000);
      expect(history.last.coveragePct, 75);

      final trend = accuracyTrend(engine, nowMs: now);
      // Last 7 days: day 0 (sum 8m, n 4) + day -1 (6m, n 2) = 14m / 6.
      expect(trend.last7, closeTo(14 * 60000 / 6, 1e-6));
      // Days -8 and -10 are 8-14 days ago: (40m + 30m) across 10 forecasts = 7m.
      expect(trend.prev7, closeTo((40 + 30) * 60000 / 10, 1e-6));
      expect(trend.last7!, lessThan(trend.prev7!));
    });
  });
}
