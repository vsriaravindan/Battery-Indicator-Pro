import 'package:batterybot_pro/core/app_controller.dart';
import 'package:batterybot_pro/core/fake_bridge.dart';
import 'package:batterybot_pro/core/models.dart';
import 'package:batterybot_pro/core/telemetry.dart';
import 'package:batterybot_pro/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:batterybot_pro/ui/battery_gauge.dart';
import 'package:batterybot_pro/ui/charger_dialogs.dart';
import 'package:batterybot_pro/ui/theme.dart';
import 'sim_support.dart';

const heavy = 'com.example.heavy';
const light = 'com.example.light';

Future<void> _loadFonts() async {
  final sora = FontLoader('Sora');
  for (final f in ['Sora-400', 'Sora-500', 'Sora-600', 'Sora-700', 'Sora-800']) {
    sora.addFont(rootBundle.load('assets/fonts/$f.ttf'));
  }
  await sora.load();
  final manrope = FontLoader('Manrope');
  for (final f in ['Manrope-400', 'Manrope-500', 'Manrope-600', 'Manrope-700', 'Manrope-800']) {
    manrope.addFont(rootBundle.load('assets/fonts/$f.ttf'));
  }
  await manrope.load();
}

Future<void> usePhoneView(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.625;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> settle(WidgetTester tester, {int ms = 450}) async {
  await tester.pump();
  await tester.pump(Duration(milliseconds: ms));
  await tester.pump(const Duration(milliseconds: 180));
}

Future<AppController> pumpApp(WidgetTester tester, FakeBatteryBridge bridge) async {
  final controller = AppController(bridge: bridge);
  await tester.pumpWidget(BatteryBotApp(controller: controller));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump(const Duration(milliseconds: 900));
  await tester.pump(const Duration(milliseconds: 300));
  return controller;
}

Future<void> scrollTo(WidgetTester tester, Finder finder, {double delta = 300}) async {
  await tester.scrollUntilVisible(finder, delta, scrollable: find.byType(Scrollable).first);
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> scrollTop(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 1600), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 200));
  }
}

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
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _loadFonts();
  });

  testWidgets('brain tab shows learned forecast, breakdown, apps, accuracy and data', (tester) async {
    await usePhoneView(tester);
    final bridge = seededBridge();
    final controller = await pumpApp(tester, bridge);
    expect(controller.predictionSource, 'learned');

    await tester.tap(find.byKey(const Key('nav_brain')));
    await settle(tester, ms: 700);

    // Hero: learned ETA, range, basis and confidence.
    expect(find.byKey(const Key('brain_hero')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('brain_eta'))).data, contains('left'));
    expect(tester.widget<Text>(find.byKey(const Key('brain_range'))).data, contains('Likely'));
    expect(tester.widget<Text>(find.byKey(const Key('brain_range'))).data, contains('80% range'));
    expect(tester.widget<Text>(find.byKey(const Key('brain_basis'))).data, contains('Light Reader'));
    expect(tester.widget<Text>(find.byKey(const Key('brain_basis'))).data, contains('Screen on'));
    expect(find.byKey(const Key('brain_confidence')), findsOneWidget);
    expect(find.byKey(const Key('usage_access_card')), findsNothing);
    expect(find.byKey(const Key('brain_idle')), findsNothing);

    // Why card: additive rows and total.
    await scrollTo(tester, find.byKey(const Key('brain_why_card')));
    expect(find.byKey(const Key('brain_why_total')), findsOneWidget);
    expect(find.text('Active app'), findsOneWidget);
    expect(find.text('Screen-on baseline'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('brain_why_total'))).data, endsWith('%/h'));

    // Apps card: real labels, usage and learned impacts.
    await scrollTo(tester, find.byKey(const Key('brain_apps_card')));
    await scrollTo(tester, find.byKey(const Key('app_row_$light')));
    expect(find.byKey(const Key('app_row_$heavy')), findsOneWidget);
    expect(find.text('Heavy Game'), findsOneWidget);
    expect(find.text('Light Reader'), findsOneWidget);
    expect(find.textContaining('this week'), findsNWidgets(2));
    expect(find.text('Learning'), findsNothing);
    // Heavy Game costs more than Light Reader.
    expect(find.textContaining('vs avg'), findsNWidgets(2));

    // Accuracy card.
    await scrollTo(tester, find.byKey(const Key('brain_accuracy_card')));
    expect(find.byKey(const Key('acc_median')), findsOneWidget);
    expect(find.byKey(const Key('acc_coverage')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('acc_count'))).data, '${controller.engine.accN}');
    expect(controller.engine.accN, greaterThanOrEqualTo(5));
    expect(tester.widget<Text>(find.byKey(const Key('acc_coverage'))).data, endsWith('%'));
    expect(find.textContaining('How it works'), findsOneWidget);

    // Charging card: fallback curves for each plug.
    await scrollTo(tester, find.byKey(const Key('brain_charging_card')));
    expect(find.text('AC charger'), findsOneWidget);
    expect(find.text('USB'), findsOneWidget);
    expect(find.text('Wireless'), findsOneWidget);
    expect(find.text('Default'), findsNWidgets(3));

    // Data card: forever retention note and controls.
    await scrollTo(tester, find.byKey(const Key('brain_data_card')));
    expect(find.textContaining('kept until you clear it'), findsOneWidget);
    expect(find.byKey(const Key('brain_export')), findsOneWidget);
    expect(find.byKey(const Key('brain_clear')), findsOneWidget);
    expect(find.textContaining('${bridge.telemetry.length} samples'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('usage access card prompts, opens settings and disappears once granted', (tester) async {
    await usePhoneView(tester);
    final bridge = seededBridge(usageAccess: false);
    final controller = await pumpApp(tester, bridge);
    await tester.tap(find.byKey(const Key('nav_brain')));
    await settle(tester, ms: 700);

    expect(find.byKey(const Key('usage_access_card')), findsOneWidget);
    expect(find.byKey(const Key('allow_usage_access')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('allow_usage_access')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('allow_usage_access')));
    await settle(tester);
    expect(bridge.calls, contains('openUsageAccessSettings'));

    await scrollTo(tester, find.byKey(const Key('brain_apps_card')));
    expect(find.textContaining('need usage access'), findsOneWidget);

    // Coming back from Settings after granting access.
    bridge.usageAccess = true;
    bridge.seedApps({heavy: 'Heavy Game'});
    await controller.refreshLearning();
    await settle(tester, ms: 600);
    await scrollTop(tester);
    expect(controller.usageAccess, isTrue);
    expect(find.byKey(const Key('usage_access_card')), findsNothing);
    await scrollTo(tester, find.byKey(const Key('app_row_$heavy')));
    expect(find.text('Heavy Game'), findsOneWidget);
    expect(find.textContaining('need usage access'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dashboard shows the learned forecast and opens the brain tab', (tester) async {
    await usePhoneView(tester);
    final bridge = seededBridge();
    final controller = await pumpApp(tester, bridge);
    expect(controller.predictionSource, 'learned');

    expect(find.byKey(const Key('forecast_source')), findsOneWidget);
    expect(find.text('LEARNED'), findsOneWidget);
    await scrollTo(tester, find.byKey(const Key('forecast_card')));
    expect(tester.widget<Text>(find.byKey(const Key('forecast_title'))).data, contains('Lasts until about'));
    expect(tester.widget<Text>(find.byKey(const Key('forecast_subtitle'))).data, contains('80% range'));
    expect(tester.widget<Text>(find.byKey(const Key('hero_eta'))).data, contains('left'));

    await tester.tap(find.byKey(const Key('forecast_card')));
    await settle(tester, ms: 700);
    expect(find.text('Battery brain'), findsOneWidget);
    expect(find.byKey(const Key('brain_hero')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  const fastBands = [30000.0, 30000.0, 32000.0, 35000.0, 60000.0];

  FakeBatteryBridge chargingBridge({int currentMa = 5000, int voltageMv = 4400}) {
    final sim = buildChargeSim(
      bands: fastBands,
      startTs: kBaseTs,
      startLevel: 20,
      endLevel: 62,
      step: 6,
      currentMa: currentMa,
      voltageMv: voltageMv,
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

  testWidgets('charging dashboard shows watts, speed tier, charger card and tier-coloured gauge', (tester) async {
    await usePhoneView(tester);
    final bridge = chargingBridge();
    final controller = await pumpApp(tester, bridge);
    expect(controller.predictionSource, 'learned');

    expect(find.byKey(const Key('charger_card')), findsOneWidget);
    await scrollTo(tester, find.byKey(const Key('charger_card')));
    expect(tester.widget<Text>(find.byKey(const Key('charger_name'))).data, contains('Fast charger'));
    expect(tester.widget<Text>(find.byKey(const Key('charger_subtitle'))).data, contains('22 W into battery'));
    expect(tester.widget<Text>(find.byKey(const Key('charger_subtitle'))).data, contains('%/min'));
    expect(tester.widget<Text>(find.byKey(const Key('charger_progress'))).data, contains('+42%'));
    expect(find.byKey(const Key('charger_tier')), findsOneWidget);
    expect(find.text('Fast'), findsOneWidget);
    expect(find.byKey(const Key('name_charger_button')), findsOneWidget);

    // The gauge follows the measured tier: fast = mint->lime, 2.1 s pulse.
    final gauge = tester.widget<BatteryGauge>(find.byType(BatteryGauge));
    expect(gauge.charging, isTrue);
    expect(gauge.pulseMs, 2100);
    final ctx = tester.element(find.byType(BatteryGauge));
    final palette = ctx.palette;
    expect(gauge.startColor, palette.mint);
    expect(gauge.endColor, palette.accent);

    // Tier style table (pure colours + pulse per tier).
    expect(chargerGaugeStyle(palette, 'standard').start, palette.sky);
    expect(chargerGaugeStyle(palette, 'standard').pulseMs, 2600);
    expect(chargerGaugeStyle(palette, 'fast').pulseMs, 2100);
    expect(chargerGaugeStyle(palette, 'super').start, palette.accent);
    expect(chargerGaugeStyle(palette, 'super').pulseMs, 1500);
    expect(chargerGaugeStyle(palette, 'ultra').end, palette.coral);
    expect(chargerGaugeStyle(palette, 'ultra').pulseMs, 1000);
    expect(chargerTierColors(palette, 'ultra').fg, palette.coral);

    // Rename the charger from the dashboard card.
    await tester.tap(find.byKey(const Key('name_charger_button')));
    await settle(tester);
    expect(find.text('Name this charger'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('charger_name_field')), 'My 67W Realme');
    await tester.tap(find.byKey(const Key('charger_name_save')));
    await settle(tester, ms: 600);
    expect(controller.engine.profiles.first.name, 'My 67W Realme');
    expect(bridge.engineState, contains('My 67W Realme'));
    expect(tester.widget<Text>(find.byKey(const Key('charger_name'))).data, 'My 67W Realme');
    expect(find.byKey(const Key('name_charger_button')), findsNothing);
    expect(find.textContaining('Charger saved as'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a standard-speed charger gets standard tier styling', (tester) async {
    await usePhoneView(tester);
    final bridge = chargingBridge(currentMa: 500, voltageMv: 4000);
    final controller = await pumpApp(tester, bridge);
    expect(controller.learnedForecast!.charge!.tier, 'standard');
    expect(controller.learnedForecast!.charge!.watts, closeTo(2.0, 0.2));
    await scrollTo(tester, find.byKey(const Key('charger_card')));
    expect(find.text('Standard'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('charger_name'))).data, contains('Standard charger'));
    expect(tester.widget<BatteryGauge>(find.byType(BatteryGauge)).pulseMs, 2600);
    expect(tester.takeException(), isNull);
  });

  testWidgets('brain charging card shows the live session, learned charger and rename flow', (tester) async {
    await usePhoneView(tester);
    final bridge = chargingBridge();
    final controller = await pumpApp(tester, bridge);
    await tester.tap(find.byKey(const Key('nav_brain')));
    await settle(tester, ms: 700);

    await scrollTo(tester, find.byKey(const Key('brain_charging_card')));
    expect(find.byKey(const Key('charge_live')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('charge_live_watts'))).data, contains('22 W'));
    expect(tester.widget<Text>(find.byKey(const Key('charge_live_name'))).data, contains('Fast charger'));
    expect(tester.widget<Text>(find.byKey(const Key('charge_live_detail'))).data, contains('to full'));
    expect(find.text('Fast'), findsWidgets);
    expect(find.textContaining('This session +42%'), findsOneWidget);

    // Saved charger row with learned times and a Name action.
    await scrollTo(tester, find.byKey(const Key('charger_row_1')));
    expect(find.byKey(const Key('charger_row_1')), findsOneWidget);
    expect(find.textContaining('typical ~22 W'), findsOneWidget);
    expect(find.textContaining('to 50%'), findsWidgets);
    expect(find.byKey(const Key('rename_charger_1')), findsOneWidget);
    expect(find.text('NOW'), findsWidgets);

    await tester.ensureVisible(find.byKey(const Key('rename_charger_1')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('rename_charger_1')));
    await settle(tester);
    await tester.enterText(find.byKey(const Key('charger_name_field')), 'Office 18W');
    await tester.tap(find.byKey(const Key('charger_name_save')));
    await settle(tester, ms: 600);

    expect(controller.engine.profiles.first.name, 'Office 18W');
    expect(find.text('Office 18W'), findsWidgets);
    expect(tester.widget<Text>(find.byKey(const Key('charge_live_name'))).data, 'Office 18W');
    expect(find.text('Name this charger'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings: brain section, export and clear learning data, forever retention', (tester) async {
    await usePhoneView(tester);
    final bridge = seededBridge();
    final controller = await pumpApp(tester, bridge);
    expect(controller.settings.maxLogAgeDays, 0, reason: 'log retention defaults to forever');

    await tester.tap(find.byKey(const Key('nav_settings')));
    await settle(tester, ms: 600);

    await scrollTo(tester, find.byKey(const Key('row_log_age')));
    expect(find.text('Forever'), findsWidgets);

    await scrollTo(tester, find.byKey(const Key('row_usage_access')));
    expect(find.text('App usage access'), findsOneWidget);
    expect(find.byKey(const Key('row_learning_data')), findsOneWidget);
    expect(find.textContaining('kept until you clear it'), findsOneWidget);

    await scrollTo(tester, find.byKey(const Key('export_learning')));
    await tester.ensureVisible(find.byKey(const Key('export_learning')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('export_learning')));
    await settle(tester, ms: 600);
    expect(bridge.sharedFiles['batterybot-brain.csv'], isNotNull);
    expect(bridge.sharedFiles['batterybot-brain.csv'], contains('foreground_app'));

    await scrollTo(tester, find.byKey(const Key('clear_learning')));
    await tester.ensureVisible(find.byKey(const Key('clear_learning')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('clear_learning')));
    await settle(tester);
    expect(find.text('Clear learning data?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm_clear_learning_settings')));
    await settle(tester, ms: 700);

    expect(controller.engine.onWindows, 0);
    expect(controller.engine.totalSamples, 0);
    expect(bridge.telemetry, isEmpty);
    expect(controller.learningStats.telemetry, 0);
    expect(find.textContaining('0 samples'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
