import 'dart:convert';
import 'dart:ui' as ui;

import 'package:batterybot_pro/core/app_controller.dart';
import 'package:batterybot_pro/core/models.dart';
import 'package:batterybot_pro/core/platform.dart';
import 'package:batterybot_pro/ui/battery_gauge.dart';
import 'package:batterybot_pro/main.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

/// On-device end-to-end flow driving the real app + native monitor on an
/// Android emulator. Battery changes and screenshot pulls are performed by
/// scripts/e2e_watcher.sh on the host, triggered by `E2E:` logcat markers.
/// Synthetic unplugged telemetry for the Brain screenshots: 20 ten-minute
/// windows alternating Chrome (24%/h) and Maps (12%/h), closed by a charging
/// boundary sample. Timestamps end one minute before the current snapshot.
List<Map<String, dynamic>> seededTelemetry({required int endTs, int startLevel = 94}) {
  const chrome = 'com.android.chrome';
  const maps = 'com.google.android.apps.maps';
  const rates = {chrome: 24.0, maps: 12.0};
  final apps = rates.keys.toList();
  const windowsPerApp = 10;
  final totalMin = windowsPerApp * apps.length * 10;
  var ts = endTs - totalMin * 60000;
  var level = startLevel;
  // Discharge rows use status 4 (NOT_CHARGING) with plugged 0, the way
  // ColorOS/Oplus phones report an unplugged battery; the engine must still
  // learn from them.
  Map<String, dynamic> row(int ts, int level, {String? fg, int status = 4, int plugged = 0}) => {
        'ts': ts,
        'level': level,
        'status': status,
        'plugged': plugged,
        'temp': 31.5,
        'voltage': 3950,
        'current': null,
        'charge': null,
        'screen': true,
        'fg': fg,
        'saver': false,
        'brightness': 128,
        'net': 'wifi',
        'doze': false,
        'boot': 4711,
      };
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < windowsPerApp * apps.length; i++) {
    final app = apps[i % apps.length];
    final r = rates[app]!;
    for (var m = 0; m < 10; m++) {
      out.add(row(ts + m * 60000, (level - r * (m / 60.0)).round(), fg: app));
    }
    ts += 600000;
    level -= (r * 10 / 60.0).round();
  }
  out.add(row(ts, level, fg: apps.last, status: 2, plugged: 1));
  return out;
}

/// Synthetic charging telemetry for the charger-profile flow: two complete
/// fast-charger sessions (20% -> 100%, 5000 mA at 4400 mV = 22 W) that let the
/// profile learn its taper, then an in-progress 30% -> 60% session ending one
/// minute before the snapshot. Fast bands: 30 s/% up to 80%, 60 s/% at the top.
List<Map<String, dynamic>> seededChargeTelemetry({required int endTs}) {
  const bands = [30000.0, 30000.0, 32000.0, 35000.0, 60000.0];
  final out = <Map<String, dynamic>>[];
  int bandFor(int level) => (level ~/ 20).clamp(0, 4);
  Map<String, dynamic> row(int ts, int level,
          {int status = 2, int plugged = 1, String? fg, int? current = 5000, int voltage = 4400}) =>
      {
        'ts': ts,
        'level': level,
        'status': status,
        'plugged': plugged,
        'temp': 32.0,
        'voltage': voltage,
        'current': current,
        'charge': null,
        'screen': true,
        'fg': fg,
        'saver': false,
        'brightness': 128,
        'net': 'wifi',
        'doze': false,
        'boot': 4720,
      };
  int session(int startTs, int startLevel, int endLevel, {required bool close}) {
    var ts = startTs;
    var level = startLevel;
    out.add(row(ts, level));
    while (level < endLevel) {
      final next = level + 5 > endLevel ? endLevel : level + 5;
      var dt = 0.0;
      for (var p = level; p < next; p++) {
        dt += bands[bandFor(p)];
      }
      ts += dt.round();
      level = next;
      final full = close && level >= 100;
      out.add(row(ts, level, status: full ? 5 : 2));
    }
    if (close) {
      ts += 60000;
      out.add(row(ts, level, status: 3, plugged: 0, fg: 'com.google.android.apps.maps', current: null));
    }
    return ts;
  }

  final s1End = session(endTs - 160 * 60000, 20, 100, close: true);
  final s2End = session(s1End + 25 * 60000, 20, 100, close: true);
  final activeStart = endTs - 940000; // 30% -> 60% takes 940 s on these bands
  if (activeStart <= s2End) {
    throw StateError('seeded charge sessions overlap');
  }
  session(activeStart, 30, 60, close: false);
  return out;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('batterybot/native');
  final shotKey = GlobalKey();

  Future<T> bounded<T>(Future<T> future, String what, {int seconds = 45}) {
    return future.timeout(
      Duration(seconds: seconds),
      onTimeout: () => throw TestFailure('timed out after ${seconds}s waiting for $what'),
    );
  }

  testWidgets('BatteryBot Pro end-to-end flow', (tester) async {
    final bridge = NativeBatteryBridge();
    final controller = AppController(bridge: bridge);

    Future<void> mark(String message) async {
      try {
        await native.invokeMethod('log', jsonEncode({'message': message}));
      } catch (_) {
        // ignore: avoid_print
        print(message);
      }
    }

    Future<void> pumpFor(Duration duration) async {
      final sw = Stopwatch()..start();
      while (sw.elapsed < duration) {
        await bounded(tester.pump(const Duration(milliseconds: 120)), 'frame', seconds: 20);
      }
    }

    Future<void> waitUntil(bool Function() cond, String what, {int seconds = 35}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (DateTime.now().isBefore(end)) {
        await bounded(tester.pump(const Duration(milliseconds: 200)), 'wait $what', seconds: 20);
        if (cond()) return;
      }
      fail('timed out waiting for $what');
    }

    Future<void> shot(String name) async {
      await pumpFor(const Duration(milliseconds: 350));
      try {
        final boundary = shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final dpr = MediaQuery.devicePixelRatioOf(shotKey.currentContext!);
        final image = await boundary.toImage(pixelRatio: dpr);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        await native.invokeMethod('saveE2eShot', jsonEncode({
          'name': name,
          'png': base64Encode(data!.buffer.asUint8List()),
        }));
        await mark('E2E:SHOT:$name');
        // ignore: avoid_print
        print('BBOT_SHOT:$name');
      } catch (e) {
        // ignore: avoid_print
        print('BBOT_SHOT_FAILED:$name:$e');
      }
      // Give the host watcher time to pull the frame before the UI moves on.
      await pumpFor(const Duration(milliseconds: 1200));
    }

    Future<void> setBattery({
      required int level,
      required int status,
      required int plugged,
      int tempTenths = 330,
      int voltageMv = 4000,
    }) async {
      final plugName = plugged == 0
          ? 'unplug'
          : plugged == 1
              ? 'ac'
              : plugged == 2
                  ? 'usb'
                  : 'wireless';
      final spec = 'level=$level,status=$status,plugged=$plugName,temp=$tempTenths,voltage=$voltageMv';
      await mark('E2E:BATTERY:$spec');
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (DateTime.now().isBefore(end)) {
        await bounded(tester.pump(const Duration(milliseconds: 220)), 'battery set', seconds: 20);
        final s = controller.snapshot;
        if (s.percent == level && s.status == status && s.plugged == plugged) {
          await pumpFor(const Duration(milliseconds: 350));
          return;
        }
      }
      final s = controller.snapshot;
      fail('battery did not reach $spec (now ${s.percent}/${s.status}/${s.plugged})');
    }

    Future<void> scrollTop() async {
      for (var i = 0; i < 3; i++) {
        await bounded(
          tester.drag(find.byType(Scrollable).first, const Offset(0, 1600)),
          'scroll top',
          seconds: 20,
        );
        await pumpFor(const Duration(milliseconds: 250));
      }
    }

    Future<void> tapKey(String key, {bool ensure = true}) async {
      final f = find.byKey(Key(key));
      if (ensure) {
        await bounded(tester.ensureVisible(f), 'ensure $key', seconds: 20);
        await pumpFor(const Duration(milliseconds: 200));
      }
      await bounded(tester.tap(f), 'tap $key', seconds: 20);
      await pumpFor(const Duration(milliseconds: 550));
    }

    // Settings written first: no permission dialog should interrupt the flow.
    await bridge.saveSettings({...AppSettings.defaults.toJson(), 'notificationAsked': true});

    await tester.pumpWidget(RepaintBoundary(key: shotKey, child: BatteryBotApp(controller: controller)));
    await waitUntil(() => controller.ready, 'controller ready');
    await waitUntil(
      () => controller.snapshot.present && controller.snapshot.percent > 0,
      'initial battery reading',
    );
    // Permissions: the host watcher grants POST_NOTIFICATIONS while the app runs.
    await controller.refreshSystemState();
    if (!controller.notificationsEnabled) {
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(end) && !controller.notificationsEnabled) {
        await pumpFor(const Duration(milliseconds: 900));
        await controller.refreshSystemState();
      }
    }
    final enabled = await native.invokeMethod('notificationsEnabled');
    await mark('E2E:NOTIFS_ENABLED:$enabled');

    // ------------------------------------------------------------ dashboard
    await setBattery(level: 76, status: 2, plugged: 1, tempTenths: 315, voltageMv: 4180);
    await pumpFor(const Duration(milliseconds: 800));
    expect(find.byKey(const Key('hero_percent')), findsOneWidget);
    expect(find.text('Charging'), findsWidgets);
    await shot('01_dashboard_charging');

    await bounded(
      tester.scrollUntilVisible(
        find.byKey(const Key('tile_charge')),
        260,
        scrollable: find.byType(Scrollable).first,
      ),
      'scroll to vitals',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 400));
    expect(find.text('Li-ion'), findsOneWidget);
    await shot('02_dashboard_vitals');
    await scrollTop();

    // -------------------------------------------- battery walk + charge session
    // Unplug at 46% (amber gauge).
    await setBattery(level: 46, status: 3, plugged: 0, tempTenths: 360, voltageMv: 3920);
    await pumpFor(const Duration(milliseconds: 900));
    expect(find.text('Discharging'), findsWidgets);
    await shot('03_dashboard_unplugged');

    // Plug in at 46% and climb one point every ~12 s, giving the log and the
    // estimator a real charging session lasting more than a minute.
    await setBattery(level: 46, status: 2, plugged: 1, tempTenths: 352, voltageMv: 4000);
    for (var level = 47; level <= 51; level++) {
      await pumpFor(const Duration(milliseconds: 12000));
      await setBattery(level: level, status: 2, plugged: 1, tempTenths: 352, voltageMv: 4040);
    }
    await pumpFor(const Duration(milliseconds: 900));
    await scrollTop();
    expect(tester.widget<Text>(find.byKey(const Key('hero_percent'))).data, '51');
    await shot('04_dashboard_charging_forecast');

    // Unplug: closes the charging session (46% -> 51%).
    await setBattery(level: 51, status: 3, plugged: 0, tempTenths: 344, voltageMv: 4020);
    await pumpFor(const Duration(milliseconds: 800));

    // -------------------------------------------------------------- history
    await tapKey('nav_history');
    await pumpFor(const Duration(milliseconds: 1000));
    expect(find.byKey(const Key('history_chart_card')), findsOneWidget);
    expect(find.text('CHARGING SESSIONS'), findsOneWidget);
    expect(find.text('46% → 51%'), findsOneWidget);
    await shot('05_history');
    await controller.refreshAll();
    await pumpFor(const Duration(milliseconds: 500));

    // --------------------------------------------------------------- alarms
    await tapKey('nav_alarms');
    await pumpFor(const Duration(milliseconds: 700));
    expect(find.text('QUICK ADD'), findsOneWidget);
    await shot('06_alarms_empty');

    await tapKey('preset_low');
    await pumpFor(const Duration(milliseconds: 700));
    expect(controller.alarms, hasLength(1));
    expect(controller.alarms.single.type, AlarmType.chargeDrops);
    expect(find.text('Charge drops below 20%'), findsOneWidget);
    await shot('07_alarms_preset_added');

    // Open the editor and switch the alarm to a looping alarm, then save.
    final alarmId = controller.alarms.single.id;
    await tapKey('alarm_card_$alarmId');
    await pumpFor(const Duration(milliseconds: 900));
    expect(find.text('Edit alarm'), findsOneWidget);
    await shot('08_alarm_editor');
    await tapKey('style_alarm');
    await pumpFor(const Duration(milliseconds: 400));
    await shot('09_alarm_editor_looping');
    await tapKey('save_alarm_button', ensure: false);
    await pumpFor(const Duration(milliseconds: 900));
    await waitUntil(
      () => controller.alarms.length == 1 && controller.alarms.single.style == 'alarm',
      'alarm saved with looping style',
    );

    // Drop below the threshold: the native monitor fires the looping alarm.
    await setBattery(level: 18, status: 3, plugged: 0, tempTenths: 368, voltageMv: 3750);
    await waitUntil(() => controller.activeAlarms.isNotEmpty, 'looping alarm ringing', seconds: 25);
    await pumpFor(const Duration(milliseconds: 700));
    expect(find.byKey(const Key('active_alarm_banner')), findsOneWidget);
    expect(find.text('Alarm ringing'), findsOneWidget);
    await mark('E2E:DUMP:notifications:ringing');
    await shot('10_alarm_ringing');

    await tapKey('stop_alarm_button');
    await pumpFor(const Duration(milliseconds: 700));
    await waitUntil(() => controller.activeAlarms.isEmpty, 'alarm stopped');
    await mark('E2E:DUMP:notifications:stopped');
    // Dismiss the lingering "just fired" notice if it is shown.
    final dismiss = find.byKey(const Key('dismiss_alarm_button'));
    if (dismiss.evaluate().isNotEmpty) {
      await tester.tap(dismiss);
      await pumpFor(const Duration(milliseconds: 500));
    }

    // ------------------------------------------------------------- settings
    await tapKey('nav_settings');
    await pumpFor(const Duration(milliseconds: 900));
    expect(find.byKey(const Key('notification_preview')), findsOneWidget);
    await shot('11_settings_light');

    await tapKey('theme_dark');
    await pumpFor(const Duration(milliseconds: 700));
    expect(controller.settings.themeMode, 'dark');
    await shot('12_settings_dark');

    await bounded(
      tester.scrollUntilVisible(
        find.byKey(const Key('row_top_line')),
        240,
        scrollable: find.byType(Scrollable).first,
      ),
      'scroll to top line',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 300));
    await tapKey('row_top_line', ensure: false);
    await pumpFor(const Duration(milliseconds: 500));
    await shot('13_top_line_sheet');
    await tapKey('top_statusDuration', ensure: false);
    await pumpFor(const Duration(milliseconds: 600));
    expect(controller.settings.topLine, 'statusDuration');

    await tapKey('nav_now');
    await pumpFor(const Duration(milliseconds: 900));
    await scrollTop();
    expect(find.byKey(const Key('hero_percent')), findsOneWidget);
    await shot('14_dashboard_dark');

    await tapKey('nav_history');
    await pumpFor(const Duration(milliseconds: 900));
    await shot('15_history_dark');

    // ------------------------------------------------ battery brain (learned)
    await tapKey('nav_brain');
    await pumpFor(const Duration(milliseconds: 700));
    // Start from a clean learning slate so the seeded sessions are the only
    // telemetry the engine sees, then verify the real native storage feeds it.
    await controller.clearLearningData();
    await pumpFor(const Duration(milliseconds: 400));
    final nowMs = controller.snapshot.timestampMs;
    final seeded = seededTelemetry(endTs: nowMs - 60000);
    final imported = await native.invokeMethod('importLearningData', jsonEncode({
      'replace': true,
      'telemetry': seeded,
      'usage': [
        {'pkg': 'com.android.chrome', 'start': nowMs - 1500000, 'end': nowMs - 1200000},
        {'pkg': 'com.android.chrome', 'start': nowMs - 1100000, 'end': nowMs - 700000},
        {'pkg': 'com.google.android.apps.maps', 'start': nowMs - 2600000, 'end': nowMs - 2100000},
      ],
      'apps': [
        {'pkg': 'com.android.chrome', 'label': 'Chrome'},
        {'pkg': 'com.google.android.apps.maps', 'label': 'Maps'},
      ],
    }));
    await mark('E2E:IMPORT:$imported');
    await controller.refreshLearning();
    await pumpFor(const Duration(milliseconds: 900));
    await waitUntil(
      () => controller.engine.onWindows == 60 && (controller.learnedForecast?.ready ?? false),
      'brain ready after import',
      seconds: 30,
    );
    // The host watcher grants usage access while the app runs; pick it up so
    // the app list renders instead of the permission prompt.
    await controller.refreshSystemState();
    await pumpFor(const Duration(milliseconds: 500));
    // Pull the database + engine state while the app is still installed.
    await mark('E2E:DUMP:brain');
    await pumpFor(const Duration(milliseconds: 1600));
    final usageOk = controller.usageAccess;
    final brainSource = controller.predictionSource;
    await mark('E2E:BRAIN:usage=$usageOk source=$brainSource windows=${controller.engine.onWindows} acc=${controller.engine.accN}');
    expect(controller.predictionSource, 'learned');
    expect(controller.learnedForecast!.ready, isTrue);
    expect(tester.widget<Text>(find.byKey(const Key('brain_eta'))).data, contains('left'));
    await shot('16_brain_top');

    await bounded(
      tester.scrollUntilVisible(find.byKey(const Key('brain_accuracy_card')), 260,
          scrollable: find.byType(Scrollable).first),
      'scroll to brain accuracy',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 400));
    await shot('17_brain_why_accuracy');

    await bounded(
      tester.scrollUntilVisible(find.byKey(const Key('brain_charging_card')), 260,
          scrollable: find.byType(Scrollable).first),
      'scroll to brain charging',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 400));
    await shot('18_brain_charging');

    await bounded(
      tester.scrollUntilVisible(find.byKey(const Key('brain_data_card')), 260,
          scrollable: find.byType(Scrollable).first),
      'scroll to brain data',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 400));
    await shot('19_brain_data');

    // ------------------------------------- charging: charger profile + time to full
    await setBattery(level: 60, status: 2, plugged: 1, tempTenths: 330, voltageMv: 4300);
    await pumpFor(const Duration(milliseconds: 900));
    await controller.clearLearningData();
    await pumpFor(const Duration(milliseconds: 400));
    final chargeNow = controller.snapshot.timestampMs;
    final seededCharge = seededChargeTelemetry(endTs: chargeNow - 60000);
    final importedCharge = await native.invokeMethod('importLearningData', jsonEncode({
      'replace': true,
      'telemetry': seededCharge,
    }));
    await mark('E2E:IMPORT_CHARGE:$importedCharge');
    await controller.refreshLearning();
    await pumpFor(const Duration(milliseconds: 900));
    await waitUntil(
      () =>
          controller.learnedForecast?.kind == 'charge' &&
          (controller.learnedForecast?.ready ?? false) &&
          (controller.learnedForecast?.charge?.matched ?? false),
      'learned charging forecast',
      seconds: 30,
    );
    final chargeInfo = controller.learnedForecast!.charge!;
    final chargeSource = controller.predictionSource;
    final chargeEta = controller.learnedForecast!.predMs;
    await mark('E2E:CHARGE:source=$chargeSource tier=${chargeInfo.tier} '
        'watts=${(chargeInfo.watts ?? 0).toStringAsFixed(1)} etaMin=${(chargeEta / 60000).toStringAsFixed(1)} '
        'profile=${chargeInfo.profileName ?? ''}');
    expect(chargeSource, 'learned');
    expect(chargeInfo.tier, 'fast');
    expect(chargeInfo.watts, closeTo(22.0, 1.5));
    expect(chargeInfo.matched, isTrue);
    expect(chargeInfo.profileName, contains('Fast charger'));
    expect(chargeEta, inInclusiveRange(20 * 60000, 48 * 60000));
    await mark('E2E:DUMP:braincharge');
    await pumpFor(const Duration(milliseconds: 1600));

    await scrollTop();
    await pumpFor(const Duration(milliseconds: 500));
    expect(tester.widget<Text>(find.byKey(const Key('brain_eta'))).data, contains('Full in'));
    expect(tester.widget<Text>(find.byKey(const Key('brain_basis'))).data, contains('Fast charger'));
    expect(tester.widget<Text>(find.byKey(const Key('brain_basis'))).data, contains('22 W'));
    await shot('20_brain_charge_top');

    await bounded(
      tester.scrollUntilVisible(find.byKey(const Key('brain_charging_card')), 260,
          scrollable: find.byType(Scrollable).first),
      'scroll to brain charging',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('charge_live')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('charge_live_watts'))).data, contains('22 W'));
    expect(find.byKey(Key('charger_row_${chargeInfo.profileId}')), findsOneWidget);
    await shot('21_brain_charge_live');

    await tapKey('nav_now');
    await pumpFor(const Duration(milliseconds: 900));
    await scrollTop();
    await pumpFor(const Duration(milliseconds: 400));
    expect(tester.widget<BatteryGauge>(find.byType(BatteryGauge)).pulseMs, 2100);
    await bounded(
      tester.scrollUntilVisible(find.byKey(const Key('charger_card')), 260,
          scrollable: find.byType(Scrollable).first),
      'scroll to dashboard charger card',
      seconds: 25,
    );
    await pumpFor(const Duration(milliseconds: 500));
    expect(tester.widget<Text>(find.byKey(const Key('charger_name'))).data, contains('Fast charger'));
    expect(tester.widget<Text>(find.byKey(const Key('charger_subtitle'))).data, contains('22 W into battery'));
    expect(find.text('Fast'), findsOneWidget);
    await shot('22_dashboard_charger');

    await mark('E2E:DONE');
    // ignore: avoid_print
    print('BBOT_E2E_OK alarms=${controller.alarms.length} logs=${controller.logs.length} '
        'brain_windows=${controller.engine.onWindows} acc=${controller.engine.accN} usage=$usageOk '
        'charger=${chargeInfo.profileName} tier=${chargeInfo.tier} '
        'watts=${(chargeInfo.watts ?? 0).toStringAsFixed(1)} etaMin=${(chargeEta / 60000).toStringAsFixed(1)}');
  }, timeout: const Timeout(Duration(minutes: 14)));
}
