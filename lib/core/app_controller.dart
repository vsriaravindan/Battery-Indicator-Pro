import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'format.dart';
import 'insights.dart';
import 'learning_engine.dart';
import 'models.dart';
import 'platform.dart';
import 'predictor.dart';
import 'telemetry.dart';

/// Single source of truth for the UI. It pulls the initial state from the
/// native monitor, follows battery broadcasts and re-derives forecasts,
/// charging sessions and status durations whenever the data changes.
class AppController extends ChangeNotifier {
  AppController({required this.bridge});

  final BatteryBridge bridge;

  bool ready = false;
  String? initError;

  BatterySnapshot snapshot = const BatterySnapshot.empty();
  AppSettings settings = AppSettings.defaults;
  List<LogEntry> logs = []; // newest first
  List<BatteryAlarm> alarms = [];
  List<ActiveAlarm> activeAlarms = [];
  AlarmEvent? alarmEvent;
  AppInfo appInfo = const AppInfo();

  bool notificationsEnabled = true;
  bool ignoringOptimizations = true;
  bool serviceRunning = false;

  List<ChargingSession> sessions = [];
  SessionSummary sessionSummary = SessionSummary.empty;
  Prediction? prediction;
  Prediction? classicPrediction;

  /// Which estimator produced [prediction]: `learned`, `classic` or `none`.
  String predictionSource = 'none';
  int statusSince = 0;

  // ------------------------------------------------------- learning engine
  LearningEngine engine = LearningEngine();
  LearningForecast? learnedForecast;
  bool usageAccess = false;
  LearningStats learningStats = const LearningStats();
  Map<String, String> appLabels = {};
  List<UsageSessionRow> usageSessions = [];
  List<ForecastRow> recentForecasts = [];
  bool _learningSyncing = false;
  bool _learningQueued = false;
  bool _clearingLearning = false;
  bool _engineDirty = false;
  String _lastEtaJson = '';

  StreamSubscription<BatterySnapshot>? _sub;
  bool _refreshing = false;
  bool _refreshQueued = false;
  int _dismissedEventTs = 0;
  bool _disposed = false;

  BatterySnapshot get lastReading => snapshot;

  Future<void> init() async {
    try {
      settings = AppSettings.fromJson(await bridge.getSettings());
      snapshot = await bridge.getSnapshot();
      logs = await bridge.getLogs();
      alarms = await bridge.getAlarms();
      appInfo = await bridge.getAppInfo();
      activeAlarms = await bridge.getActiveAlarms();
      await _loadSystemState();
      final ev = await bridge.getLastAlarmEvent();
      if (ev != null && ev.tsMs > _dismissedEventTs) alarmEvent = ev;
      try {
        engine = LearningEngine.fromJsonString(await bridge.readEngineState());
      } catch (_) {
        engine = LearningEngine();
      }
      await _syncLearning(initial: true, forceViews: true);
      _recompute();
      _pushEngineEta();
      _sub = bridge.snapshots.listen(_onSnapshot);
      ready = true;
      notifyListeners();
      if (!settings.notificationAsked) {
        unawaited(requestNotificationPermission());
      }
    } catch (e) {
      initError = e.toString();
      ready = true;
      notifyListeners();
    }
  }

  Future<void> _loadSystemState() async {
    notificationsEnabled = await bridge.notificationsEnabled();
    ignoringOptimizations = await bridge.isIgnoringBatteryOptimizations();
    serviceRunning = await bridge.isServiceRunning();
    usageAccess = await bridge.hasUsageAccess();
  }

  void _onSnapshot(BatterySnapshot next) {
    snapshot = next;
    _recompute();
    _pushEngineEta();
    notifyListeners();
    unawaited(_refreshFromNative());
    unawaited(_syncLearning());
  }

  Future<void> _refreshFromNative() async {
    if (_refreshing) {
      _refreshQueued = true;
      return;
    }
    _refreshing = true;
    try {
      final newLogs = await bridge.getLogs();
      final newAlarms = await bridge.getAlarms();
      final newActive = await bridge.getActiveAlarms();
      final ev = await bridge.getLastAlarmEvent();
      final running = await bridge.isServiceRunning();
      if (_disposed) return;
      logs = newLogs;
      alarms = newAlarms;
      activeAlarms = newActive;
      serviceRunning = running;
      if (ev != null && ev.tsMs > _dismissedEventTs) {
        alarmEvent = ev;
      }
      _recompute();
      notifyListeners();
    } catch (_) {
      // A transient channel hiccup should never take the dashboard down.
    } finally {
      _refreshing = false;
      if (_refreshQueued && !_disposed) {
        _refreshQueued = false;
        unawaited(_refreshFromNative());
      }
    }
  }

  void _recompute() {
    final now = snapshot.timestampMs;
    final ascending = logs.reversed.toList();
    sessions = deriveChargingSessions(ascending, current: snapshot, nowMs: now);
    sessionSummary = summarizeSessions(sessions);
    statusSince = statusSinceMs(logs, snapshot);
    if (statusSince <= 0) statusSince = now;
    classicPrediction = computePrediction(
      logsAscending: ascending,
      current: snapshot,
      mode: settings.predictionType,
      nowMs: now,
    );
    learnedForecast = engine.forecastForSnapshot(snapshot, nowMs: now > 0 ? now : null);
    final lf = learnedForecast;
    final charging = snapshot.charging && snapshot.pluggedIn;
    final onBattery = snapshot.status == BbStatus.discharging && snapshot.plugged == BbPlugged.unplugged;
    final usable = lf != null &&
        lf.ready &&
        lf.predMs > 0 &&
        (lf.kind == 'charge') == charging &&
        (charging || onBattery);
    if (usable) {
      prediction = Prediction(
        predictedAtMs: lf.ts + lf.predMs,
        remainingMs: math.max(0, lf.predMs),
        charged: lf.charged,
        nowMs: lf.ts,
      );
      predictionSource = 'learned';
    } else {
      prediction = classicPrediction;
      predictionSource = classicPrediction != null ? 'classic' : 'none';
    }
  }

  // ----------------------------------------------------------- learning

  /// Processes new telemetry in bounded pages and persists the engine state.
  Future<void> _syncLearning({bool initial = false, bool forceViews = false}) async {
    if (_clearingLearning) return;
    if (_learningSyncing) {
      _learningQueued = true;
      return;
    }
    _learningSyncing = true;
    var pages = 0;
    try {
      final now = snapshot.timestampMs > 0 ? snapshot.timestampMs : DateTime.now().millisecondsSinceEpoch;
      if (engine.lastId == 0) {
        final first = await bridge.getTelemetry(fromTs: now - 45 * 86400000, limit: 5000);
        if (first.isNotEmpty) {
          await _ingestPage(first);
          pages++;
          var cursor = first.last.id;
          while (pages < 60) {
            final next = await bridge.getTelemetry(sinceId: cursor, limit: 5000);
            if (next.isEmpty) break;
            await _ingestPage(next);
            pages++;
            cursor = next.last.id;
            if (next.length < 5000) break;
          }
        }
      } else {
        while (pages < 40) {
          final page = await bridge.getTelemetry(sinceId: engine.lastId, limit: 5000);
          if (page.isEmpty) break;
          await _ingestPage(page);
          pages++;
          if (page.length < 5000) break;
        }
      }
      await _flushEngineOutboxes();
      if (pages > 0 || initial || _engineDirty) {
        await bridge.writeEngineState(engine.toJsonString());
        _engineDirty = false;
      }
      if (pages > 0 || initial || forceViews) {
        await _reloadLearningViews(now: now);
      }
      if (!_disposed) {
        _recompute();
        _pushEngineEta();
        notifyListeners();
      }
    } catch (_) {
      // Learning must never take the dashboard down.
    } finally {
      _learningSyncing = false;
      if (_learningQueued && !_disposed) {
        _learningQueued = false;
        unawaited(_syncLearning());
      }
    }
  }

  Future<void> _ingestPage(List<TelemetrySample> page) async {
    engine.processSamples(page);
    _engineDirty = true;
    await _flushEngineOutboxes();
  }

  Future<void> _flushEngineOutboxes() async {
    final fc = engine.takeForecastOutbox();
    if (fc.isNotEmpty) {
      try {
        final ids = await bridge.saveForecasts(fc.map((e) => e.toDbJson()).toList());
        engine.bindForecastIds(fc, ids);
      } catch (_) {}
    }
    final resolutions = engine.takeResolutionOutbox();
    final updates = resolutions.where((r) => r.forecast.dbId > 0).map((r) => r.toDbJson()).toList();
    if (updates.isNotEmpty) {
      try {
        await bridge.resolveForecasts(updates);
      } catch (_) {}
    }
  }

  Future<void> _reloadLearningViews({required int now}) async {
    try {
      learningStats = await bridge.getLearningStats();
      appLabels = await bridge.getApps();
      usageSessions = await bridge.getUsageSessions(fromTs: now - 31 * 86400000, limit: 20000);
      recentForecasts = await bridge.getForecasts(limit: 120);
    } catch (_) {}
  }

  /// Shares the learned forecast with the native monitor so the ongoing
  /// notification and widgets use it while the UI is closed.
  void _pushEngineEta() {
    var json = '';
    final p = prediction;
    final lf = learnedForecast;
    if (predictionSource == 'learned' && p != null && lf != null && lf.ready) {
      json = jsonEncode({
        'ts': snapshot.timestampMs,
        'level': snapshot.percent,
        'status': snapshot.status,
        'plugged': snapshot.plugged,
        'atMs': p.predictedAtMs,
        'charged': p.charged,
      });
    }
    if (json == _lastEtaJson) return;
    _lastEtaJson = json;
    unawaited(bridge.setEngineEta(json).catchError((_) {}));
  }

  /// Pull-to-refresh of the Brain tab: re-reads permission, telemetry, usage.
  Future<void> refreshLearning() async {
    try {
      await _loadSystemState();
      await _syncLearning(forceViews: true);
    } catch (_) {}
  }

  /// Erases every recorded telemetry row, usage session, forecast and the
  /// trained model. Settings, history logs and alarms are untouched.
  Future<void> clearLearningData() async {
    _clearingLearning = true;
    try {
      // Let any in-flight sync finish before wiping, so it cannot resurrect
      // old telemetry or write a stale model afterwards.
      var guard = 0;
      while (_learningSyncing && guard < 100) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        guard++;
      }
      try {
        await bridge.clearLearningData();
      } catch (_) {}
      engine = LearningEngine();
      recentForecasts = [];
      _lastEtaJson = 'reset';
      try {
        await bridge.setEngineEta('');
      } catch (_) {}
      _engineDirty = false;
      _learningQueued = false;
      _clearingLearning = false;
      await _syncLearning(forceViews: true);
      if (!_disposed) {
        _recompute();
        notifyListeners();
      }
    } finally {
      _clearingLearning = false;
    }
  }

  Future<String> exportLearningCsv() async {
    try {
      return await bridge.exportLearningCsv();
    } catch (_) {
      return '';
    }
  }

  Future<void> openUsageAccessSettings() async {
    try {
      await bridge.openUsageAccessSettings();
    } catch (_) {}
  }

  /// Renames a learned charger profile (blank returns to the automatic name)
  /// and persists the engine state so the name survives restarts.
  Future<bool> renameCharger(int profileId, String name) async {
    final ok = engine.renameCharger(profileId, name);
    if (!ok) return false;
    try {
      await bridge.writeEngineState(engine.toJsonString());
    } catch (_) {}
    _recompute();
    if (!_disposed) notifyListeners();
    return true;
  }

  /// Pull-to-refresh / app-resume refresh.
  Future<void> refreshAll() async {
    try {
      snapshot = await bridge.getSnapshot();
      logs = await bridge.getLogs();
      alarms = await bridge.getAlarms();
      activeAlarms = await bridge.getActiveAlarms();
      final ev = await bridge.getLastAlarmEvent();
      if (ev != null && ev.tsMs > _dismissedEventTs) alarmEvent = ev;
      await _loadSystemState();
      await _syncLearning(forceViews: true);
      _recompute();
      _pushEngineEta();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> refreshSystemState() async {
    try {
      await _loadSystemState();
      notifyListeners();
    } catch (_) {}
  }

  // -------------------------------------------------------------- settings

  Future<void> updateSettings(AppSettings Function(AppSettings current) change) async {
    final next = change(settings);
    settings = next;
    _recompute();
    notifyListeners();
    try {
      final saved = await bridge.saveSettings(next.toJson());
      settings = AppSettings.fromJson(saved);
      if (!settings.monitorEnabled) {
        serviceRunning = false;
        activeAlarms = [];
      } else {
        serviceRunning = await bridge.isServiceRunning();
      }
      _recompute();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> requestNotificationPermission() async {
    try {
      final granted = await bridge.ensureNotificationPermission();
      notificationsEnabled = granted && await bridge.notificationsEnabled();
      final next = settings.copyWith(notificationAsked: true);
      settings = next;
      await bridge.saveSettings(next.toJson());
      notifyListeners();
    } catch (_) {}
  }

  // ---------------------------------------------------------------- alarms

  Future<int> addAlarm(BatteryAlarm alarm) async {
    final id = await bridge.saveAlarm(alarm);
    alarms = await bridge.getAlarms();
    notifyListeners();
    return id;
  }

  Future<void> updateAlarm(BatteryAlarm alarm) async {
    await bridge.saveAlarm(alarm);
    alarms = await bridge.getAlarms();
    notifyListeners();
  }

  Future<void> setAlarmEnabled(BatteryAlarm alarm, bool enabled) async {
    await bridge.saveAlarm(alarm.copyWith(enabled: enabled));
    alarms = await bridge.getAlarms();
    notifyListeners();
  }

  Future<void> removeAlarm(int id) async {
    await bridge.deleteAlarm(id);
    alarms = await bridge.getAlarms();
    activeAlarms = await bridge.getActiveAlarms();
    notifyListeners();
  }

  Future<void> testAlarm({
    required String style,
    required String sound,
    required bool vibrate,
    String title = 'Test alarm',
    String text = 'This is how a BatteryBot alert looks and sounds.',
  }) async {
    await bridge.testAlarm(style: style, sound: sound, vibrate: vibrate, title: title, text: text);
    activeAlarms = await bridge.getActiveAlarms();
    final ev = await bridge.getLastAlarmEvent();
    if (ev != null) {
      alarmEvent = ev;
      _dismissedEventTs = 0;
    }
    notifyListeners();
  }

  Future<void> stopRinging() async {
    await bridge.stopAllAlarms();
    activeAlarms = await bridge.getActiveAlarms();
    notifyListeners();
  }

  Future<void> stopAlarm(int id) async {
    await bridge.stopAlarm(id);
    activeAlarms = await bridge.getActiveAlarms();
    notifyListeners();
  }

  void dismissAlarmEvent() {
    if (alarmEvent != null) _dismissedEventTs = alarmEvent!.tsMs;
    alarmEvent = null;
    unawaited(bridge.clearLastAlarmEvent());
    notifyListeners();
  }

  // --------------------------------------------------------------- history

  Future<void> clearHistory() async {
    await bridge.clearLogs();
    logs = [];
    activeAlarms = await bridge.getActiveAlarms();
    _recompute();
    notifyListeners();
  }

  String buildCsv() => csvForLogs(logs);

  Future<String?> exportCsv() async {
    if (logs.isEmpty) return null;
    final now = DateTime.now();
    final name = 'batterybot-history-${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}.csv';
    return bridge.shareFile(
      fileName: name,
      content: buildCsv(),
      mime: 'text/csv',
      subject: 'BatteryBot Pro history',
    );
  }

  // ---------------------------------------------------------------- backup

  String buildBackup() => backupJsonFor(settings, alarms);

  Future<String> backupSettings() async {
    final now = DateTime.now();
    final name = 'batterybot-backup-${now.year}${two(now.month)}${two(now.day)}.json';
    return bridge.shareFile(
      fileName: name,
      content: buildBackup(),
      mime: 'application/json',
      subject: 'BatteryBot Pro backup',
    );
  }

  /// Replaces the current settings and alarms with a backup. Returns how many
  /// alarms were restored. Throws [FormatException] for invalid input.
  Future<int> restoreBackup(String raw) async {
    final restored = parseBackup(raw);
    settings = restored.settings;
    await bridge.saveSettings(settings.toJson());
    for (final a in [...alarms]) {
      await bridge.deleteAlarm(a.id);
    }
    for (final a in restored.alarms) {
      await bridge.saveAlarm(a.copyWith(id: 0));
    }
    snapshot = await bridge.getSnapshot();
    logs = await bridge.getLogs();
    alarms = await bridge.getAlarms();
    activeAlarms = await bridge.getActiveAlarms();
    await _loadSystemState();
    _recompute();
    notifyListeners();
    return restored.alarms.length;
  }

  // ------------------------------------------------------------- platform

  Future<bool> requestPinWidget(String which) async {
    try {
      return await bridge.requestPinWidget(which);
    } catch (_) {
      return false;
    }
  }

  Future<void> stopMonitoring() async {
    await updateSettings((s) => s.copyWith(monitorEnabled: false));
  }

  Future<void> startMonitoring() async {
    await updateSettings((s) => s.copyWith(monitorEnabled: true));
  }

  @override
  void dispose() {
    _disposed = true;
    _sub?.cancel();
    super.dispose();
  }
}
