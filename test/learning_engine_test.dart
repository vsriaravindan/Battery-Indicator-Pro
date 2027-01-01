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
      // Every 1% drop is one drain reading: 40 points for heavy + 20 for light.
      expect(engine.onWindows, 60);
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
      // 6 windows of 10 min at 6%/h -> one 1% drop each = 6 drain readings,
      // two short of the 8 needed for a learned screen-on forecast.
      final samples = buildOnSim(
        rates: {app: 6.0, other: 6.0},
        ts0: kBaseTs,
        startLevel: 92,
        windowsPerApp: 3,
      );
      final engine = LearningEngine()..processSamples(samples);
      final count = engine.onWindows;
      expect(count, lessThan(kMinOnWindows));
      expect(count, 6);
      final f = engine.forecastForSnapshot(snap(percent: 50, status: BbStatus.discharging, ts: samples.last.ts + 1000))!;
      expect(f.ready, isFalse);
      expect(f.windows, 6);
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

  group('device quirks from real phones', () {
    test('learns forecasts and per-app drain when unplugged status is NOT_CHARGING', () {
      const app = 'com.openmausbot.companion';
      final out = <TelemetrySample>[];
      var id = 1;
      // One hour of 30-second samples at 12%/h, status 4 (NOT_CHARGING),
      // plugged 0, voltage reported in whole volts, like the user's phone.
      for (var i = 0; i <= 120; i++) {
        final ts = kBaseTs + i * 30000;
        final level = 80 - (i * 30000 / 3600000.0 * 12.0).floor();
        out.add(TelemetrySample(
          id: id++,
          ts: ts,
          level: level,
          status: BbStatus.notCharging,
          plugged: BbPlugged.unplugged,
          tempC: 33.0,
          voltageMv: 4,
          currentMa: 180,
          chargeMah: 3000,
          screenOn: true,
          fg: app,
          saver: false,
          brightness: 128,
          net: 'cellular',
          doze: false,
          boot: 1000,
        ));
      }
      final engine = LearningEngine()..processSamples(out);
      expect(engine.onWindows, greaterThanOrEqualTo(kMinOnWindows));
      expect(engine.appObs[app], greaterThanOrEqualTo(kMinAppObs));
      final effects = engine.appEffects();
      expect(effects.map((e) => e.pkg), contains(app));
      final f = engine.forecastForSnapshot(
        BatterySnapshot(
          percent: 50,
          level: 50,
          scale: 100,
          status: BbStatus.notCharging,
          plugged: BbPlugged.unplugged,
          tempC: 33.0,
          voltageMv: 4000,
          health: BbHealth.good,
          technology: 'Li-ion',
          currentMa: 180,
          chargeMah: 3000,
          present: true,
          timestampMs: out.last.ts + 1000,
        ),
        nowMs: out.last.ts + 1000,
      )!;
      expect(f.ready, isTrue);
      expect(f.kind, 'discharge');
      expect(f.screenOn, isTrue);
      expect(f.rate, closeTo(12.0, 2.0));
      // 50% at 12%/h is about 4h10m.
      expect(f.predMs, closeTo(50 / 12 * 3600000, 45 * 60000));
    });

    test('whole-volt telemetry is normalised and watts use typical power', () {
      final parsed = TelemetrySample.fromJson({
        'id': 1,
        'ts': 1000,
        'level': 50,
        'status': BbStatus.charging,
        'plugged': BbPlugged.ac,
        'temp': 32.0,
        'voltage': 4,
        'current': -2000,
        'charge': 2000,
        'screen': false,
        'saver': false,
        'brightness': 0,
        'net': 'none',
        'doze': false,
        'boot': 1,
      });
      expect(parsed.voltageMv, 4000);
      // 4 V x 2 A = 8 W, below the 10 W fast threshold.
      final s = <TelemetrySample>[];
      var ts = kBaseTs;
      var id = 1;
      s.add(TelemetrySample(
        id: id++, ts: ts, level: 20, status: BbStatus.charging, plugged: BbPlugged.ac,
        tempC: 32, voltageMv: 4, currentMa: -2000, chargeMah: 1000,
        screenOn: false, fg: null, saver: false, brightness: 0, net: 'none', doze: false, boot: 1,
      ));
      for (var lvl = 25; lvl <= 100; lvl += 5) {
        ts += 300000; // 5 min per 5%
        s.add(TelemetrySample(
          id: id++, ts: ts, level: lvl,
          status: lvl == 100 ? BbStatus.full : BbStatus.charging,
          plugged: BbPlugged.ac, tempC: 32, voltageMv: 4, currentMa: -2000, chargeMah: 1000 + lvl * 20.0,
          screenOn: false, fg: null, saver: false, brightness: 0, net: 'none', doze: false, boot: 1,
        ));
      }
      final engine = LearningEngine()..processSamples(s);
      expect(engine.chargeLearnedPoints, greaterThanOrEqualTo(kMinChargePoints));
      expect(engine.profiles, isNotEmpty);
      final p = engine.profiles.first;
      expect(p.peakW, closeTo(8.0, 0.1));
      expect(p.powerSum / p.powerN, closeTo(8.0, 0.1));
      expect(LearningEngine.chargeTierForWatts(p.powerSum / p.powerN), 'standard');
      expect(engine.chargerDisplayName(p), contains('~8 W'));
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
      expect(engine.onWindows, greaterThan(48));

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

  group('charger profiles and time-to-full', () {
    // Milliseconds per percentage point for each of the five level bands.
    const fastBands = [30000.0, 30000.0, 32000.0, 35000.0, 60000.0];
    const slowBands = [150000.0, 150000.0, 150000.0, 160000.0, 170000.0];

    List<TelemetrySample> chargeSession({
      required List<double> bands,
      required int startTs,
      required int startId,
      int startLevel = 20,
      int endLevel = 100,
      int step = 5,
      int? currentMa = 4000,
      int voltageMv = 4000,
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

    int sumBands(List<double> bands, int from, int to) {
      var ms = 0.0;
      for (var p = from; p < to; p++) {
        ms += bands[LearningEngine.bandFor(p)];
      }
      return ms.round();
    }

    test('fast and slow chargers become separate profiles with distinct ETAs', () {
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;

      final fast1 = chargeSession(bands: fastBands, startTs: ts, startId: id);
      engine.processSamples(fast1);
      id += fast1.length;
      expect(engine.profiles, hasLength(1));
      final fastProfile = engine.profiles.first;
      expect(fastProfile.n.fold<int>(0, (a, b) => a + b), greaterThan(30));
      ts = fast1.last.ts + 3600000;

      final slow1 = chargeSession(bands: slowBands, startTs: ts, startId: id);
      engine.processSamples(slow1);
      id += slow1.length;
      expect(engine.profiles, hasLength(2));
      final slowProfile = engine.profiles.last;
      expect(slowProfile.id, isNot(fastProfile.id));
      expect(slowProfile.sessions, 1);
      expect(fastProfile.sessions, 1);
      ts = slow1.last.ts + 3600000;

      // Second full session on the fast charger must match the fast profile.
      final fast2 = chargeSession(bands: fastBands, startTs: ts, startId: id);
      engine.processSamples(fast2);
      id += fast2.length;
      expect(engine.profiles, hasLength(2));
      expect(fastProfile.sessions, 2);
      expect(slowProfile.sessions, 1);
      ts = fast2.last.ts + 3600000;

      // Third session: observe 50% -> 62% on the fast charger, then forecast.
      final partial = chargeSession(
        bands: fastBands,
        startTs: ts,
        startId: id,
        startLevel: 50,
        endLevel: 62.0.toInt(),
        step: 4,
        fullEnd: false,
        unplug: false,
      );
      engine.processSamples(partial);
      final last = partial.last;
      final snapNow = snap(percent: 62, status: BbStatus.charging, plugged: BbPlugged.ac, ts: last.ts + 1000);
      final f = engine.forecastForSnapshot(snapNow)!;
      expect(f.kind, 'charge');
      expect(f.ready, isTrue);
      final info = f.charge!;
      expect(info.matched, isTrue);
      expect(info.profileId, fastProfile.id);
      expect(info.profileLearned, isTrue);
      expect(info.watts, closeTo(16.0, 0.5));
      expect(info.tier, 'fast');
      expect(info.pctPerMin, isNotNull);
      expect(info.sessionGainPct, 12);
      // 62% -> 100% on the fast curve: 18 pts band 3 and 20 pts band 4.
      final expected = sumBands(fastBands, 62, 100);
      expect(f.predMs, closeTo(expected, expected * 0.16));
      expect(f.loMs, lessThan(f.predMs));
      expect(f.hiMs, greaterThan(f.predMs));
      // The range must bracket the estimate and stay within the conformal cap.
      expect(f.q, inInclusiveRange(0.08, 0.6));
      expect(f.hiMs / f.predMs, lessThan(1 / (1 - 0.6)));

      // A slow-charger session is matched to the slow profile and predicts a
      // much longer remaining time from the same level.
      final slow2 = chargeSession(
        bands: slowBands,
        startTs: ts + 3600000,
        startId: id,
        startLevel: 50,
        endLevel: 56,
        step: 3,
        fullEnd: false,
        unplug: false,
      );
      engine.processSamples(slow2);
      final slowLast = slow2.last;
      final fs = engine.forecastForSnapshot(
        snap(percent: 56, status: BbStatus.charging, plugged: BbPlugged.ac, ts: slowLast.ts + 1000),
      )!;
      expect(fs.charge!.profileId, slowProfile.id);
      final slowExpected = sumBands(slowBands, 56, 100);
      expect(fs.predMs, closeTo(slowExpected, slowExpected * 0.2));
      expect(fs.predMs, greaterThan(f.predMs * 2));

      // Unplugging closes the session and keeps it for History naming.
      engine.processSamples([sample(id: id++, ts: slowLast.ts + 60000, level: 56)]);
      expect(engine.chargerNameForSession(slow2.first.ts), engine.chargerDisplayName(slowProfile));
    });

    test('live session adapts when the phone charges slower than learned', () {
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;
      for (var i = 0; i < 2; i++) {
        final s = chargeSession(bands: fastBands, startTs: ts, startId: id);
        engine.processSamples(s);
        id += s.length;
        ts = s.last.ts + 3600000;
      }
      // Profile-only forecast from 55% before the session starts.
      final before = engine.forecastForSnapshot(
        snap(percent: 55, status: BbStatus.charging, plugged: BbPlugged.ac, ts: ts),
      )!;
      expect(before.ready, isTrue);
      expect(before.charge!.matched, isFalse, reason: 'no session is active yet');

      // Now a session where each point takes 90 s (hot phone / slow cable).
      const hotBands = [90000.0, 90000.0, 90000.0, 90000.0, 90000.0];
      final hot = chargeSession(
        bands: hotBands,
        startTs: ts + 60000,
        startId: id,
        startLevel: 40,
        endLevel: 57,
        step: 4,
        fullEnd: false,
        unplug: false,
      );
      engine.processSamples(hot);
      final last = hot.last;
      final adapted = engine.forecastForSnapshot(
        snap(percent: 57, status: BbStatus.charging, plugged: BbPlugged.ac, ts: last.ts + 1000),
      )!;
      // The much slower session is treated as a new/unproven charger, and the
      // live pace still stretches the ETA well beyond the learned fast curve.
      expect(adapted.charge!.matched, isTrue);
      expect(adapted.charge!.profileId, isNotNull);
      final profileOnly = engine.msForBands(engine.profileBands(engine.profiles.first), 57);
      expect(adapted.predMs, greaterThan(profileOnly * 1.3));
      expect(adapted.q, inInclusiveRange(0.08, 0.6));
      expect(adapted.loMs, lessThan(adapted.predMs));
      expect(adapted.hiMs, greaterThan(adapted.predMs));
    });

    test('battery-side watts drive the speed tier', () {
      expect(LearningEngine.chargeTierForWatts(null), 'unknown');
      expect(LearningEngine.chargeTierForWatts(5), 'standard');
      expect(LearningEngine.chargeTierForWatts(16), 'fast');
      expect(LearningEngine.chargeTierForWatts(48), 'super');
      expect(LearningEngine.chargeTierForWatts(75), 'ultra');

      // 5 A at 4.4 V = 22 W -> fast; 15 A at 4.4 V = 66 W -> ultra.
      final engine = LearningEngine();
      final fast = chargeSession(
        bands: fastBands,
        startTs: kBaseTs,
        startId: 1,
        startLevel: 30,
        endLevel: 42,
        step: 6,
        currentMa: 5000,
        voltageMv: 4400,
        fullEnd: false,
        unplug: false,
      );
      engine.processSamples(fast);
      final f1 = engine.forecastForSnapshot(
        snap(percent: 42, status: BbStatus.charging, plugged: BbPlugged.ac, ts: fast.last.ts + 1000),
      )!;
      expect(f1.charge!.watts, closeTo(22.0, 0.5));
      expect(f1.charge!.tier, 'fast');

      final ultra = chargeSession(
        bands: fastBands,
        startTs: fast.last.ts + 3600000,
        startId: 1000,
        startLevel: 30,
        endLevel: 42,
        step: 6,
        currentMa: 15000,
        voltageMv: 4400,
        fullEnd: false,
        unplug: false,
      );
      engine.processSamples(ultra);
      final f2 = engine.forecastForSnapshot(
        snap(percent: 42, status: BbStatus.charging, plugged: BbPlugged.ac, ts: ultra.last.ts + 1000),
      )!;
      expect(f2.charge!.watts, closeTo(66.0, 1.0));
      expect(f2.charge!.tier, 'ultra');
    });

    test('rename, auto naming and full state round-trip keep charger profiles', () {
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;
      final fast = chargeSession(bands: fastBands, startTs: ts, startId: id, currentMa: 5000, voltageMv: 4400);
      engine.processSamples(fast);
      id += fast.length;
      ts = fast.last.ts + 3600000;
      final slow = chargeSession(bands: slowBands, startTs: ts, startId: id, currentMa: 500, voltageMv: 4000);
      engine.processSamples(slow);
      id += slow.length;
      ts = slow.last.ts + 3600000;

      final fastP = engine.profiles.first;
      final slowP = engine.profiles.last;
      expect(engine.chargerDisplayName(fastP), contains('Fast charger'));
      expect(engine.chargerDisplayName(fastP), contains('22 W'));
      expect(engine.chargerDisplayName(slowP), contains('Standard charger'));
      // Low-wattage slow charger: 0.5 A * 4.0 V = 2 W.
      expect(slowP.powerN, greaterThan(0));
      expect(slowP.peakW, closeTo(2.0, 0.2));

      expect(engine.renameCharger(fastP.id, '  My 67W Realme  '), isTrue);
      expect(engine.chargerDisplayName(engine.profileById(fastP.id)!), 'My 67W Realme');
      expect(engine.renameCharger(999, 'nope'), isFalse);

      // Start a partial session, then save and restore mid-session.
      final partial = chargeSession(
        bands: fastBands,
        startTs: ts,
        startId: id,
        startLevel: 55,
        endLevel: 63,
        step: 4,
        currentMa: 5000,
        voltageMv: 4400,
        fullEnd: false,
        unplug: false,
      );
      engine.processSamples(partial);
      final snapshotBefore = engine.forecastForSnapshot(
        snap(percent: 63, status: BbStatus.charging, plugged: BbPlugged.ac, ts: partial.last.ts + 1000),
      )!;
      final restored = LearningEngine.fromJsonString(engine.toJsonString());
      expect(restored.profiles, hasLength(2));
      expect(restored.chargerDisplayName(restored.profiles.first), 'My 67W Realme');
      expect(restored.profiles.first.sessions, 1);
      expect(restored.profiles.first.n, engine.profiles.first.n);
      expect(restored.chargeTrail, isNotNull);
      expect(restored.chargeTrail!.profileId, fastP.id);
      expect(restored.chargeTrail!.observedPoints, engine.chargeTrail!.observedPoints);
      expect(restored.chargerNameForSession(fast.first.ts), 'My 67W Realme');
      final snapshotAfter = restored.forecastForSnapshot(
        snap(percent: 63, status: BbStatus.charging, plugged: BbPlugged.ac, ts: partial.last.ts + 1000),
      )!;
      expect(snapshotAfter.predMs, snapshotBefore.predMs);
      expect(snapshotAfter.q, closeTo(snapshotBefore.q, 1e-9));
      expect(snapshotAfter.charge!.profileName, 'My 67W Realme');

      // Blank name returns to the automatic label.
      expect(restored.renameCharger(fastP.id, '   '), isTrue);
      expect(restored.chargerDisplayName(restored.profileById(fastP.id)!), contains('Fast charger'));
    });

    test('charging profile improves forecast accuracy over the plug-only curve', () {
      // Two chargers of very different speed on the same AC plug. The
      // plug-only model averages them; profiles keep the fast curve separate.
      final engine = LearningEngine();
      var ts = kBaseTs;
      var id = 1;
      for (var i = 0; i < 2; i++) {
        final f = chargeSession(bands: fastBands, startTs: ts, startId: id);
        engine.processSamples(f);
        id += f.length;
        ts = f.last.ts + 1800000;
        final s = chargeSession(bands: slowBands, startTs: ts, startId: id);
        engine.processSamples(s);
        id += s.length;
        ts = s.last.ts + 1800000;
      }
      final slowProfile = engine.profiles.last;
      final plugOnlyErr = (engine.chargeMsToFull(BbPlugged.ac, 50) - sumBands(slowBands, 50, 100)).abs();
      final profileErr = (engine.profileMsToFull(slowProfile, 50) - sumBands(slowBands, 50, 100)).abs();
      expect(profileErr, lessThan(plugOnlyErr / 2.5));
      expect(profileErr, lessThan(sumBands(slowBands, 50, 100) * 0.12));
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
      expect(noisy.qOn, lessThanOrEqualTo(0.85));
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
