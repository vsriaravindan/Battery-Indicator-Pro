import 'dart:convert';
import 'dart:math' as math;

import 'models.dart';
import 'telemetry.dart';

/// UTC day index (days since the epoch) used for per-day aggregates.
int utcDayIndex(int tsMs) => tsMs ~/ 86400000;

double _clamp(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);

double _dot(List<double> a, List<double> b) {
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

// ---------------------------------------------------------------------------
// Feature layout for the screen-on model:
//   [1, brightness, battery-saver, level, temperature, other-app, appSlot0..31]
// The screen-off model is [1, battery-saver, level, temperature].
// ---------------------------------------------------------------------------
const int kOnBaseDim = 6;
const int kAppSlots = 32;
const int kOnDim = kOnBaseDim + kAppSlots;
const int kOffDim = 4;
const int kOtherAppIndex = 5;
const int kAppSlotStart = 6;

const double kOnSigma2 = 12.25; // (3.5 %/h residual std)
const double kOffSigma2 = 6.25; // (2.5 %/h residual std)
const double kOnLambda = 0.9985; // exponential forgetting per window
const double kOffLambda = 0.997;

const int kMinOnWindows = 8;
const int kMinOffWindows = 6;
const int kMinAppObs = 2;
const int kMinChargePoints = 20;
const int kChargePriorN = 2;
const int kForecastEveryMs = 15 * 60 * 1000;
const int kMinResolveMs = 15 * 60 * 1000;
const int kMaxOpenWindows = 45;
const double kMinOnRate = 0.35;
const double kMaxOnRate = 80.0;
const double kMinOffRate = 0.12;
const double kMaxOffRate = 25.0;

/// Initial charge-rate priors in milliseconds per percentage point, per plug
/// category (AC, USB, wireless, other) and per level band (0-19 … 80-100).
/// They taper toward full, as real charging curves do.
const List<List<double>> kChargeRatePrior = [
  [40000, 45000, 52000, 65000, 95000], // AC
  [110000, 115000, 125000, 150000, 210000], // USB
  [85000, 90000, 98000, 120000, 170000], // wireless
  [90000, 95000, 105000, 130000, 180000], // other
];

/// Recursive-least-squares linear model with exponential forgetting and
/// diagonal prior variances. Serialisable to plain JSON.
class RlsModel {
  RlsModel({
    required this.dim,
    required this.priorVar,
    required this.sigma2,
    required this.lambda,
    required this.theta,
    required this.p,
    required this.count,
  });

  final int dim;
  final List<double> priorVar;
  final double sigma2;
  final double lambda;
  final List<double> theta;
  final List<List<double>> p;
  int count;

  factory RlsModel.fresh({
    required List<double> priorVar,
    required double sigma2,
    required double lambda,
  }) {
    final d = priorVar.length;
    final p = List.generate(d, (i) => List<double>.filled(d, 0.0)..[i] = priorVar[i]);
    return RlsModel(
      dim: d,
      priorVar: List<double>.of(priorVar),
      sigma2: sigma2,
      lambda: lambda,
      theta: List<double>.filled(d, 0.0),
      p: p,
      count: 0,
    );
  }

  double dotX(List<double> x) => _dot(theta, x);

  /// One weighted observation `y ≈ θ·x`. Returns the pre-update residual.
  double update(List<double> x, double y, double weight) {
    final d = dim;
    final px = List<double>.filled(d, 0.0);
    for (var i = 0; i < d; i++) {
      final row = p[i];
      var s = 0.0;
      for (var j = 0; j < d; j++) {
        s += row[j] * x[j];
      }
      px[i] = s;
    }
    var xpx = 0.0;
    for (var i = 0; i < d; i++) {
      xpx += x[i] * px[i];
    }
    final resid = y - _dot(theta, x);
    final denom = lambda * sigma2 + weight * xpx;
    if (!(denom > 0) || !resid.isFinite) return resid;
    final k = List<double>.filled(d, 0.0);
    for (var i = 0; i < d; i++) {
      k[i] = px[i] * weight / denom;
    }
    for (var i = 0; i < d; i++) {
      theta[i] += k[i] * resid;
    }
    final inv = 1.0 / lambda;
    for (var i = 0; i < d; i++) {
      final row = p[i];
      for (var j = 0; j < d; j++) {
        row[j] = (row[j] - k[i] * px[j]) * inv;
      }
    }
    for (var i = 0; i < d; i++) {
      for (var j = i + 1; j < d; j++) {
        final v = (p[i][j] + p[j][i]) * 0.5;
        p[i][j] = v;
        p[j][i] = v;
      }
      final cap = priorVar[i] * 30.0;
      if (p[i][i] < 1e-9) p[i][i] = 1e-9;
      if (p[i][i] > cap) p[i][i] = cap;
    }
    _clampTheta();
    count++;
    return resid;
  }

  void _clampTheta() {
    // Physical sanity bounds keep long-running online updates stable.
    theta[0] = _clamp(theta[0], 0.0, kMaxOnRate);
    for (var i = 1; i < dim; i++) {
      theta[i] = _clamp(theta[i], -60.0, 60.0);
    }
  }

  /// Neutralises one feature (used when an app slot is reassigned).
  void resetFeature(int k) {
    for (var i = 0; i < dim; i++) {
      p[k][i] = 0.0;
      p[i][k] = 0.0;
    }
    theta[k] = 0.0;
    p[k][k] = priorVar[k];
  }

  Map<String, dynamic> toJson() => {
        'theta': theta,
        'p': p,
        'count': count,
      };

  factory RlsModel.fromJson(
    Map<String, dynamic> j, {
    required List<double> priorVar,
    required double sigma2,
    required double lambda,
  }) {
    final d = priorVar.length;
    final thetaRaw = (j['theta'] as List?) ?? const [];
    final theta = List<double>.filled(d, 0.0);
    for (var i = 0; i < d && i < thetaRaw.length; i++) {
      theta[i] = (thetaRaw[i] as num).toDouble();
    }
    final pRaw = (j['p'] as List?) ?? const [];
    final p = List.generate(d, (i) => List<double>.filled(d, 0.0));
    for (var i = 0; i < d; i++) {
      p[i][i] = priorVar[i];
    }
    for (var i = 0; i < d && i < pRaw.length; i++) {
      final row = pRaw[i] as List;
      for (var k = 0; k < d && k < row.length; k++) {
        final v = (row[k] as num).toDouble();
        if (v.isFinite) p[i][k] = v;
      }
    }
    return RlsModel(
      dim: d,
      priorVar: List<double>.of(priorVar),
      sigma2: sigma2,
      lambda: lambda,
      theta: theta,
      p: p,
      count: (j['count'] as num?)?.toInt() ?? 0,
    );
  }
}

// ---------------------------------------------------------------------------
// Plain data carried by the engine
// ---------------------------------------------------------------------------

class OpenWindow {
  OpenWindow({
    required this.startTs,
    required this.startLevel,
    required this.screenOn,
    required this.fg,
    required this.saver,
    required this.boot,
    required this.lastTs,
    required this.lastLevel,
    required this.samples,
    required this.sumBrightness,
    required this.sumTemp,
  });

  int startTs;
  double startLevel;
  bool screenOn;
  String? fg;
  bool saver;
  int boot;
  int lastTs;
  double lastLevel;
  int samples;
  double sumBrightness;
  double sumTemp;

  double get avgBrightness => samples > 0 ? sumBrightness / samples : 0.45;
  double get avgTemp => samples > 0 ? sumTemp / samples : 30.0;

  Map<String, dynamic> toJson() => {
        'startTs': startTs,
        'startLevel': startLevel,
        'screenOn': screenOn,
        'fg': fg,
        'saver': saver,
        'boot': boot,
        'lastTs': lastTs,
        'lastLevel': lastLevel,
        'samples': samples,
        'sumBrightness': sumBrightness,
        'sumTemp': sumTemp,
      };

  factory OpenWindow.fromJson(Map<String, dynamic> j) => OpenWindow(
        startTs: (j['startTs'] as num).toInt(),
        startLevel: (j['startLevel'] as num).toDouble(),
        screenOn: j['screenOn'] == true,
        fg: j['fg']?.toString(),
        saver: j['saver'] == true,
        boot: (j['boot'] as num?)?.toInt() ?? 0,
        lastTs: (j['lastTs'] as num).toInt(),
        lastLevel: (j['lastLevel'] as num).toDouble(),
        samples: (j['samples'] as num?)?.toInt() ?? 1,
        sumBrightness: (j['sumBrightness'] as num?)?.toDouble() ?? 0.45,
        sumTemp: (j['sumTemp'] as num?)?.toDouble() ?? 30.0,
      );
}

class ChargeTrail {
  ChargeTrail({required this.ts, required this.level, required this.plug, required this.boot});
  int ts;
  int level;
  int plug;
  int boot;

  Map<String, dynamic> toJson() => {'ts': ts, 'level': level, 'plug': plug, 'boot': boot};

  factory ChargeTrail.fromJson(Map<String, dynamic> j) => ChargeTrail(
        ts: (j['ts'] as num).toInt(),
        level: (j['level'] as num).toInt(),
        plug: (j['plug'] as num).toInt(),
        boot: (j['boot'] as num?)?.toInt() ?? 0,
      );
}

class LastLog {
  LastLog({required this.ts, required this.level, this.fg, this.plug = 0});
  int ts;
  int level;
  String? fg;
  int plug;

  Map<String, dynamic> toJson() => {'ts': ts, 'level': level, 'fg': fg, 'plug': plug};

  factory LastLog.fromJson(Map<String, dynamic> j) => LastLog(
        ts: (j['ts'] as num).toInt(),
        level: (j['level'] as num?)?.toInt() ?? 0,
        fg: j['fg']?.toString(),
        plug: (j['plug'] as num?)?.toInt() ?? 0,
      );
}

/// A forecast that is still waiting for enough future drain (or charge) to be
/// scored against reality.
class PendingForecast {
  PendingForecast({
    required this.kind,
    required this.ts,
    required this.level,
    required this.fg,
    required this.screenOn,
    required this.predMs,
    required this.loMs,
    required this.hiMs,
    required this.rate,
    this.plug = 0,
    this.dbId = 0,
  });

  final String kind; // on | off | charge
  final int ts;
  final int level;
  final String? fg;
  final bool screenOn;
  final int predMs;
  final int loMs;
  final int hiMs;
  final double rate;
  final int plug;
  int dbId;

  Map<String, dynamic> toDbJson() => {
        'ts': ts,
        'kind': kind,
        'level': level,
        'fg': fg,
        'screen': screenOn,
        'predMs': predMs,
        'loMs': loMs,
        'hiMs': hiMs,
        'rate': rate,
      };

  Map<String, dynamic> toJson() => {...toDbJson(), 'plug': plug, 'dbId': dbId};

  factory PendingForecast.fromJson(Map<String, dynamic> j) => PendingForecast(
        kind: (j['kind'] ?? 'on').toString(),
        ts: (j['ts'] as num).toInt(),
        level: (j['level'] as num).toInt(),
        fg: j['fg']?.toString(),
        screenOn: j['screen'] == true,
        predMs: (j['predMs'] as num).toInt(),
        loMs: (j['loMs'] as num).toInt(),
        hiMs: (j['hiMs'] as num).toInt(),
        rate: (j['rate'] as num?)?.toDouble() ?? 0.0,
        plug: (j['plug'] as num?)?.toInt() ?? 0,
        dbId: (j['dbId'] as num?)?.toInt() ?? 0,
      );
}

class ResolutionUpdate {
  ResolutionUpdate({
    required this.forecast,
    required this.resolvedTs,
    required this.outcome,
    this.actualMs,
    this.errorMs,
    this.covered,
  });

  final PendingForecast forecast;
  final int resolvedTs;
  final String outcome; // resolved | expired
  final int? actualMs;
  final int? errorMs;
  final bool? covered;

  Map<String, dynamic> toDbJson() => {
        'id': forecast.dbId,
        'resolvedTs': resolvedTs,
        'actualMs': actualMs,
        'errorMs': errorMs,
        'covered': covered,
        'outcome': outcome,
      };
}

class AccuracyPoint {
  const AccuracyPoint({required this.ts, required this.errorMs});
  final int ts;
  final int errorMs;

  Map<String, dynamic> toJson() => {'ts': ts, 'err': errorMs};

  factory AccuracyPoint.fromJson(Map<String, dynamic> j) =>
      AccuracyPoint(ts: (j['ts'] as num).toInt(), errorMs: (j['err'] as num).toInt());
}

/// A single additive term in the predicted drain rate.
class RatePart {
  const RatePart({required this.key, required this.label, required this.pctPerHour});
  final String key; // base | brightness | saver | level | temp | app
  final String label;
  final double pctPerHour;
}

class AppEffect {
  const AppEffect({
    required this.pkg,
    required this.windows,
    required this.extraPctPerHour,
    required this.totalPctPerHour,
    required this.hasSlot,
  });

  final String pkg;
  final int windows;

  /// Extra drain while the app is in front compared with the generic
  /// screen-on baseline (% per hour).
  final double extraPctPerHour;

  /// Typical total screen-on drain while this app is in front (% per hour).
  final double totalPctPerHour;
  final bool hasSlot;
}

/// The engine's view of the best current forecast.
class LearningForecast {
  const LearningForecast({
    required this.kind,
    required this.ready,
    required this.ts,
    required this.level,
    required this.screenOn,
    required this.fg,
    required this.predMs,
    required this.loMs,
    required this.hiMs,
    required this.rate,
    required this.q,
    required this.windows,
    required this.windowsNeeded,
    this.idleMs,
    this.idleLoMs,
    this.idleHiMs,
    this.idleRate,
    this.charged = false,
    this.chargeSessions = 0,
  });

  /// 'discharge' or 'charge'.
  final String kind;
  final bool ready;
  final int ts;
  final int level;
  final bool screenOn;
  final String? fg;

  /// Remaining time to empty (discharge) or to full (charge).
  final int predMs;
  final int loMs;
  final int hiMs;

  /// Average drain rate over the horizon, in % per hour (discharge only).
  final double rate;
  final double q;
  final int windows;
  final int windowsNeeded;
  final int? idleMs;
  final int? idleLoMs;
  final int? idleHiMs;
  final double? idleRate;
  final bool charged;
  final int chargeSessions;

  int get predictedAtMs => ts + predMs;
}

// ---------------------------------------------------------------------------
// The learning engine
// ---------------------------------------------------------------------------

/// On-device online learning engine for battery-life prediction.
///
/// It consumes the telemetry stream one sample at a time:
///  * unplugged samples are split into pure-context windows (screen on/off,
///    foreground app, battery saver) whose observed drain (% per hour) trains
///    two Bayesian linear models via recursive least squares with forgetting;
///  * charging samples train a per-plug, per-level-band charging curve;
///  * readiness-gated forecasts are logged, then scored against the realised
///    drain to maintain an adaptive conformal interval and accuracy stats.
///
/// The full state is plain JSON so weeks of learning survive restarts even
/// though raw telemetry keeps growing in SQLite.
class LearningEngine {
  LearningEngine();

  static const int stateVersion = 1;

  static final List<double> _onPriorVar = [
    484.0, // intercept (std 22 %/h)
    100.0, // brightness
    64.0, // saver
    64.0, // level
    100.0, // temperature
    64.0, // other app
    ...List<double>.filled(kAppSlots, 36.0), // per-app (std 6 %/h)
  ];
  static final List<double> _offPriorVar = [
    64.0, // intercept (std 8 %/h)
    16.0, // saver
    36.0, // level
    36.0, // temperature
  ];

  RlsModel onModel = RlsModel.fresh(priorVar: _onPriorVar, sigma2: kOnSigma2, lambda: kOnLambda);
  RlsModel offModel = RlsModel.fresh(priorVar: _offPriorVar, sigma2: kOffSigma2, lambda: kOffLambda);

  final Map<String, int> appObs = {};
  final Map<String, int> slotOf = {};
  final List<String?> slotApp = List<String?>.filled(kAppSlots, null);
  final List<double> onScores = [];
  final List<double> offScores = [];

  /// EWMA of squared one-step residuals (%/h)² used for predictive intervals.
  double onResidVar = 9.0;
  double offResidVar = 4.0;

  OpenWindow? open;
  TelemetrySample? lastSample;
  int lastId = 0;
  int? lastSampleTs;
  int? lastSampleLevel;
  int totalSamples = 0;
  final Set<int> telemetryDays = {};

  // Charging curve: [plug category][level band]
  final List<List<double>> chargeRates = [for (final row in kChargeRatePrior) List<double>.of(row)];
  final List<List<int>> chargeNs = [for (var i = 0; i < 4; i++) List<int>.filled(5, kChargePriorN)];
  int chargeSessionsStarted = 0;
  ChargeTrail? chargeTrail;

  final List<PendingForecast> pending = [];
  final Map<String, LastLog> lastLogged = {};

  // Accuracy aggregates
  int accN = 0;
  double accSumAbs = 0;
  int accCovered = 0;
  final Map<int, List<int>> accDays = {}; // day index -> [n, sumAbsMs, covered]
  final List<AccuracyPoint> accRecent = [];
  int chargeAccN = 0;
  double chargeAccSumAbs = 0;
  int chargeAccCovered = 0;

  // Transient outboxes (not persisted)
  final List<PendingForecast> _fcOutbox = [];
  final List<ResolutionUpdate> _resOutbox = [];

  // ------------------------------------------------------------------ getters

  int get onWindows => onModel.count;
  int get offWindows => offModel.count;
  int get chargeLearnedPoints {
    var pts = 0;
    for (var c = 0; c < 4; c++) {
      for (var b = 0; b < 5; b++) {
        pts += math.max(0, chargeNs[c][b] - kChargePriorN);
      }
    }
    return pts;
  }

  bool get dischargeReady => onModel.count >= kMinOnWindows || offModel.count >= kMinOffWindows;

  double get qOn => _quantile(onScores, 0.35);
  double get qOff => _quantile(offScores, 0.3);

  double _quantile(List<double> scores, double fallback) {
    if (scores.length < 10) return fallback;
    final s = List<double>.of(scores)..sort();
    final idx = (0.8 * (s.length - 1)).round().clamp(0, s.length - 1);
    return _clamp(s[idx], 0.08, 0.6);
  }

  double? get medianAbsErrorMs {
    if (accRecent.isEmpty) return null;
    final errs = accRecent.map((e) => e.errorMs.abs()).toList()..sort();
    final mid = errs.length ~/ 2;
    if (errs.length.isOdd) return errs[mid].toDouble();
    return (errs[mid - 1] + errs[mid]) / 2.0;
  }

  double? get coveragePct => accN > 0 ? 100.0 * accCovered / accN : null;
  double? get chargeCoveragePct => chargeAccN > 0 ? 100.0 * chargeAccCovered / chargeAccN : null;
  double? get chargeMeanAbsErrorMs => chargeAccN > 0 ? chargeAccSumAbs / chargeAccN : null;
  double? get meanAbsErrorMs => accN > 0 ? accSumAbs / accN : null;

  /// Average absolute error of forecasts scored in the trailing window.
  double? avgAbsErrorBetween(int fromTs, int toTs) {
    var n = 0;
    var sum = 0.0;
    for (final p in accRecent) {
      if (p.ts >= fromTs && p.ts < toTs) {
        n++;
        sum += p.errorMs.abs();
      }
    }
    return n > 0 ? sum / n : null;
  }

  // ---------------------------------------------------------------- features

  List<double> onFeatures({
    required double level,
    required double brightness,
    required bool saver,
    required double tempC,
    required String? fg,
  }) {
    final x = List<double>.filled(kOnDim, 0.0);
    x[0] = 1.0;
    x[1] = _clamp(brightness, 0.0, 1.0);
    x[2] = saver ? 1.0 : 0.0;
    x[3] = (_clamp(level, 0.0, 100.0) - 50.0) / 50.0;
    x[4] = _clamp((tempC - 30.0) / 10.0, -3.0, 3.0);
    final slot = fg == null ? null : slotOf[fg];
    if (slot != null) {
      x[kAppSlotStart + slot] = 1.0;
    } else {
      x[kOtherAppIndex] = 1.0;
    }
    return x;
  }

  List<double> offFeatures({required double level, required bool saver, required double tempC}) {
    return [
      1.0,
      saver ? 1.0 : 0.0,
      (_clamp(level, 0.0, 100.0) - 50.0) / 50.0,
      _clamp((tempC - 30.0) / 10.0, -3.0, 3.0),
    ];
  }

  double onRateAt({
    required double level,
    required double brightness,
    required bool saver,
    required double tempC,
    String? fg,
  }) {
    final v = onModel.dotX(onFeatures(level: level, brightness: brightness, saver: saver, tempC: tempC, fg: fg));
    return _clamp(v, kMinOnRate, kMaxOnRate);
  }

  double offRateAt({required double level, required bool saver, required double tempC}) {
    final v = offModel.dotX(offFeatures(level: level, saver: saver, tempC: tempC));
    return _clamp(v, kMinOffRate, kMaxOffRate);
  }

  /// Human-readable additive breakdown of the screen-on rate prediction.
  List<RatePart> explainOn({
    required int level,
    required double brightness,
    required bool saver,
    required double tempC,
    String? fg,
  }) {
    final t = onModel.theta;
    final x = onFeatures(level: level.toDouble(), brightness: brightness, saver: saver, tempC: tempC, fg: fg);
    final parts = <RatePart>[
      RatePart(key: 'base', label: 'Screen-on baseline', pctPerHour: t[0]),
      RatePart(key: 'brightness', label: 'Screen brightness', pctPerHour: t[1] * x[1]),
      RatePart(key: 'saver', label: 'Battery saver', pctPerHour: t[2] * x[2]),
      RatePart(key: 'level', label: 'Charge level effect', pctPerHour: t[3] * x[3]),
      RatePart(key: 'temp', label: 'Temperature', pctPerHour: t[4] * x[4]),
    ];
    final slot = fg == null ? null : slotOf[fg];
    if (slot != null) {
      parts.add(RatePart(key: 'app', label: 'Active app', pctPerHour: t[kAppSlotStart + slot]));
    } else {
      parts.add(RatePart(key: 'app', label: 'Other apps', pctPerHour: t[kOtherAppIndex]));
    }
    return parts;
  }

  List<RatePart> explainOff({required int level, required bool saver, required double tempC}) {
    final t = offModel.theta;
    final x = offFeatures(level: level.toDouble(), saver: saver, tempC: tempC);
    return [
      RatePart(key: 'base', label: 'Standby baseline', pctPerHour: t[0]),
      RatePart(key: 'saver', label: 'Battery saver', pctPerHour: t[1] * x[1]),
      RatePart(key: 'level', label: 'Charge level effect', pctPerHour: t[2] * x[2]),
      RatePart(key: 'temp', label: 'Temperature', pctPerHour: t[3] * x[3]),
    ];
  }

  /// Estimated drain of every app seen enough times to judge.
  List<AppEffect> appEffects() {
    final base = _referenceScreenOnRate;
    final out = <AppEffect>[];
    for (final entry in appObs.entries) {
      if (entry.value < 3) continue;
      final slot = slotOf[entry.key];
      if (slot == null) continue;
      final extra = onModel.theta[kAppSlotStart + slot];
      if (!extra.isFinite) continue;
      out.add(AppEffect(
        pkg: entry.key,
        windows: entry.value,
        extraPctPerHour: extra,
        totalPctPerHour: math.max(0.2, base + extra),
        hasSlot: true,
      ));
    }
    out.sort((a, b) => b.totalPctPerHour.compareTo(a.totalPctPerHour));
    return out;
  }

  double get _referenceScreenOnRate {
    final x = List<double>.filled(kOnDim, 0.0);
    x[0] = 1.0;
    x[1] = 0.45;
    return _clamp(onModel.dotX(x), kMinOnRate, kMaxOnRate);
  }

  // ------------------------------------------------------------ ETA helpers

  ({int ms, double avgRate}) _onEtaMs(double level, double brightness, bool saver, double tempC, String? fg) {
    if (level <= 0) return (ms: 0, avgRate: kMinOnRate);
    final x = onFeatures(level: level, brightness: brightness, saver: saver, tempC: tempC, fg: fg);
    var minutes = 0.0;
    var l = level;
    while (l > 0.0001) {
      final step = math.min(1.0, l);
      final mid = l - step / 2;
      x[3] = (_clamp(mid, 0.0, 100.0) - 50.0) / 50.0;
      final rate = _clamp(onModel.dotX(x), kMinOnRate, kMaxOnRate);
      minutes += step / rate * 60.0;
      l -= step;
    }
    return (ms: (minutes * 60000).round(), avgRate: level / (minutes / 60.0));
  }

  ({int ms, double avgRate}) _offEtaMs(double level, bool saver, double tempC) {
    if (level <= 0) return (ms: 0, avgRate: kMinOffRate);
    final x = offFeatures(level: level, saver: saver, tempC: tempC);
    var minutes = 0.0;
    var l = level;
    while (l > 0.0001) {
      final step = math.min(1.0, l);
      final mid = l - step / 2;
      x[2] = (_clamp(mid, 0.0, 100.0) - 50.0) / 50.0;
      final rate = _clamp(offModel.dotX(x), kMinOffRate, kMaxOffRate);
      minutes += step / rate * 60.0;
      l -= step;
    }
    return (ms: (minutes * 60000).round(), avgRate: level / (minutes / 60.0));
  }

  /// Relative 80% uncertainty for a prediction with feature vector [x].
  ///
  /// It is the larger of the empirical conformal quantile (what actually
  /// happened on recent windows) and the model's own predictive uncertainty
  /// `1.28 * sqrt(residVar + x'Px) / rate`, which keeps intervals honest while
  /// the parameters are still settling.
  double _intervalQ({
    required RlsModel model,
    required List<double> x,
    required double rate,
    required double conformalQ,
    required double residVar,
  }) {
    final d = model.dim;
    var xpx = 0.0;
    for (var i = 0; i < d; i++) {
      if (x[i] == 0.0) continue;
      final row = model.p[i];
      var s = 0.0;
      for (var j = 0; j < d; j++) {
        if (x[j] != 0.0) s += row[j] * x[j];
      }
      xpx += x[i] * s;
    }
    final predSd = math.sqrt(math.max(0.0, residVar + xpx));
    final modelQ = rate > 0.05 ? 1.2816 * predSd / rate : 1.0;
    return _clamp(math.max(conformalQ, modelQ), 0.08, 0.72);
  }

  LearningForecast? _dischargeForecast({
    required int ts,
    required int level,
    required bool screenOn,
    required String? fg,
    required double brightness,
    required bool saver,
    required double tempC,
  }) {
    if (level <= 0) return null;
    if (screenOn) {
      final xNow = onFeatures(level: level.toDouble(), brightness: brightness, saver: saver, tempC: tempC, fg: fg);
      final rateNow = _clamp(onModel.dotX(xNow), kMinOnRate, kMaxOnRate);
      final q = _intervalQ(
        model: onModel,
        x: xNow,
        rate: rateNow,
        conformalQ: qOn,
        residVar: onResidVar,
      );
      final ready = onModel.count >= kMinOnWindows;
      if (!ready) {
        return LearningForecast(
          kind: 'discharge',
          ready: false,
          ts: ts,
          level: level,
          screenOn: true,
          fg: fg,
          predMs: 0,
          loMs: 0,
          hiMs: 0,
          rate: 0,
          q: q,
          windows: onModel.count,
          windowsNeeded: kMinOnWindows,
        );
      }
      final eta = _onEtaMs(level.toDouble(), brightness, saver, tempC, fg);
      int? idleMs;
      int? idleLo;
      int? idleHi;
      double? idleRate;
      if (offModel.count >= kMinOffWindows) {
        final off = _offEtaMs(level.toDouble(), saver, tempC);
        final xIdle = offFeatures(level: level.toDouble(), saver: saver, tempC: tempC);
        final idleQ = _intervalQ(
          model: offModel,
          x: xIdle,
          rate: _clamp(offModel.dotX(xIdle), kMinOffRate, kMaxOffRate),
          conformalQ: qOff,
          residVar: offResidVar,
        );
        idleMs = off.ms;
        idleLo = (off.ms / (1 + idleQ)).round();
        idleHi = (off.ms / (1 - idleQ)).round();
        idleRate = off.avgRate;
      }
      return LearningForecast(
        kind: 'discharge',
        ready: true,
        ts: ts,
        level: level,
        screenOn: true,
        fg: fg,
        predMs: eta.ms,
        loMs: (eta.ms / (1 + q)).round(),
        hiMs: (eta.ms / (1 - q)).round(),
        rate: eta.avgRate,
        q: q,
        windows: onModel.count,
        windowsNeeded: kMinOnWindows,
        idleMs: idleMs,
        idleLoMs: idleLo,
        idleHiMs: idleHi,
        idleRate: idleRate,
      );
    }
    final xOff = offFeatures(level: level.toDouble(), saver: saver, tempC: tempC);
    final rateOff = _clamp(offModel.dotX(xOff), kMinOffRate, kMaxOffRate);
    final q = _intervalQ(
      model: offModel,
      x: xOff,
      rate: rateOff,
      conformalQ: qOff,
      residVar: offResidVar,
    );
    final ready = offModel.count >= kMinOffWindows;
    if (!ready) {
      return LearningForecast(
        kind: 'discharge',
        ready: false,
        ts: ts,
        level: level,
        screenOn: false,
        fg: null,
        predMs: 0,
        loMs: 0,
        hiMs: 0,
        rate: 0,
        q: q,
        windows: offModel.count,
        windowsNeeded: kMinOffWindows,
      );
    }
    final off = _offEtaMs(level.toDouble(), saver, tempC);
    return LearningForecast(
      kind: 'discharge',
      ready: true,
      ts: ts,
      level: level,
      screenOn: false,
      fg: null,
      predMs: off.ms,
      loMs: (off.ms / (1 + q)).round(),
      hiMs: (off.ms / (1 - q)).round(),
      rate: off.avgRate,
      q: q,
      windows: offModel.count,
      windowsNeeded: kMinOffWindows,
    );
  }

  /// Best forecast for the current battery snapshot using the last learned
  /// context (screen state, foreground app, brightness, saver, temperature).
  LearningForecast? forecastForSnapshot(BatterySnapshot snap, {int? nowMs}) {
    final now = nowMs ?? snap.timestampMs;
    if (snap.status == BbStatus.unknown) return null;
    final ls = lastSample;
    if (snap.charging && snap.pluggedIn) {
      final learned = chargeLearnedPoints;
      final ms = chargeMsToFull(snap.plugged, snap.percent.toDouble());
      final ready = learned >= kMinChargePoints && snap.percent < 100;
      return LearningForecast(
        kind: 'charge',
        ready: ready,
        charged: true,
        ts: now,
        level: snap.percent,
        screenOn: ls?.screenOn ?? true,
        fg: ls?.fg,
        predMs: ms,
        loMs: (ms * (1 - 0.15)).round(),
        hiMs: (ms * (1 + 0.15)).round(),
        rate: 0,
        q: 0.15,
        windows: learned,
        windowsNeeded: kMinChargePoints,
        chargeSessions: chargeSessionsStarted,
      );
    }
    if (!(snap.status == BbStatus.discharging && snap.plugged == BbPlugged.unplugged)) return null;
    final fresh = ls != null && now - ls.ts <= 15 * 60 * 1000 && now >= ls.ts - 60 * 1000;
    final screenOn = fresh ? ls.screenOn : true;
    final fg = screenOn && fresh ? ls.fg : null;
    return _dischargeForecast(
      ts: now,
      level: snap.percent,
      screenOn: screenOn,
      fg: fg,
      brightness: fresh ? ls.brightness01 : 0.45,
      saver: fresh && ls.saver,
      tempC: snap.tempC,
    );
  }

  // -------------------------------------------------------------- charging

  static int plugCategory(int plug) {
    if (plug == BbPlugged.ac) return 0;
    if (plug == BbPlugged.usb) return 1;
    if (plug == BbPlugged.wireless) return 2;
    return 3;
  }

  static int bandFor(int level) => (level ~/ 20).clamp(0, 4);

  /// Learned (and prior-blended) milliseconds needed to reach 100% from
  /// [level] on the given plug type.
  int chargeMsToFull(int plug, double level) {
    if (level >= 100) return 0;
    final cat = plugCategory(plug);
    var ms = 0.0;
    for (var p = level.floor(); p < 100; p++) {
      ms += chargeRates[cat][bandFor(p)];
    }
    return math.max(0, ms.round());
  }

  void _learnChargeSegment(int plug, int fromLevel, int toLevel, double dtMs) {
    final cat = plugCategory(plug);
    final d = toLevel - fromLevel;
    if (d <= 0) return;
    final obs = dtMs / d;
    if (!obs.isFinite || obs <= 0 || obs > 3600 * 1000) return;
    final perBand = List<int>.filled(5, 0);
    for (var p = fromLevel + 1; p <= toLevel; p++) {
      perBand[bandFor(p)]++;
    }
    for (var b = 0; b < 5; b++) {
      final pts = perBand[b];
      if (pts == 0) continue;
      final n = chargeNs[cat][b];
      final alpha = pts / (n + pts);
      chargeRates[cat][b] += (obs - chargeRates[cat][b]) * alpha;
      chargeNs[cat][b] = math.min(n + pts, 80);
    }
  }

  void _handleCharge(TelemetrySample s) {
    if (s.charging && s.pluggedIn) {
      final t = chargeTrail;
      if (t != null &&
          t.plug == s.plugged &&
          t.boot == s.boot &&
          s.ts >= t.ts &&
          s.ts - t.ts <= 20 * 60 * 1000 &&
          s.level >= t.level) {
        if (s.level > t.level) {
          _learnChargeSegment(s.plugged, t.level, s.level, (s.ts - t.ts).toDouble());
        }
        t.ts = s.ts;
        t.level = s.level;
      } else {
        chargeTrail = ChargeTrail(ts: s.ts, level: s.level, plug: s.plugged, boot: s.boot);
        chargeSessionsStarted++;
      }
      if (s.level >= 100) {
        // Nothing more to learn until unplugged; trail stays for resolution.
      } else {
        _maybeLogChargeForecast(s);
      }
    } else {
      chargeTrail = null;
    }
  }

  void _maybeLogChargeForecast(TelemetrySample s) {
    if (chargeLearnedPoints < kMinChargePoints) return;
    final last = lastLogged['charge'];
    final due = last == null ||
        last.plug != s.plugged ||
        last.ts > s.ts ||
        s.ts - last.ts >= 10 * 60 * 1000 ||
        (s.level - last.level) >= 10 ||
        (last.level - s.level) >= 3;
    if (!due) return;
    final ms = chargeMsToFull(s.plugged, s.level.toDouble());
    lastLogged['charge'] = LastLog(ts: s.ts, level: s.level, plug: s.plugged);
    _addPending(PendingForecast(
      kind: 'charge',
      ts: s.ts,
      level: s.level,
      fg: null,
      screenOn: s.screenOn,
      predMs: ms,
      loMs: (ms * 0.85).round(),
      hiMs: (ms * 1.15).round(),
      rate: 0,
      plug: s.plugged,
    ));
  }

  // -------------------------------------------------------------- windows

  void _handleWindows(TelemetrySample s) {
    final eligible = s.dischargingUnplugged;
    final fg = s.screenOn ? s.fg : null;
    final w = open;
    if (w != null) {
      final gap = s.ts - w.lastTs;
      final maxGap = w.screenOn ? 10 * 60 * 1000 : 45 * 60 * 1000;
      final maxDur = w.screenOn ? 45 * 60 * 1000 : 180 * 60 * 1000;
      final sameCtx = eligible &&
          w.screenOn == s.screenOn &&
          w.fg == fg &&
          w.saver == s.saver &&
          w.boot == s.boot;
      if (sameCtx && gap >= 0 && gap <= maxGap && (s.ts - w.startTs) <= maxDur) {
        w.lastTs = s.ts;
        w.lastLevel = s.level.toDouble();
        w.samples++;
        w.sumBrightness += s.brightness01;
        w.sumTemp += s.tempC;
        return;
      }
      if (sameCtx && gap >= 0 && gap <= maxGap) {
        // Duration cap reached: close at the last sample and start fresh here.
        _closeWindow(w, w.lastTs, w.lastLevel);
      } else if (gap >= 0 && gap <= maxGap && w.boot == s.boot) {
        // Context changed (app switch, screen on/off, plug): close at the
        // boundary sample and attribute the transition drop to the old state.
        _closeWindow(w, s.ts, s.level.toDouble());
      } else {
        // Telemetry gap or reboot: stop at the last trustworthy sample.
        _closeWindow(w, w.lastTs, w.lastLevel);
      }
      open = null;
    }
    if (eligible) {
      open = OpenWindow(
        startTs: s.ts,
        startLevel: s.level.toDouble(),
        screenOn: s.screenOn,
        fg: fg,
        saver: s.saver,
        boot: s.boot,
        lastTs: s.ts,
        lastLevel: s.level.toDouble(),
        samples: 1,
        sumBrightness: s.brightness01,
        sumTemp: s.tempC,
      );
    }
  }

  void _closeWindow(OpenWindow w, int endTs, double endLevel) {
    final durMs = endTs - w.startTs;
    final minDur = w.screenOn ? 90 * 1000 : 20 * 60 * 1000;
    if (durMs < minDur) return;
    final hours = durMs / 3600000.0;
    final drop = w.startLevel - endLevel;
    final rate = drop / hours;
    if (!rate.isFinite || rate < -2.0 || rate > 150.0) return;
    final durMin = durMs / 60000.0;
    final avgLevel = _clamp((w.startLevel + endLevel) / 2.0, 0.0, 100.0);
    if (w.screenOn) {
      _trainOn(w, durMin, avgLevel, rate);
    } else {
      _trainOff(w, durMin, avgLevel, rate);
    }
  }

  void _trainOn(OpenWindow w, double durMin, double avgLevel, double rate) {
    final pkg = w.fg;
    if (pkg != null) {
      final c = (appObs[pkg] ?? 0) + 1;
      appObs[pkg] = c;
      if (!slotOf.containsKey(pkg) && c >= kMinAppObs) _ensureSlot(pkg);
    }
    final x = onFeatures(
      level: avgLevel,
      brightness: w.avgBrightness,
      saver: w.saver,
      tempC: w.avgTemp,
      fg: pkg,
    );
    final y = _clamp(rate, -2.0, 80.0);
    final raw = onModel.dotX(x);
    final pred = _clamp(raw, kMinOnRate, kMaxOnRate);
    _pushScore(onScores, (y - pred).abs() / math.max(pred, 0.5));
    final resid = y - raw;
    onResidVar = _clamp(onResidVar + 0.08 * (resid * resid - onResidVar), 0.05, 400.0);
    final huber = resid.abs() <= 7.0 ? 1.0 : 7.0 / resid.abs();
    final weight = _clamp(durMin / 30.0, 0.25, 2.0);
    onModel.update(x, y, weight * huber);
  }

  void _trainOff(OpenWindow w, double durMin, double avgLevel, double rate) {
    final x = offFeatures(level: avgLevel, saver: w.saver, tempC: w.avgTemp);
    final y = _clamp(rate, -1.0, 25.0);
    final raw = offModel.dotX(x);
    final pred = _clamp(raw, kMinOffRate, kMaxOffRate);
    _pushScore(offScores, (y - pred).abs() / math.max(pred, 0.2));
    final resid = y - raw;
    offResidVar = _clamp(offResidVar + 0.08 * (resid * resid - offResidVar), 0.01, 100.0);
    final huber = resid.abs() <= 3.0 ? 1.0 : 3.0 / resid.abs();
    final weight = _clamp(durMin / 90.0, 0.2, 2.0);
    offModel.update(x, y, weight * huber);
  }

  void _pushScore(List<double> list, double score) {
    if (!score.isFinite) return;
    list.add(_clamp(score, 0.0, 5.0));
    if (list.length > 150) list.removeAt(0);
  }

  void _ensureSlot(String pkg) {
    var free = -1;
    for (var s = 0; s < kAppSlots; s++) {
      if (slotApp[s] == null) {
        free = s;
        break;
      }
    }
    if (free >= 0) {
      slotApp[free] = pkg;
      slotOf[pkg] = free;
      return;
    }
    var victim = -1;
    var victimObs = 1 << 30;
    for (final e in slotOf.entries) {
      final obs = appObs[e.key] ?? 0;
      if (obs < victimObs) {
        victimObs = obs;
        victim = e.value;
      }
    }
    final mine = appObs[pkg] ?? 0;
    if (victim < 0 || mine <= victimObs) return;
    final old = slotApp[victim];
    if (old != null) slotOf.remove(old);
    slotApp[victim] = pkg;
    slotOf[pkg] = victim;
    onModel.resetFeature(kAppSlotStart + victim);
  }

  // -------------------------------------------------------- forecast scoring

  void _addPending(PendingForecast f) {
    pending.add(f);
    _fcOutbox.add(f);
    if (pending.length > kMaxOpenWindows) {
      final dropped = pending.removeAt(0);
      _resOutbox.add(ResolutionUpdate(forecast: dropped, resolvedTs: f.ts, outcome: 'expired'));
    }
  }

  void _maybeLogDischargeForecast(TelemetrySample s) {
    if (!s.dischargingUnplugged || s.level <= 0) return;
    final key = s.screenOn ? 'on' : 'off';
    final fg = s.screenOn ? s.fg : null;
    final f = _dischargeForecast(
      ts: s.ts,
      level: s.level,
      screenOn: s.screenOn,
      fg: fg,
      brightness: s.brightness01,
      saver: s.saver,
      tempC: s.tempC,
    );
    if (f == null || !f.ready) return;
    final last = lastLogged[key];
    final due = last == null ||
        last.fg != fg ||
        last.ts > s.ts ||
        s.ts - last.ts >= kForecastEveryMs ||
        (s.level - last.level).abs() >= 3;
    if (!due) return;
    lastLogged[key] = LastLog(ts: s.ts, level: s.level, fg: fg);
    _addPending(PendingForecast(
      kind: key,
      ts: s.ts,
      level: s.level,
      fg: fg,
      screenOn: s.screenOn,
      predMs: f.predMs,
      loMs: f.loMs,
      hiMs: f.hiMs,
      rate: f.rate,
    ));
  }

  void _resolvePending(TelemetrySample s) {
    if (pending.isEmpty) return;
    final chargingNow = s.pluggedIn || s.charging || s.full;
    final keep = <PendingForecast>[];
    for (final f in pending) {
      if (f.ts >= s.ts) {
        keep.add(f);
        continue;
      }
      final elapsed = s.ts - f.ts;
      if (f.kind == 'charge') {
        if (s.charging || s.full) {
          if (s.level >= 100 || s.full) {
            _resolveCharge(f, s);
          } else if (elapsed > 12 * 3600 * 1000) {
            _expire(f, s.ts);
          } else {
            keep.add(f);
          }
        } else {
          _expire(f, s.ts);
        }
        continue;
      }
      if (chargingNow) {
        final drop = f.level - s.level;
        if (elapsed >= kMinResolveMs && drop >= 0.5) {
          _resolveDischarge(f, s, drop.toDouble());
        } else {
          _expire(f, s.ts);
        }
        continue;
      }
      if (elapsed < kMinResolveMs) {
        keep.add(f);
        continue;
      }
      final drop = f.level - s.level;
      if (drop >= 1.0) {
        _resolveDischarge(f, s, drop.toDouble());
      } else if (elapsed > 4 * 3600 * 1000) {
        _expire(f, s.ts);
      } else {
        keep.add(f);
      }
    }
    pending
      ..clear()
      ..addAll(keep);
  }

  void _resolveDischarge(PendingForecast f, TelemetrySample s, double drop) {
    final hours = (s.ts - f.ts) / 3600000.0;
    if (hours <= 0) return;
    final rate = drop / hours;
    final actualMs = (f.level / rate * 3600000.0).round();
    final err = f.predMs - actualMs;
    final covered = actualMs >= f.loMs && actualMs <= f.hiMs;
    accN++;
    accSumAbs += err.abs();
    if (covered) accCovered++;
    accRecent.add(AccuracyPoint(ts: s.ts, errorMs: err));
    if (accRecent.length > 400) accRecent.removeAt(0);
    final key = utcDayIndex(s.ts);
    final bucket = accDays[key] ?? [0, 0, 0];
    bucket[0] += 1;
    bucket[1] += err.abs().round();
    if (covered) bucket[2] += 1;
    accDays[key] = bucket;
    _resOutbox.add(ResolutionUpdate(
      forecast: f,
      resolvedTs: s.ts,
      outcome: 'resolved',
      actualMs: actualMs,
      errorMs: err,
      covered: covered,
    ));
  }

  void _resolveCharge(PendingForecast f, TelemetrySample s) {
    final actualMs = s.ts - f.ts;
    if (actualMs <= 0) return;
    final err = f.predMs - actualMs;
    final covered = actualMs >= f.loMs && actualMs <= f.hiMs;
    chargeAccN++;
    chargeAccSumAbs += err.abs();
    if (covered) chargeAccCovered++;
    _resOutbox.add(ResolutionUpdate(
      forecast: f,
      resolvedTs: s.ts,
      outcome: 'resolved',
      actualMs: actualMs,
      errorMs: err,
      covered: covered,
    ));
  }

  void _expire(PendingForecast f, int ts) {
    _resOutbox.add(ResolutionUpdate(forecast: f, resolvedTs: ts, outcome: 'expired'));
  }

  // ----------------------------------------------------------------- stream

  /// Feeds a batch of telemetry samples (chronological) into the engine.
  void processSamples(Iterable<TelemetrySample> samples) {
    for (final s in samples) {
      _processSample(s);
    }
  }

  void _processSample(TelemetrySample s) {
    if (s.ts <= 0) return;
    final prevTs = lastSampleTs;
    if (prevTs != null && s.ts < prevTs) return; // ignore out-of-order rows
    if (prevTs != null && s.ts == prevTs && lastId > 0 && s.id <= lastId) return;
    _resolvePending(s);
    _handleCharge(s);
    _handleWindows(s);
    _maybeLogDischargeForecast(s);
    lastSampleTs = s.ts;
    lastSampleLevel = s.level;
    lastSample = s;
    if (s.id > lastId) lastId = s.id;
    totalSamples++;
    telemetryDays.add(utcDayIndex(s.ts));
  }

  List<PendingForecast> takeForecastOutbox() {
    final out = List<PendingForecast>.of(_fcOutbox);
    _fcOutbox.clear();
    return out;
  }

  void bindForecastIds(List<PendingForecast> items, List<int> ids) {
    for (var i = 0; i < items.length && i < ids.length; i++) {
      items[i].dbId = ids[i];
    }
  }

  List<ResolutionUpdate> takeResolutionOutbox() {
    final out = List<ResolutionUpdate>.of(_resOutbox);
    _resOutbox.clear();
    return out;
  }

  // ------------------------------------------------------------ persistence

  Map<String, dynamic> toJson() => {
        'v': stateVersion,
        'lastId': lastId,
        'lastSampleTs': lastSampleTs,
        'lastSampleLevel': lastSampleLevel,
        'totalSamples': totalSamples,
        'on': onModel.toJson(),
        'off': offModel.toJson(),
        'appObs': appObs,
        'slotOf': slotOf,
        'slotApp': slotApp,
        'onScores': onScores,
        'offScores': offScores,
        'onResidVar': onResidVar,
        'offResidVar': offResidVar,
        'open': open?.toJson(),
        'lastSample': lastSample?.toJson(),
        'chargeRates': chargeRates,
        'chargeNs': chargeNs,
        'chargeSessionsStarted': chargeSessionsStarted,
        'chargeTrail': chargeTrail?.toJson(),
        'pending': pending.map((e) => e.toJson()).toList(),
        'lastLogged': lastLogged.map((k, v) => MapEntry(k, v.toJson())),
        'acc': {
          'n': accN,
          'sumAbs': accSumAbs,
          'covered': accCovered,
          'days': accDays.map((k, v) => MapEntry('$k', v)),
          'recent': accRecent.map((e) => e.toJson()).toList(),
          'chargeN': chargeAccN,
          'chargeSumAbs': chargeAccSumAbs,
          'chargeCovered': chargeAccCovered,
        },
        'days': telemetryDays.toList()..sort(),
      };

  factory LearningEngine.fromJson(Map<String, dynamic> j) {
    final e = LearningEngine();
    if ((j['v'] as num?)?.toInt() != stateVersion) return e;
    try {
      e.lastId = (j['lastId'] as num?)?.toInt() ?? 0;
      e.lastSampleTs = (j['lastSampleTs'] as num?)?.toInt();
      e.lastSampleLevel = (j['lastSampleLevel'] as num?)?.toInt();
      e.totalSamples = (j['totalSamples'] as num?)?.toInt() ?? 0;
      if (j['on'] is Map) {
        e.onModel = RlsModel.fromJson(
          Map<String, dynamic>.from(j['on'] as Map),
          priorVar: _onPriorVar,
          sigma2: kOnSigma2,
          lambda: kOnLambda,
        );
      }
      if (j['off'] is Map) {
        e.offModel = RlsModel.fromJson(
          Map<String, dynamic>.from(j['off'] as Map),
          priorVar: _offPriorVar,
          sigma2: kOffSigma2,
          lambda: kOffLambda,
        );
      }
      (j['appObs'] as Map?)?.forEach((k, v) => e.appObs[k.toString()] = (v as num).toInt());
      (j['slotOf'] as Map?)?.forEach((k, v) => e.slotOf[k.toString()] = (v as num).toInt());
      final sa = j['slotApp'] as List?;
      if (sa != null) {
        for (var i = 0; i < kAppSlots && i < sa.length; i++) {
          e.slotApp[i] = sa[i]?.toString();
        }
      }
      for (final v in (j['onScores'] as List?) ?? const []) {
        e.onScores.add((v as num).toDouble());
      }
      for (final v in (j['offScores'] as List?) ?? const []) {
        e.offScores.add((v as num).toDouble());
      }
      e.onResidVar = ((j['onResidVar'] as num?)?.toDouble() ?? 9.0).clamp(0.05, 400.0);
      e.offResidVar = ((j['offResidVar'] as num?)?.toDouble() ?? 4.0).clamp(0.01, 100.0);
      if (j['open'] is Map) {
        e.open = OpenWindow.fromJson(Map<String, dynamic>.from(j['open'] as Map));
      }
      if (j['lastSample'] is Map) {
        e.lastSample = TelemetrySample.fromJson(Map<String, dynamic>.from(j['lastSample'] as Map));
      }
      final cr = j['chargeRates'] as List?;
      if (cr != null && cr.length == 4) {
        for (var c = 0; c < 4; c++) {
          final row = cr[c] as List;
          for (var b = 0; b < 5 && b < row.length; b++) {
            final v = (row[b] as num).toDouble();
            if (v.isFinite && v > 0) e.chargeRates[c][b] = v;
          }
        }
      }
      final cn = j['chargeNs'] as List?;
      if (cn != null && cn.length == 4) {
        for (var c = 0; c < 4; c++) {
          final row = cn[c] as List;
          for (var b = 0; b < 5 && b < row.length; b++) {
            e.chargeNs[c][b] = (row[b] as num).toInt();
          }
        }
      }
      e.chargeSessionsStarted = (j['chargeSessionsStarted'] as num?)?.toInt() ?? 0;
      if (j['chargeTrail'] is Map) {
        e.chargeTrail = ChargeTrail.fromJson(Map<String, dynamic>.from(j['chargeTrail'] as Map));
      }
      for (final p in (j['pending'] as List?) ?? const []) {
        try {
          e.pending.add(PendingForecast.fromJson(Map<String, dynamic>.from(p as Map)));
        } catch (_) {}
      }
      (j['lastLogged'] as Map?)?.forEach((k, v) {
        try {
          e.lastLogged[k.toString()] = LastLog.fromJson(Map<String, dynamic>.from(v as Map));
        } catch (_) {}
      });
      final acc = j['acc'];
      if (acc is Map) {
        e.accN = (acc['n'] as num?)?.toInt() ?? 0;
        e.accSumAbs = (acc['sumAbs'] as num?)?.toDouble() ?? 0;
        e.accCovered = (acc['covered'] as num?)?.toInt() ?? 0;
        e.chargeAccN = (acc['chargeN'] as num?)?.toInt() ?? 0;
        e.chargeAccSumAbs = (acc['chargeSumAbs'] as num?)?.toDouble() ?? 0;
        e.chargeAccCovered = (acc['chargeCovered'] as num?)?.toInt() ?? 0;
        (acc['days'] as Map?)?.forEach((k, v) {
          final key = int.tryParse(k.toString());
          if (key == null) return;
          final list = (v as List).map((x) => (x as num).toInt()).toList();
          if (list.length == 3) e.accDays[key] = list;
        });
        for (final p in (acc['recent'] as List?) ?? const []) {
          try {
            e.accRecent.add(AccuracyPoint.fromJson(Map<String, dynamic>.from(p as Map)));
          } catch (_) {}
        }
        if (e.accRecent.length > 400) e.accRecent.removeRange(0, e.accRecent.length - 400);
      }
      for (final d in (j['days'] as List?) ?? const []) {
        e.telemetryDays.add((d as num).toInt());
      }
    } catch (_) {
      return LearningEngine();
    }
    return e;
  }

  factory LearningEngine.fromJsonString(String raw) {
    if (raw.trim().isEmpty) return LearningEngine();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return LearningEngine.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {}
    return LearningEngine();
  }

  String toJsonString() => jsonEncode(toJson());
}
