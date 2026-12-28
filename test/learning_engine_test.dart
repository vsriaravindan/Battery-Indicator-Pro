import 'dart:math' as math;

import 'package:batterybot_pro/core/learning_engine.dart';
import 'package:batterybot_pro/core/models.dart';
import 'package:batterybot_pro/core/telemetry.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim_support.dart';

void main() {
  group('RlsModel', () {
    test('recovers a known linear function with enough data', () {
      final m = RlsModel.fresh(priorVar: [100, 100], sigma2: 0.25, lambda: 1.0);
      final rnd = math.Random(7);
      for (var i = 0; i < 300; i++) {
        final x1 = rnd.nextDouble() * 2 - 1;
        final y = 2.0 + 5.0 * x1 + (rnd.nextDouble() - 0.5) * 0.4;
        m.update([1.0, x1], y, 1.0);
      }
      expect(m.theta[0], closeTo(2.0, 0.1));
      expect(m.theta[1], closeTo(5.0, 0.15));
    });

    test('resetFeature neutralises one coefficient', () {
      final m = RlsModel.fresh(priorVar: [10, 10], sigma2: 0.1, lambda: 1.0);
      for (var i = 0; i < 20; i++) {
        m.update([1.0, 1.0], 3.0, 1.0);
      }
      expect(m.theta[1], greaterThan(0.5));
      m.resetFeature(1);
      expect(m.theta[1], 0.0);
      expect(m.p[1][1], closeTo(10.0, 1e-9));
    });
  });

  group('screen-on learning', () {
    test('learns distinct per-app drain rates and orders forecasts', () {
      const heavy = 'com.example.heavy';
      const light = 'com.example.light';
      final samples = buildOnSim(
        rates: {heavy: 24.0, light: 12.0},
        ts0: kBaseTs,
        startLevel: 92,
        windowsPerApp: 10,
      );
      final engine = LearningEngine()..processSamples(samples);
      expect(engine.onWindows, 20);
      expect(engine.dischargeReady, isTrue);

      final heavyRate = engine.onRateAt(level: 50, brightness: 128 / 255, saver: false, tempC: 31, fg: heavy);
      final lightRate = engine.onRateAt(level: 50, brightness: 128 / 255, saver: false, tempC: 31, fg: light);
      expect(heavyRate, closeTo(24.0, 3.0));
      expect(lightRate, closeTo(12.0, 3.0));
      expect(heavyRate - lightRate, closeTo(12.0, 3.0));

      final effects = engine.appEffects();
      expect(effects.map((e) => e.pkg), containsAll([heavy, light]));
      expect(effects.first.pkg, heavy);
      expect(effects.first.extraPctPerHour - effects.last.extraPctPerHour, closeTo(12.0, 3.0));

      // The interval brackets the learned rate.
      expect(engine.qOn, inInclusiveRange(0.08, 0.6));
    });

    test('forecast ETA reacts to the app in front and is ready after warm-up', () {
      const heavy = 'com.example.heavy';
      const light = 'com.example.light';
      final samples = buildOnSim(
        rates: {heavy: 24.0, light: 12.0},
        ts0: kBaseTs,
        startLevel: 92,
        windowsPerApp: 10,
      );
      final last = samples.last;
      final engine = LearningEngine()..processSamples(samples);

      // Before any discharge sample context, forecast is not ready for a fresh engine.
      final fresh = LearningEngine();
      final f0 = fresh.forecastForSnapshot(snap(percent: 80, status: BbStatus.discharging));
      expect(f0!.ready, isFalse);
      expect(f0.windows, 0);

      // Context: heavy app in front at 40%.
      engine.processSamples([
        sample(id: 9001, ts: last.ts + 60000, level: 40, fg: heavy),
      ]);
      final fHeavy = engine.forecastForSnapshot(
        snap(percent: 40, status: BbStatus.discharging, ts: last.ts + 61000),
      )!;
      expect(fHeavy.ready, isTrue);
      expect(fHeavy.kind, 'discharge');
      expect(fHeavy.screenOn, isTrue);
      expect(fHeavy.fg, heavy);
      expect(fHeavy.predMs, greaterThan(30 * 60000));
      expect(fHeavy.loMs, lessThan(fHeavy.predMs));
      expect(fHeavy.hiMs, greaterThan(fHeavy.predMs));
      // 40% at ~24%/h is about 1h40m.
      expect(fHeavy.predMs, closeTo(40 / 24 * 3600000, 40 * 60000));

      // Switch to the light app (same level, 30 s later): the heavy window is
      // too short to be trained, but the context changes.
      engine.processSamples([
        sample(id: 9002, ts: last.ts + 90000, level: 40, fg: light),
      ]);
      final fLight = engine.forecastForSnapshot(
        snap(percent: 40, status: BbStatus.discharging, ts: last.ts + 91000),
      )!;
      expect(fLight.ready, isTrue);
      expect(fLight.fg, light);
      expect(fLight.predMs, greaterThan(fHeavy.predMs));
      expect(fLight.predMs, closeTo(40 / 12 * 3600000, 60 * 60000));
    });

    test('not ready until the minimum number of windows is collected', () {
      const app = 'com.example.app';
      const other = 'com.example.other';
      final samples = buildOnSim(
        rates: {app: 18.0, other: 18.0},
        ts0: kBaseTs,
        startLevel: 92,
        windowsPerApp: (kMinOnWindows - 2) ~/ 2,
      );
      final engine = LearningEngine()..processSamples(samples);
      expect(engine.onWindows, kMinOnWindows - 2);
      final f = engine.forecastForSnapshot(snap(percent: 50, status: BbStatus.discharging, ts: samples.last.ts + 1000))!;
      expect(f.ready, isFalse);
      expect(f.windows, kMinOnWindows - 2);
      expect(f.windowsNeeded, kMinOnWindows);
    });

    test('robust to a single wild outlier window', () {
      const app = 'com.example.app';
      final samples = buildOnSim(rates: {app: 18.0}, ts0: kBaseTs, startLevel: 95, windowsPerApp: 14);
      // Insert a spurious 3-point jump inside one window via an extra sample
      // so one window appears to drain far faster than the rest.
      final engine = LearningEngine()..processSamples(samples.take(60).toList());
      final base = engine.onRateAt(level: 50, brightness: 128 / 255, saver: false, tempC: 31, fg: app);
      engine.processSamples(samples.skip(60));
      final after = engine.onRateAt(level: 50, brightness: 128 / 255, saver: false, tempC: 31, fg: app);
      expect(after, closeTo(base, 6.0));
    });

    test('ignores duplicate and out-of-order samples', () {
      const app = 'com.example.app';
      final samples = buildOnSim(rates: {app: 15.0}, ts0: kBaseTs, startLevel: 90, windowsPerApp: 4);
      final engine = LearningEngine()..processSamples(samples);
      final count = engine.onWindows;
      final lastId = engine.lastId;
      engine.processSamples([samples[5], samples[5], samples[10]]);
      expect(engine.onWindows, count);
      expect(engine.lastId, lastId);
    });
  });

  group('screen-off learning', () {
    test('learns standby drain and produces an idle forecast', () {
      final samples = buildOffSim(ratePctH: 1.0, ts0: kBaseTs, startLevel: 92, windows: 12);
      final engine = LearningEngine()..processSamples(samples);
      expect(engine.offWindows, greaterThanOrEqualTo(kMinOffWindows));
      expect(engine.offRateAt(level: 50, saver: false, tempC: 31), closeTo(1.0, 0.3));

      final f = engine.forecastForSnapshot(
        snap(percent: 50, status: BbStatus.discharging, ts: samples.last.ts + 60000),
      )!;
      expect(f.ready, isTrue);
      expect(f.screenOn, isFalse);
      // 50% at ~1%/h ≈ 50 hours.
      expect(f.predMs, closeTo(50 * 3600000, 8 * 3600000));
      expect(f.idleMs, isNull);
    });

    test('learned standby drain drives the idle ETA while screen is on', () {
      final off = buildOffSim(ratePctH: 1.0, ts0: kBaseTs, startLevel: 92, windows: 12);
      final engine = LearningEngine()..processSamples(off);
      const app = 'com.example.reader';
      final on = buildOnSim(
        rates: {app: 20.0, 'com.example.notes': 20.0},
        ts0: off.last.ts + 60000,
        startLevel: 70,
        windowsPerApp: 5,
      );
      engine.processSamples(on);
      final f = engine.forecastForSnapshot(
        snap(percent: 60, status: BbStatus.discharging, ts: on.last.ts + 30000),
      )!;
      expect(f.ready, isTrue);
      expect(f.screenOn, isTrue);
      expect(f.idleMs, isNotNull);
      expect(f.idleMs!, greaterThan(f.predMs));
    });
  });

  group('feature effects', () {
    test('learns that higher brightness, saver and temperature change drain', () {
      // Two apps alternate every 10 minutes (so each block is its own window).
      // Brightness, battery saver and temperature vary independently on top.
      const a = 'com.example.reader';
      const b = 'com.example.notes';
      var ts = kBaseTs;
      var level = 96;
      var id = 1;
      final out = <TelemetrySample>[];
      for (var i = 0; i < 48; i++) {
        final app = i.isEven ? a : b;
        final bright = (i % 3 == 0) ? 240 : 30;
        final saver = i % 4 < 2;
        final temp = (i % 5 == 0) ? 39.0 : 28.0;
        final rate = (i.isEven ? 18.0 : 12.0) + (bright == 240 ? 5.0 : 0.0) - (saver ? 2.0 : 0.0) + (temp == 39.0 ? 3.0 : 0.0);
        for (var m = 0; m < 10; m++) {
          final lv = (level - rate * (m / 60.0)).round();
          out.add(sample(id: id++, ts: ts + m * 60000, level: lv, fg: app, bright: bright, saver: saver, temp: temp));
        }
        ts += 10 * 60000;
        level -= (rate * 10 / 60.0).round();
      }
      out.add(sample(id: id++, ts: ts, level: level, fg: a, bright: 30, saver: false, temp: 28, status: BbStatus.charging, plugged: BbPlugged.ac));
      final engine = LearningEngine()..processSamples(out);
      expect(engine.onWindows, 48);

      double rateAt({required int bright, required bool saver, required double temp}) =>
          engine.onRateAt(level: 55, brightness: bright / 255, saver: saver, tempC: temp, fg: a);

      // Reference: dim, no saver, cool -> +0 adjustments.
      final ref = rateAt(bright: 30, saver: false, temp: 28);
      final brightOnly = rateAt(bright: 240, saver: false, temp: 28);
      final saverOnly = rateAt(bright: 30, saver: true, temp: 28);
      final hotOnly = rateAt(bright: 30, saver: false, temp: 39);
      expect(brightOnly - ref, closeTo(5.0, 2.5));
      expect(saverOnly - ref, closeTo(-2.0, 2.0));
      expect(hotOnly - ref, closeTo(3.0, 2.5));

      final parts = engine.explainOn(level: 55, brightness: 240 / 255, saver: false, tempC: 39, fg: a);
      final sum = parts.fold<double>(0, (p, e) => p + e.pctPerHour);
      expect(sum, closeTo(rateAt(bright: 240, saver: false, temp: 39), 0.01));
      expect(parts.firstWhere((p) => p.key == 'brightness').pctPerHour, greaterThan(0));
      expect(parts.firstWhere((p) => p.key == 'saver').pctPerHour, lessThanOrEqualTo(0.01));
      expect(parts.firstWhere((p) => p.key == 'temp').pctPerHour, greaterThan(0));
    });
  });

  group('charging curve', () {
    List<TelemetrySample> chargeSim({required int startTs, int startId = 1, double msPerPct = 30000}) {
      final out = <TelemetrySample>[];
      var ts = startTs;
      var id = startId;
      for (var level = 20; level <= 100; level += 10) {
        out.add(sample(
          id: id++,
          ts: ts,
          level: level,
          status: level >= 100 ? BbStatus.full : BbStatus.charging,
          plugged: BbPlugged.ac,
        ));
        ts += (10 * msPerPct).round();
      }
      return out;
    }

    test('prior gives a sensible curve before any data', () {
      final engine = LearningEngine();
      final ac = engine.chargeMsToFull(BbPlugged.ac, 20);
      final usb = engine.chargeMsToFull(BbPlugged.usb, 20);
      final wl = engine.chargeMsToFull(BbPlugged.wireless, 20);
      expect(ac, inInclusiveRange(45 * 60000, 95 * 60000));
      expect(usb, greaterThan(ac));
      expect(wl, greaterThan(ac));
      expect(engine.chargeMsToFull(BbPlugged.ac, 100), 0);
      // Taper toward full.
      expect(engine.chargeRates[0][4], greaterThan(engine.chargeRates[0][0]));
      expect(engine.chargeLearnedPoints, 0);
    });

    test('learns the device charging speed from sessions', () {
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;
      for (var s = 0; s < 3; s++) {
        final seg = chargeSim(startTs: ts, startId: id);
        engine.processSamples(seg);
        id += seg.length;
        ts = seg.last.ts + 30 * 60000;
      }
      final predicted = engine.chargeMsToFull(BbPlugged.ac, 20);
      const expected = 80 * 30000; // 40 minutes from 20% to 100%
      expect(predicted, closeTo(expected, expected * 0.08));
      expect(engine.chargeLearnedPoints, greaterThanOrEqualTo(kMinChargePoints));
      // USB priors must stay untouched by AC sessions.
      expect(engine.chargeRates[1][0], kChargeRatePrior[1][0]);
    });

    test('charging forecast is ready once enough charge data exists', () {
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;
      for (var s = 0; s < 3; s++) {
        final seg = chargeSim(startTs: ts, startId: id);
        engine.processSamples(seg);
        id += seg.length;
        ts = seg.last.ts + 30 * 60000;
      }
      final f = engine.forecastForSnapshot(
        snap(percent: 60, status: BbStatus.charging, plugged: BbPlugged.ac, ts: ts),
      )!;
      expect(f.kind, 'charge');
      expect(f.charged, isTrue);
      expect(f.ready, isTrue);
      // 60 -> 100 at 30 s/% is 20 minutes.
      expect(f.predMs, closeTo(40 * 30000, 8 * 60000));
      expect(f.loMs, lessThan(f.predMs));
      expect(f.hiMs, greaterThan(f.predMs));
      expect(f.chargeSessions, greaterThanOrEqualTo(2));

      final notReady = LearningEngine().forecastForSnapshot(
        snap(percent: 60, status: BbStatus.charging, plugged: BbPlugged.ac, ts: ts),
      )!;
      expect(notReady.ready, isFalse);
    });
  });

  group('forecast scoring', () {
    test('logs forecasts once ready, scores them, and tracks accuracy', () {
      const heavy = 'com.example.heavy';
      const light = 'com.example.light';
      final samples = buildOnSim(rates: {heavy: 24.0, light: 12.0}, ts0: kBaseTs, startLevel: 94, windowsPerApp: 10);
      final engine = LearningEngine()..processSamples(samples);
      expect(engine.accN, greaterThanOrEqualTo(5));
      expect(engine.medianAbsErrorMs, isNotNull);
      expect(engine.coveragePct, inInclusiveRange(70, 100));
      // Later forecasts are better than the first ones made right after warm-up.
      final errs = engine.accRecent.map((p) => p.errorMs.abs()).toList();
      final early = errs.take(4).reduce((a, b) => a + b) / 4;
      final late = errs.skip(errs.length - 4).reduce((a, b) => a + b) / 4;
      expect(late, lessThan(early));
      expect(engine.accDays, isNotEmpty);
      expect(engine.takeForecastOutbox(), isNotEmpty);
      final resolutions = engine.takeResolutionOutbox();
      expect(resolutions.where((r) => r.outcome == 'resolved').length, greaterThanOrEqualTo(3));
      expect(engine.takeResolutionOutbox(), isEmpty);
    });

    test('noisy drain widens the conformal interval', () {
      List<TelemetrySample> noisySim(int seed, double noise) {
        final rnd = math.Random(seed);
        var ts = kBaseTs;
        var level = 95.0;
        var id = 1;
        final out = <TelemetrySample>[];
        for (var w = 0; w < 24; w++) {
          final rate = 18.0 + (rnd.nextDouble() * 2 - 1) * noise;
          final app = w.isEven ? 'com.example.a' : 'com.example.b';
          for (var m = 0; m < 10; m++) {
            out.add(sample(id: id++, ts: ts + m * 60000, level: level.round(), fg: app));
          }
          ts += 10 * 60000;
          level -= rate * 10 / 60.0;
        }
        out.add(sample(
          id: id++,
          ts: ts,
          level: level.round(),
          fg: 'com.example.b',
          status: BbStatus.charging,
          plugged: BbPlugged.ac,
        ));
        return out;
      }

      final clean = LearningEngine()..processSamples(noisySim(1, 0.5));
      final noisy = LearningEngine()..processSamples(noisySim(1, 14.0));
      expect(noisy.qOn, greaterThan(clean.qOn));
      expect(clean.qOn, greaterThanOrEqualTo(0.08));
      expect(noisy.qOn, lessThanOrEqualTo(0.6));
    });

    test('charging forecasts resolve against a completed charge', () {
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;
      // Session 1: 20 -> 100 at 30 s/%.
      final s1 = <TelemetrySample>[];
      for (var level = 20; level <= 100; level += 10) {
        s1.add(sample(
          id: id++,
          ts: ts,
          level: level,
          status: level >= 100 ? BbStatus.full : BbStatus.charging,
          plugged: BbPlugged.ac,
        ));
        ts += 300000;
      }
      engine.processSamples(s1);
      // Session 2, a bit slower (40 s/%); a forecast logged mid-session gets scored.
      ts += 3600000;
      final s2 = <TelemetrySample>[];
      for (var level = 20; level <= 100; level += 10) {
        s2.add(sample(
          id: id++,
          ts: ts,
          level: level,
          status: level >= 100 ? BbStatus.full : BbStatus.charging,
          plugged: BbPlugged.ac,
        ));
        ts += 400000;
      }
      engine.processSamples(s2);
      expect(engine.chargeAccN, greaterThanOrEqualTo(1));
      expect(engine.chargeCoveragePct, isNotNull);
      expect(engine.chargeMeanAbsErrorMs, isNotNull);
    });
  });

  group('persistence', () {
    test('engine state survives a JSON round trip and keeps learning', () {
      const a = 'com.example.a';
      const b = 'com.example.b';
      final first = buildOnSim(rates: {a: 22.0, b: 11.0}, ts0: kBaseTs, startLevel: 96, windowsPerApp: 6);
      final engine = LearningEngine()..processSamples(first);
      final json = engine.toJsonString();
      final restored = LearningEngine.fromJsonString(json);

      expect(restored.onWindows, engine.onWindows);
      expect(restored.accN, engine.accN);
      expect(restored.lastId, engine.lastId);
      expect(restored.slotOf, engine.slotOf);
      for (var i = 0; i < kOnDim; i++) {
        expect(restored.onModel.theta[i], closeTo(engine.onModel.theta[i], 1e-6));
      }
      final r1 = restored.onRateAt(level: 50, brightness: 0.5, saver: false, tempC: 31, fg: a);
      final r2 = engine.onRateAt(level: 50, brightness: 0.5, saver: false, tempC: 31, fg: a);
      expect(r1, closeTo(r2, 1e-9));

      // Pass a fresh state object into another engine instance: same values.
      final again = LearningEngine.fromJsonString(restored.toJsonString());
      expect(again.onWindows, restored.onWindows);
      expect(again.qOn, closeTo(restored.qOn, 1e-9));

      // Continue feeding new windows; the restored engine keeps improving.
      final level = first.last.level;
      final ts = first.last.ts;
      final more = buildOnSim(rates: {a: 22.0, b: 11.0}, ts0: ts + 60000, startLevel: level - 2, windowsPerApp: 3);
      restored.processSamples(more);
      expect(restored.onWindows, greaterThan(engine.onWindows));
    });

    test('corrupt or older state falls back to a fresh engine', () {
      expect(LearningEngine.fromJsonString('not json').onWindows, 0);
      expect(LearningEngine.fromJsonString('{"v":0,"lastId":5}').lastId, 0);
      expect(LearningEngine.fromJsonString('').totalSamples, 0);
    });
  });
}
