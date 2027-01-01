import 'models.dart';

/// Some devices (ColorOS/Oplus) report battery voltage in whole volts
/// (3–4) instead of millivolts (3800–4400). Normalise to millivolts so
/// displayed voltage and battery-side watts are right.
int normalizeVoltageMv(int raw) {
  if (raw > 0 && raw <= 20) return raw * 1000;
  return raw;
}

/// One sampled row of the learning telemetry stream.
class TelemetrySample {
  const TelemetrySample({
    required this.id,
    required this.ts,
    required this.level,
    required this.status,
    required this.plugged,
    required this.tempC,
    required this.voltageMv,
    required this.currentMa,
    required this.chargeMah,
    required this.screenOn,
    required this.fg,
    required this.saver,
    required this.brightness,
    required this.net,
    required this.doze,
    required this.boot,
  });

  final int id;
  final int ts;
  final int level;
  final int status;
  final int plugged;
  final double tempC;
  final int voltageMv;
  final int? currentMa;
  final double? chargeMah;
  final bool screenOn;
  final String? fg;
  final bool saver;

  /// Raw `Settings.System.SCREEN_BRIGHTNESS` value; -1 when unknown.
  final int brightness;
  final String net;
  final bool doze;
  final int boot;

  bool get charging => status == BbStatus.charging;
  bool get full => status == BbStatus.full;
  bool get pluggedIn => plugged != BbPlugged.unplugged;

  /// Unplugged and running down, whatever status code the device reports:
  /// ColorOS/Oplus phones report NOT_CHARGING (4) while unplugged instead of
  /// DISCHARGING (3), so both count as a discharge sample.
  bool get dischargingUnplugged => plugged == BbPlugged.unplugged && !charging && !full;

  /// Brightness normalised to 0..1 (some devices report 0..1023/4095).
  double get brightness01 {
    if (brightness <= 0) return 0.45;
    if (brightness <= 255) return (brightness / 255.0).clamp(0.0, 1.0);
    return (brightness / 4095.0).clamp(0.0, 1.0);
  }

  factory TelemetrySample.fromJson(Map<String, dynamic> j) {
    return TelemetrySample(
      id: (j['id'] as num?)?.toInt() ?? 0,
      ts: (j['ts'] as num?)?.toInt() ?? 0,
      level: (j['level'] as num?)?.toInt() ?? 0,
      status: (j['status'] as num?)?.toInt() ?? BbStatus.unknown,
      plugged: (j['plugged'] as num?)?.toInt() ?? 0,
      tempC: (j['temp'] as num?)?.toDouble() ?? 0,
      voltageMv: normalizeVoltageMv((j['voltage'] as num?)?.toInt() ?? 0),
      currentMa: (j['current'] as num?)?.toInt(),
      chargeMah: (j['charge'] as num?)?.toDouble(),
      screenOn: j['screen'] == true || j['screen'] == 1,
      fg: j['fg']?.toString(),
      saver: j['saver'] == true || j['saver'] == 1,
      brightness: (j['brightness'] as num?)?.toInt() ?? -1,
      net: (j['net'] ?? 'none').toString(),
      doze: j['doze'] == true || j['doze'] == 1,
      boot: (j['boot'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'ts': ts,
        'level': level,
        'status': status,
        'plugged': plugged,
        'temp': tempC,
        'voltage': voltageMv,
        'current': currentMa,
        'charge': chargeMah,
        'screen': screenOn,
        'fg': fg,
        'saver': saver,
        'brightness': brightness,
        'net': net,
        'doze': doze,
        'boot': boot,
      };
}

/// A foreground-app interval recorded from Android's usage events.
class UsageSessionRow {
  const UsageSessionRow({
    required this.id,
    required this.pkg,
    required this.startTs,
    required this.endTs,
  });

  final int id;
  final String pkg;
  final int startTs;
  final int endTs;

  int get durationMs => endTs > startTs ? endTs - startTs : 0;

  factory UsageSessionRow.fromJson(Map<String, dynamic> j) {
    return UsageSessionRow(
      id: (j['id'] as num?)?.toInt() ?? 0,
      pkg: (j['pkg'] ?? '').toString(),
      startTs: (j['start'] as num?)?.toInt() ?? 0,
      endTs: (j['end'] as num?)?.toInt() ?? 0,
    );
  }
}

/// A forecast as stored in the database (pending or scored).
class ForecastRow {
  const ForecastRow({
    required this.id,
    required this.ts,
    required this.kind,
    required this.level,
    required this.fg,
    required this.screenOn,
    required this.predMs,
    required this.loMs,
    required this.hiMs,
    required this.rate,
    this.resolvedTs,
    this.actualMs,
    this.errorMs,
    this.covered,
    this.outcome,
  });

  final int id;
  final int ts;
  final String kind; // on | off | charge
  final int level;
  final String? fg;
  final bool screenOn;
  final int predMs;
  final int loMs;
  final int hiMs;
  final double rate;
  final int? resolvedTs;
  final int? actualMs;
  final int? errorMs;
  final bool? covered;
  final String? outcome;

  factory ForecastRow.fromJson(Map<String, dynamic> j) {
    return ForecastRow(
      id: (j['id'] as num?)?.toInt() ?? 0,
      ts: (j['ts'] as num?)?.toInt() ?? 0,
      kind: (j['kind'] ?? 'on').toString(),
      level: (j['level'] as num?)?.toInt() ?? 0,
      fg: j['fg']?.toString(),
      screenOn: j['screen'] == true || j['screen'] == 1,
      predMs: (j['predMs'] as num?)?.toInt() ?? 0,
      loMs: (j['loMs'] as num?)?.toInt() ?? 0,
      hiMs: (j['hiMs'] as num?)?.toInt() ?? 0,
      rate: (j['rate'] as num?)?.toDouble() ?? 0,
      resolvedTs: (j['resolvedTs'] as num?)?.toInt(),
      actualMs: (j['actualMs'] as num?)?.toInt(),
      errorMs: (j['errorMs'] as num?)?.toInt(),
      covered: j['covered'] is bool ? j['covered'] as bool : null,
      outcome: j['outcome']?.toString(),
    );
  }
}

class LearningStats {
  const LearningStats({
    this.telemetry = 0,
    this.usage = 0,
    this.apps = 0,
    this.forecasts = 0,
    this.firstTs = 0,
    this.lastTs = 0,
  });

  final int telemetry;
  final int usage;
  final int apps;
  final int forecasts;
  final int firstTs;
  final int lastTs;

  factory LearningStats.fromJson(Map<String, dynamic> j) {
    return LearningStats(
      telemetry: (j['telemetry'] as num?)?.toInt() ?? 0,
      usage: (j['usage'] as num?)?.toInt() ?? 0,
      apps: (j['apps'] as num?)?.toInt() ?? 0,
      forecasts: (j['forecasts'] as num?)?.toInt() ?? 0,
      firstTs: (j['firstTs'] as num?)?.toInt() ?? 0,
      lastTs: (j['lastTs'] as num?)?.toInt() ?? 0,
    );
  }
}
