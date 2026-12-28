import 'dart:async';
import 'dart:convert';

import 'models.dart';
import 'platform.dart';
import 'telemetry.dart';

/// In-memory bridge used by unit, widget and controller tests. It mimics the
/// native monitor closely enough to exercise every app flow without Android.
class FakeBatteryBridge implements BatteryBridge {
  FakeBatteryBridge({
    BatterySnapshot? snapshot,
    Map<String, dynamic>? settings,
    List<LogEntry>? logs,
    List<BatteryAlarm>? alarms,
  })  : _snapshot = snapshot ?? sampleSnapshot(),
        _settings = {...AppSettings.defaults.toJson(), ...?settings} {
    if (logs != null) _logs.addAll(logs);
    if (alarms != null) _alarms.addAll(alarms);
  }

  BatterySnapshot _snapshot;
  Map<String, dynamic> _settings;
  final List<LogEntry> _logs = [];
  final List<BatteryAlarm> _alarms = [];
  final List<ActiveAlarm> activeAlarms = [];
  AlarmEvent? lastEvent;
  final List<String> calls = [];
  final List<String> writtenFiles = [];
  final Map<String, String> sharedFiles = {};
  final List<String> logLines = [];
  bool notificationsGranted = true;
  bool ignoringOptimizations = true;
  bool monitorRunning = true;
  bool pinWidgetSupported = true;
  int _nextId = 1;
  int _nextLogId = 1;
  int _nextTelemetryId = 1;
  int _nextUsageId = 1;
  int _nextForecastId = 1;
  bool usageAccess = false;
  String engineState = '';
  String? lastEngineEta;
  int engineEtaCalls = 0;
  int stateWrites = 0;
  final List<TelemetrySample> telemetry = [];
  final List<UsageSessionRow> usageSessions = [];
  final Map<String, String> apps = {};
  final List<ForecastRow> forecasts = [];
  int clockMs = 1800000000000;
  final StreamController<BatterySnapshot> _controller =
      StreamController<BatterySnapshot>.broadcast();

  static BatterySnapshot sampleSnapshot({
    int percent = 76,
    int status = BbStatus.charging,
    int plugged = BbPlugged.ac,
    double tempC = 32.5,
    int voltageMv = 4180,
    int health = BbHealth.good,
    String technology = 'Li-ion',
    int? currentMa = 1240,
    int? chargeMah = 3420,
    int? timestampMs,
  }) {
    return BatterySnapshot(
      percent: percent,
      level: percent,
      scale: 100,
      status: status,
      plugged: plugged,
      tempC: tempC,
      voltageMv: voltageMv,
      health: health,
      technology: technology,
      currentMa: currentMa,
      chargeMah: chargeMah,
      present: true,
      timestampMs: timestampMs ?? 1800000000000,
    );
  }

  static LogEntry logEntry({
    required int id,
    required int tsMs,
    required int level,
    int status = BbStatus.discharging,
    int plugged = BbPlugged.unplugged,
    double tempC = 31.0,
    int voltageMv = 4050,
    int? currentMa,
    int health = BbHealth.good,
  }) {
    return LogEntry(
      id: id,
      tsMs: tsMs,
      level: level,
      status: status,
      plugged: plugged,
      tempC: tempC,
      voltageMv: voltageMv,
      currentMa: currentMa,
      health: health,
    );
  }

  @override
  Stream<BatterySnapshot> get snapshots => _controller.stream;

  /// Simulates a system battery broadcast. By default it also writes a log row
  /// when the level, status or plug changed, mirroring the native monitor.
  void emitSnapshot(BatterySnapshot snapshot, {bool log = true}) {
    final previous = _logs.isEmpty ? null : _logs.first;
    _snapshot = snapshot;
    if (log &&
        (previous == null ||
            previous.level != snapshot.percent ||
            previous.status != snapshot.status ||
            previous.plugged != snapshot.plugged)) {
      _logs.insert(
        0,
        LogEntry(
          id: _nextLogId++,
          tsMs: snapshot.timestampMs,
          level: snapshot.percent,
          status: snapshot.status,
          plugged: snapshot.plugged,
          tempC: snapshot.tempC,
          voltageMv: snapshot.voltageMv,
          currentMa: snapshot.currentMa,
          health: snapshot.health,
        ),
      );
    }
    _controller.add(snapshot);
  }

  void seedLogs(List<LogEntry> logs) {
    _logs
      ..clear()
      ..addAll(logs);
    for (final l in logs) {
      if (l.id >= _nextLogId) _nextLogId = l.id + 1;
    }
  }

  void seedAlarms(List<BatteryAlarm> alarms) {
    _alarms
      ..clear()
      ..addAll(alarms);
    for (final a in alarms) {
      if (a.id >= _nextId) _nextId = a.id + 1;
    }
  }

  void triggerAlarmEvent(AlarmEvent event, {List<ActiveAlarm>? active}) {
    lastEvent = event;
    if (active != null) {
      activeAlarms
        ..clear()
        ..addAll(active);
    }
  }

  @override
  Future<BatterySnapshot> getSnapshot() async {
    calls.add('getSnapshot');
    return _snapshot;
  }

  @override
  Future<Map<String, dynamic>> getSettings() async {
    calls.add('getSettings');
    return Map<String, dynamic>.from(_settings);
  }

  @override
  Future<Map<String, dynamic>> saveSettings(Map<String, dynamic> settings) async {
    calls.add('saveSettings');
    _settings = {...AppSettings.defaults.toJson(), ...settings};
    monitorRunning = _settings['monitorEnabled'] == true;
    return Map<String, dynamic>.from(_settings);
  }

  @override
  Future<List<LogEntry>> getLogs({int limit = 3000}) async {
    calls.add('getLogs');
    final sorted = [..._logs]..sort((a, b) => b.tsMs.compareTo(a.tsMs));
    return sorted.take(limit).toList();
  }

  @override
  Future<void> clearLogs() async {
    calls.add('clearLogs');
    _logs.clear();
  }

  @override
  Future<List<BatteryAlarm>> getAlarms() async {
    calls.add('getAlarms');
    return List<BatteryAlarm>.from(_alarms);
  }

  @override
  Future<int> saveAlarm(BatteryAlarm alarm) async {
    calls.add('saveAlarm');
    var saved = alarm;
    if (alarm.createdAtMs == 0) {
      saved = saved.copyWith(createdAtMs: DateTime.now().millisecondsSinceEpoch);
    }
    if (saved.id == 0) {
      saved = saved.copyWith(id: _nextId++);
      _alarms.add(saved);
    } else {
      final idx = _alarms.indexWhere((a) => a.id == saved.id);
      if (idx >= 0) {
        _alarms[idx] = saved;
      } else {
        _alarms.add(saved);
      }
    }
    return saved.id;
  }

  @override
  Future<void> deleteAlarm(int id) async {
    calls.add('deleteAlarm:$id');
    _alarms.removeWhere((a) => a.id == id);
    activeAlarms.removeWhere((a) => a.alarmId == id);
  }

  @override
  Future<List<ActiveAlarm>> getActiveAlarms() async {
    return List<ActiveAlarm>.from(activeAlarms);
  }

  @override
  Future<AlarmEvent?> getLastAlarmEvent() async {
    return lastEvent;
  }

  @override
  Future<void> clearLastAlarmEvent() async {
    lastEvent = null;
  }

  @override
  Future<void> testAlarm({
    required String style,
    required String sound,
    required bool vibrate,
    String title = 'Test alarm',
    String text = 'This is how a BatteryBot alert looks and sounds.',
  }) async {
    calls.add('testAlarm:$style:$sound:${vibrate ? 'vib' : 'quiet'}');
    if (style == 'alarm') {
      activeAlarms.add(ActiveAlarm(
        alarmId: 0,
        title: title,
        text: text,
        startedAtMs: DateTime.now().millisecondsSinceEpoch,
      ));
      lastEvent = AlarmEvent(
        alarmId: 0,
        title: title,
        text: text,
        style: style,
        tsMs: DateTime.now().millisecondsSinceEpoch,
        isTest: true,
      );
    }
  }

  @override
  Future<void> stopAlarm(int id) async {
    calls.add('stopAlarm:$id');
    activeAlarms.removeWhere((a) => a.alarmId == id);
  }

  @override
  Future<void> stopAllAlarms() async {
    calls.add('stopAllAlarms');
    activeAlarms.clear();
  }

  @override
  Future<bool> ensureNotificationPermission() async {
    calls.add('ensureNotificationPermission');
    notificationsGranted = true;
    return true;
  }

  @override
  Future<bool> notificationsEnabled() async => notificationsGranted;

  @override
  Future<void> openNotificationSettings() async {
    calls.add('openNotificationSettings');
  }

  @override
  Future<void> openBatteryUse() async {
    calls.add('openBatteryUse');
  }

  @override
  Future<bool> isIgnoringBatteryOptimizations() async => ignoringOptimizations;

  @override
  Future<void> requestIgnoreBatteryOptimizations() async {
    calls.add('requestIgnoreBatteryOptimizations');
    ignoringOptimizations = true;
  }

  @override
  Future<bool> isServiceRunning() async => monitorRunning;

  @override
  Future<AppInfo> getAppInfo() async {
    return const AppInfo(
      versionName: '13.0.0',
      versionCode: 27000,
      packageName: 'com.darshancomputing.BatteryIndicatorPro',
      sdkInt: 34,
      device: 'Test device',
    );
  }

  @override
  Future<String> writeFile({
    required String fileName,
    required String content,
    String mime = 'text/plain',
  }) async {
    calls.add('writeFile:$fileName');
    writtenFiles.add(content);
    return '/fake/exports/$fileName';
  }

  @override
  Future<String> shareFile({
    required String fileName,
    required String content,
    String mime = 'text/plain',
    String subject = 'BatteryBot Pro',
  }) async {
    calls.add('shareFile:$fileName');
    sharedFiles[fileName] = content;
    writtenFiles.add(content);
    return '/fake/exports/$fileName';
  }

  @override
  Future<bool> requestPinWidget(String which) async {
    calls.add('requestPinWidget:$which');
    return pinWidgetSupported;
  }

  @override
  Future<void> log(String message) async {
    logLines.add(message);
  }

  // ------------------------------------------------------- learning engine

  @override
  Future<bool> hasUsageAccess() async => usageAccess;

  @override
  Future<void> openUsageAccessSettings() async {
    calls.add('openUsageAccessSettings');
  }

  /// Adds telemetry rows, assigning ids in chronological order when omitted.
  void seedTelemetry(List<TelemetrySample> rows) {
    final sorted = [...rows]..sort((a, b) => a.ts.compareTo(b.ts));
    for (final r in sorted) {
      // The real database assigns row ids itself; mirror that so a second
      // batch never reuses an id from an earlier one.
      final id = _nextTelemetryId++;
      telemetry.add(TelemetrySample(
        id: id,
        ts: r.ts,
        level: r.level,
        status: r.status,
        plugged: r.plugged,
        tempC: r.tempC,
        voltageMv: r.voltageMv,
        currentMa: r.currentMa,
        chargeMah: r.chargeMah,
        screenOn: r.screenOn,
        fg: r.fg,
        saver: r.saver,
        brightness: r.brightness,
        net: r.net,
        doze: r.doze,
        boot: r.boot,
      ));
    }
    telemetry.sort((a, b) => a.ts.compareTo(b.ts));
  }

  void seedUsage(List<UsageSessionRow> rows) {
    for (final r in rows) {
      final id = r.id > 0 ? r.id : _nextUsageId;
      if (id >= _nextUsageId) _nextUsageId = id + 1;
      usageSessions.add(UsageSessionRow(id: id, pkg: r.pkg, startTs: r.startTs, endTs: r.endTs));
    }
  }

  void seedApps(Map<String, String> labels) {
    apps.addAll(labels);
  }

  @override
  Future<List<TelemetrySample>> getTelemetry({int sinceId = 0, int fromTs = 0, int limit = 5000}) async {
    calls.add('getTelemetry');
    final out = <TelemetrySample>[];
    final sorted = [...telemetry]..sort((a, b) => a.id.compareTo(b.id));
    for (final s in sorted) {
      if (fromTs > 0) {
        if (s.ts < fromTs) continue;
      } else if (s.id <= sinceId) {
        continue;
      }
      out.add(s);
      if (out.length >= limit) break;
    }
    return out;
  }

  @override
  Future<List<UsageSessionRow>> getUsageSessions({int fromTs = 0, int limit = 20000}) async {
    calls.add('getUsageSessions');
    final out = usageSessions.where((s) => fromTs <= 0 || s.endTs >= fromTs).toList()
      ..sort((a, b) => a.startTs.compareTo(b.startTs));
    return out.take(limit).toList();
  }

  @override
  Future<Map<String, String>> getApps() async {
    calls.add('getApps');
    return Map<String, String>.from(apps);
  }

  @override
  Future<LearningStats> getLearningStats() async {
    final sorted = [...telemetry]..sort((a, b) => a.ts.compareTo(b.ts));
    return LearningStats(
      telemetry: telemetry.length,
      usage: usageSessions.length,
      apps: apps.length,
      forecasts: forecasts.length,
      firstTs: sorted.isEmpty ? 0 : sorted.first.ts,
      lastTs: sorted.isEmpty ? 0 : sorted.last.ts,
    );
  }

  @override
  Future<void> clearLearningData() async {
    calls.add('clearLearningData');
    telemetry.clear();
    usageSessions.clear();
    forecasts.clear();
    apps.clear();
    engineState = '';
  }

  @override
  Future<String> readEngineState() async {
    calls.add('readEngineState');
    return engineState;
  }

  @override
  Future<void> writeEngineState(String state) async {
    engineState = state;
    stateWrites++;
  }

  @override
  Future<List<int>> saveForecasts(List<Map<String, dynamic>> items) async {
    calls.add('saveForecasts');
    final ids = <int>[];
    for (final m in items) {
      final id = _nextForecastId++;
      ids.add(id);
      forecasts.add(ForecastRow.fromJson({
        ...m,
        'id': id,
        'resolvedTs': null,
        'actualMs': null,
        'errorMs': null,
        'covered': null,
        'outcome': null,
      }));
    }
    return ids;
  }

  @override
  Future<void> resolveForecasts(List<Map<String, dynamic>> updates) async {
    calls.add('resolveForecasts');
    for (final u in updates) {
      final id = (u['id'] as num?)?.toInt() ?? 0;
      final idx = forecasts.indexWhere((f) => f.id == id);
      if (idx < 0) continue;
      final f = forecasts[idx];
      forecasts[idx] = ForecastRow(
        id: f.id,
        ts: f.ts,
        kind: f.kind,
        level: f.level,
        fg: f.fg,
        screenOn: f.screenOn,
        predMs: f.predMs,
        loMs: f.loMs,
        hiMs: f.hiMs,
        rate: f.rate,
        resolvedTs: (u['resolvedTs'] as num?)?.toInt(),
        actualMs: (u['actualMs'] as num?)?.toInt(),
        errorMs: (u['errorMs'] as num?)?.toInt(),
        covered: u['covered'] is bool ? u['covered'] as bool : null,
        outcome: u['outcome']?.toString(),
      );
    }
  }

  @override
  Future<List<ForecastRow>> getForecasts({int limit = 200}) async {
    calls.add('getForecasts');
    final sorted = [...forecasts]..sort((a, b) => b.ts.compareTo(a.ts));
    return sorted.take(limit).toList();
  }

  @override
  Future<void> setEngineEta(String json) async {
    lastEngineEta = json;
    engineEtaCalls++;
  }

  @override
  Future<String> exportLearningCsv() async {
    calls.add('exportLearningCsv');
    final b = StringBuffer('id,ts,level,status,plugged,screen,foreground_app\n');
    for (final s in telemetry) {
      b.writeln('${s.id},${s.ts},${s.level},${s.status},${s.plugged},${s.screenOn ? 1 : 0},${s.fg ?? ''}');
    }
    sharedFiles['batterybot-brain.csv'] = b.toString();
    return '/fake/exports/batterybot-brain.csv';
  }

  @override
  Future<void> importLearningData(Map<String, dynamic> data) async {
    calls.add('importLearningData');
    final t = (data['telemetry'] as List?) ?? const [];
    seedTelemetry(t.map((e) => TelemetrySample.fromJson(Map<String, dynamic>.from(e as Map))).toList());
    final u = (data['usage'] as List?) ?? const [];
    seedUsage(u.map((e) => UsageSessionRow.fromJson(Map<String, dynamic>.from(e as Map))).toList());
    final a = data['apps'];
    if (a is Map) {
      apps.addAll(a.map((k, v) => MapEntry(k.toString(), v.toString())));
    } else if (a is List) {
      for (final e in a) {
        final m = Map<String, dynamic>.from(e as Map);
        apps[(m['pkg'] ?? '').toString()] = (m['label'] ?? '').toString();
      }
    }
  }

  @override
  Future<void> dispose() async {
    await _controller.close();
  }

  /// Helper for tests that want the JSON round-trip of a backup.
  String backupJson() => jsonEncode({
        'app': 'BatteryBot Pro',
        'format': 1,
        'settings': _settings,
        'alarms': _alarms.map((a) => a.toJson()).toList(),
      });
}
