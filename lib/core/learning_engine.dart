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
// Exposure updates arrive every sample interval (30 s on, 120 s off), so no
// per-interval forgetting is applied: it would forget a third of the model
// in an hour. The regularising priors keep the fit stable instead.
const double kOnLambda = 1.0;
const double kOffLambda = 1.0;

const int kMinOnWindows = 8;
const int kMinOffWindows = 6;
const int kMinAppObs = 3;
const int kMinChargePoints = 20;
const int kChargePriorN = 2;
const int kForecastEveryMs = 15 * 60 * 1000;
const int kMinResolveMs = 15 * 60 * 1000;
const int kMaxOpenWindows = 45;
const int kProfilePriorPoints = 2;
const int kProfileCreatePoints = 6;
const double kProfileMatchLogTol = 0.35;
const int kMaxChargerProfiles = 12;
const double kMinOnRate = 0.35;
const double kMaxOnRate = 80.0;
const double kMaxAppExtra = 14.0;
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
    this.thetaMin,
    this.thetaMax,
  });

  final int dim;
  final List<double>? thetaMin;
  final List<double>? thetaMax;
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
    List<double>? thetaMin,
    List<double>? thetaMax,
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
      thetaMin: thetaMin,
      thetaMax: thetaMax,
    );
  }

  double dotX(List<double> x) => _dot(theta, x);

  /// One weighted observation `y ≈ θ·x`. Returns the pre-update residual.
  ///
  /// [lambda] overrides the forgetting factor for this update; exposure-based
  /// models apply forgetting proportionally to how much time an observation
  /// covers instead of once per tiny sample interval.
  double update(List<double> x, double y, double weight, {double? lambda}) {
    final lam = lambda ?? this.lambda;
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
    final denom = lam * sigma2 + weight * xpx;
    if (!(denom > 0) || !resid.isFinite) return resid;
    final k = List<double>.filled(d, 0.0);
    for (var i = 0; i < d; i++) {
      k[i] = px[i] * weight / denom;
    }
    for (var i = 0; i < d; i++) {
      theta[i] += k[i] * resid;
    }
    final inv = 1.0 / lam;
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
    final lo = thetaMin;
    final hi = thetaMax;
    if (lo != null && hi != null) {
      for (var i = 0; i < dim && i < lo.length && i < hi.length; i++) {
        theta[i] = _clamp(theta[i], lo[i], hi[i]);
      }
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
    List<double>? thetaMin,
    List<double>? thetaMax,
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
      thetaMin: thetaMin,
      thetaMax: thetaMax,
    );
  }
}

// ---------------------------------------------------------------------------
// Plain data carried by the engine
// ---------------------------------------------------------------------------

class ChargeTrail {
  ChargeTrail({
    required this.ts,
    required this.level,
    required this.plug,
    required this.boot,
    int? startTs,
    int? startLevel,
  })  : startTs = startTs ?? ts,
        startLevel = startLevel ?? level;

  int ts;
  int level;
  int plug;
  int boot;
  int startTs;
  int startLevel;

  double powerEwma = 0;
  double peakW = 0;
  double powerSum = 0;
  int powerSamples = 0;

  // Per-band observations of this session: sums of ms/% weighted by points.
  final List<double> sessionSum = List<double>.filled(5, 0);
  final List<int> sessionN = List<int>.filled(5, 0);

  int profileId = 0;

  int get observedPoints => sessionN.fold(0, (a, b) => a + b);
  double get avgW => powerSamples > 0 ? powerSum / powerSamples : 0;

  Map<String, dynamic> toJson() => {
        'ts': ts,
        'level': level,
        'plug': plug,
        'boot': boot,
        'startTs': startTs,
        'startLevel': startLevel,
        'powerEwma': powerEwma,
        'peakW': peakW,
        'powerSum': powerSum,
        'powerSamples': powerSamples,
        'sessionSum': sessionSum,
        'sessionN': sessionN,
        'profileId': profileId,
      };

  factory ChargeTrail.fromJson(Map<String, dynamic> j) {
    final t = ChargeTrail(
      ts: (j['ts'] as num).toInt(),
      level: (j['level'] as num).toInt(),
      plug: (j['plug'] as num).toInt(),
      boot: (j['boot'] as num?)?.toInt() ?? 0,
      startTs: (j['startTs'] as num?)?.toInt(),
      startLevel: (j['startLevel'] as num?)?.toInt(),
    );
    t.powerEwma = (j['powerEwma'] as num?)?.toDouble() ?? 0;
    t.peakW = (j['peakW'] as num?)?.toDouble() ?? 0;
    t.powerSum = (j['powerSum'] as num?)?.toDouble() ?? 0;
    t.powerSamples = (j['powerSamples'] as num?)?.toInt() ?? 0;
    final ss = j['sessionSum'] as List?;
    final sn = j['sessionN'] as List?;
    if (ss != null) {
      for (var b = 0; b < 5 && b < ss.length; b++) {
        final v = (ss[b] as num).toDouble();
        if (v.isFinite && v >= 0) t.sessionSum[b] = v;
      }
    }
    if (sn != null) {
      for (var b = 0; b < 5 && b < sn.length; b++) {
        t.sessionN[b] = math.max(0, (sn[b] as num).toInt());
      }
    }
    t.profileId = (j['profileId'] as num?)?.toInt() ?? 0;
    return t;
  }
}

/// A charger recognised by its speed signature (plug type, per-band charging
/// pace and measured battery-side watts). Users can give it a name.
class ChargerProfile {
  ChargerProfile({
    required this.id,
    required this.plug,
    this.name,
    List<double>? sumRates,
    List<int>? n,
    this.sessions = 0,
    this.firstTs = 0,
    this.lastTs = 0,
    this.peakW = 0,
    this.powerSum = 0,
    this.powerN = 0,
  })  : sumRates = sumRates ?? List<double>.filled(5, 0),
        n = n ?? List<int>.filled(5, 0);

  final int id;
  final int plug; // raw android plugged value
  String? name; // user-given, null = automatic
  final List<double> sumRates; // sum of observed ms/% weighted by points, per band
  final List<int> n; // observed points per band
  int sessions;
  int firstTs;
  int lastTs;
  double peakW; // highest measured battery-side watts
  double powerSum;
  int powerN;

  Map<String, dynamic> toJson() => {
        'id': id,
        'plug': plug,
        'name': name,
        'sumRates': sumRates,
        'n': n,
        'sessions': sessions,
        'firstTs': firstTs,
        'lastTs': lastTs,
        'peakW': peakW,
        'powerSum': powerSum,
        'powerN': powerN,
      };

  factory ChargerProfile.fromJson(Map<String, dynamic> j) {
    final p = ChargerProfile(
      id: (j['id'] as num).toInt(),
      plug: (j['plug'] as num?)?.toInt() ?? 0,
      name: j['name']?.toString(),
      sessions: (j['sessions'] as num?)?.toInt() ?? 0,
      firstTs: (j['firstTs'] as num?)?.toInt() ?? 0,
      lastTs: (j['lastTs'] as num?)?.toInt() ?? 0,
      peakW: (j['peakW'] as num?)?.toDouble() ?? 0,
      powerSum: (j['powerSum'] as num?)?.toDouble() ?? 0,
      powerN: (j['powerN'] as num?)?.toInt() ?? 0,
    );
    final sr = j['sumRates'] as List?;
    final nn = j['n'] as List?;
    if (sr != null) {
      for (var b = 0; b < 5 && b < sr.length; b++) {
        final v = (sr[b] as num).toDouble();
        if (v.isFinite && v >= 0) p.sumRates[b] = v;
      }
    }
    if (nn != null) {
      for (var b = 0; b < 5 && b < nn.length; b++) {
        p.n[b] = math.max(0, (nn[b] as num).toInt());
      }
    }
    return p;
  }
}

/// One completed charging session, kept so History can name the charger.
class ChargingSessionRecord {
  const ChargingSessionRecord({
    required this.startTs,
    required this.endTs,
    required this.plug,
    required this.profileId,
    required this.startLevel,
    required this.endLevel,
    required this.peakW,
    required this.avgW,
  });

  final int startTs;
  final int endTs;
  final int plug;
  final int profileId;
  final int startLevel;
  final int endLevel;
  final double peakW;
  final double avgW;

  Map<String, dynamic> toJson() => {
        'startTs': startTs,
        'endTs': endTs,
        'plug': plug,
        'profileId': profileId,
        'startLevel': startLevel,
        'endLevel': endLevel,
        'peakW': peakW,
        'avgW': avgW,
      };

  factory ChargingSessionRecord.fromJson(Map<String, dynamic> j) => ChargingSessionRecord(
        startTs: (j['startTs'] as num).toInt(),
        endTs: (j['endTs'] as num?)?.toInt() ?? 0,
        plug: (j['plug'] as num?)?.toInt() ?? 0,
        profileId: (j['profileId'] as num?)?.toInt() ?? 0,
        startLevel: (j['startLevel'] as num?)?.toInt() ?? 0,
        endLevel: (j['endLevel'] as num?)?.toInt() ?? 0,
        peakW: (j['peakW'] as num?)?.toDouble() ?? 0,
        avgW: (j['avgW'] as num?)?.toDouble() ?? 0,
      );
}

/// Live charging-session facts carried on a charging forecast.
class ChargeInfo {
  const ChargeInfo({
    required this.watts,
    required this.peakWatts,
    required this.pctPerMin,
    required this.profileId,
    required this.profileName,
    required this.userNamed,
    required this.matched,
    required this.profileLearned,
    required this.tier,
    required this.sessionPoints,
    required this.sessionGainPct,
    required this.sessionMinutes,
  });

  /// Recent battery-side power (watts, EWMA) while charging.
  final double? watts;
  final double? peakWatts;

  /// Observed gain per minute in the current session.
  final double? pctPerMin;
  final int? profileId;

  /// User name or automatic label of the matched charger profile.
  final String? profileName;
  final bool userNamed;
  final bool matched;

  /// True when the matched profile already has learned observations.
  final bool profileLearned;

  /// standard | fast | super | ultra | unknown
  final String tier;
  final int sessionPoints;
  final double? sessionGainPct;
  final double? sessionMinutes;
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
    this.charge,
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

  /// Charger, power and live-session facts (charging forecasts only).
  final ChargeInfo? charge;

  int get predictedAtMs => ts + predMs;
}

// ---------------------------------------------------------------------------
// The learning engine
// ---------------------------------------------------------------------------

/// On-device online learning engine for battery-life prediction.
///
/// It consumes the telemetry stream one sample at a time:
///  * every unplugged sample interval is exposure for the screen-on or
///    screen-off model — elapsed time is the exposure and the observed drop
///    in battery percent is the outcome — fitted with Bayesian recursive
///    least squares over baseline, brightness, saver, temperature and 32
///    per-app slots (no per-interval forgetting, regularising priors);
///  * charging samples train a per-plug, per-level-band charging curve;
///  * readiness-gated forecasts are logged, then scored against the realised
///    drain to maintain an adaptive conformal interval and accuracy stats.
///
/// The full state is plain JSON so weeks of learning survive restarts even
/// though raw telemetry keeps growing in SQLite.
class LearningEngine {
  LearningEngine();

  static const int stateVersion = 4;

  static final List<double> _onPriorVar = [
    484.0, // intercept (std 22 %/h)
    100.0, // brightness
    64.0, // saver
    64.0, // level
    100.0, // temperature
    64.0, // other app
    ...List<double>.filled(kAppSlots, 9.0), // per-app (std 3 %/h)
  ];
  static final List<double> _offPriorVar = [
    64.0, // intercept (std 8 %/h)
    16.0, // saver
    36.0, // level
    36.0, // temperature
  ];

  static final List<double> _onThetaMin = [
    0.0, // baseline
    -60.0, -60.0, -60.0, -60.0, -60.0,
    ...List<double>.filled(kAppSlots, -kMaxAppExtra),
  ];
  static final List<double> _onThetaMax = [
    kMaxOnRate, // baseline
    60.0, 60.0, 60.0, 60.0, 60.0,
    ...List<double>.filled(kAppSlots, kMaxAppExtra),
  ];

  RlsModel onModel = RlsModel.fresh(
    priorVar: _onPriorVar,
    sigma2: kOnSigma2,
    lambda: kOnLambda,
    thetaMin: _onThetaMin,
    thetaMax: _onThetaMax,
  );
  RlsModel offModel = RlsModel.fresh(priorVar: _offPriorVar, sigma2: kOffSigma2, lambda: kOffLambda);

  final Map<String, int> appObs = {};
  final Map<String, int> slotOf = {};
  final List<String?> slotApp = List<String?>.filled(kAppSlots, null);
  final List<double> onScores = [];
  final List<double> offScores = [];
  final List<double> onQNeed = [];
  final List<double> offQNeed = [];

  /// EWMA of squared one-step residuals (%/h)² used for predictive intervals.
  double onResidVar = 9.0;
  double offResidVar = 4.0;

  // Exposure counters: number of level-drop readings each model has seen,
  // and rolling calibration buckets (exposure ms, observed drop, predicted
  // drop) used to measure real accuracy and predictive variance.
  int onDrops = 0;
  int offDrops = 0;
  double calOnMs = 0;
  double calOnDrop = 0;
  double calOnPred = 0;
  double calOffMs = 0;
  double calOffDrop = 0;
  double calOffPred = 0;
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
  final List<ChargerProfile> profiles = [];
  int nextProfileId = 1;
  final List<double> chargeScores = [];
  final List<ChargingSessionRecord> chargerSessions = [];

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

  int get onWindows => onDrops;
  int get offWindows => offDrops;
  int get chargeLearnedPoints {
    var pts = 0;
    for (var c = 0; c < 4; c++) {
      for (var b = 0; b < 5; b++) {
        pts += math.max(0, chargeNs[c][b] - kChargePriorN);
      }
    }
    return pts;
  }

  bool get dischargeReady => onDrops >= kMinOnWindows || offDrops >= kMinOffWindows;

  // The 80% range is [pred/(1+q), pred/(1-q)]. Each scored forecast records
  // the smallest q that would have covered its outcome, and the conformal
  // quantile is the 80th percentile of those needs, so the range adapts to
  // what actually happened rather than to the model's own optimism.
  double get qOn => _quantile(onQNeed, 0.35);
  double get qOff => _quantile(offQNeed, 0.3);

  double _quantile(List<double> scores, double fallback) {
    if (scores.length < 10) return fallback;
    final s = List<double>.of(scores)..sort();
    final idx = (0.85 * (s.length - 1)).round().clamp(0, s.length - 1);
    return _clamp(s[idx], 0.08, 0.85);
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
    // Level is deliberately not a feature: in drop-event learning the level
    // only changes on a drop, which would let the model explain drops by
    // level alone. Level is used when integrating the ETA instead.
    x[3] = 0.0;
    x[4] = _clamp((tempC - 30.0) / 10.0, -3.0, 3.0);
    final slot = fg == null ? null : slotOf[fg];
    if (slot != null) {
      x[kAppSlotStart + slot] = 1.0;
    }
    return x;
  }

  List<double> offFeatures({required double level, required bool saver, required double tempC}) {
    return [
      1.0,
      saver ? 1.0 : 0.0,
      0.0, // see onFeatures: level is not a drain-rate feature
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
      if (entry.value < 6) continue;
      final slot = slotOf[entry.key];
      if (slot == null) continue;
      final extra = _clamp(onModel.theta[kAppSlotStart + slot], -kMaxAppExtra, kMaxAppExtra);
      if (!extra.isFinite) continue;
      out.add(AppEffect(
        pkg: entry.key,
        windows: entry.value,
        extraPctPerHour: extra,
        totalPctPerHour: _clamp(base + extra, kMinOnRate, kMaxOnRate),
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
      final ready = onDrops >= kMinOnWindows;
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
          windows: onDrops,
          windowsNeeded: kMinOnWindows,
        );
      }
      final eta = _onEtaMs(level.toDouble(), brightness, saver, tempC, fg);
      int? idleMs;
      int? idleLo;
      int? idleHi;
      double? idleRate;
      if (offDrops >= kMinOffWindows) {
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
        windows: onDrops,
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
    final ready = offDrops >= kMinOffWindows;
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
        windows: offDrops,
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
      windows: offDrops,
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
      final ct = chargeTrail;
      final t = (ct != null &&
              plugCategory(ct.plug) == plugCategory(snap.plugged) &&
              now - ct.ts <= 25 * 60 * 1000)
          ? ct
          : null;
      final bands = effectiveChargeBands(snap.plugged, trail: t);
      final ms = msForBands(bands, snap.percent.toDouble());
      final p = t != null && t.profileId != 0 ? profileById(t.profileId) : null;
      final profileHasData = p != null && _profilePoints(p) > 0;
      final learned = chargeLearnedPoints;
      final observed = t?.observedPoints ?? 0;
      final ready = snap.percent < 100 &&
          (learned >= kMinChargePoints || profileHasData || observed >= kProfileCreatePoints);
      final q = _chargeUncertainty(t);
      double? watts;
      if (t != null && t.powerSamples > 0) {
        watts = t.powerEwma > 0 ? t.powerEwma : t.avgW;
      }
      double? pctPerMin;
      if (t != null) {
        final elapsedMin = (t.ts - t.startTs) / 60000.0;
        final gained = t.level - t.startLevel;
        if (elapsedMin >= 0.5 && gained > 0) pctPerMin = gained / elapsedMin;
      }
      final profileWatts = p != null && p.powerN > 0 ? p.powerSum / p.powerN : null;
      final info = ChargeInfo(
        watts: watts,
        peakWatts: t != null && t.powerSamples > 0
            ? t.peakW
            : (p != null && p.powerN > 0 ? p.peakW : null),
        pctPerMin: pctPerMin,
        profileId: p?.id,
        profileName: p == null ? null : chargerDisplayName(p),
        userNamed: p?.name != null && p!.name!.trim().isNotEmpty,
        matched: p != null,
        profileLearned: profileHasData,
        tier: chargeTierForWatts(watts ?? profileWatts),
        sessionPoints: observed,
        sessionGainPct: t == null ? null : (t.level - t.startLevel).toDouble(),
        sessionMinutes: t == null ? null : (t.ts - t.startTs) / 60000.0,
      );
      return LearningForecast(
        kind: 'charge',
        ready: ready,
        charged: true,
        ts: now,
        level: snap.percent,
        screenOn: ls?.screenOn ?? true,
        fg: ls?.fg,
        predMs: ms,
        loMs: (ms * (1 - q)).round(),
        hiMs: (ms * (1 + q)).round(),
        rate: 0,
        q: q,
        windows: learned,
        windowsNeeded: kMinChargePoints,
        chargeSessions: chargeSessionsStarted,
        charge: info,
      );
    }
    if (!snap.onBattery) return null;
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

  /// Speed tier from measured battery-side watts.
  static String chargeTierForWatts(double? watts) {
    if (watts == null || watts <= 0) return 'unknown';
    if (watts < 10) return 'standard';
    if (watts < 30) return 'fast';
    if (watts < 60) return 'super';
    return 'ultra';
  }

  ChargerProfile? profileById(int id) {
    for (final p in profiles) {
      if (p.id == id) return p;
    }
    return null;
  }

  double _profilePoints(ChargerProfile p) {
    var n = 0;
    for (final v in p.n) {
      n += v;
    }
    return n.toDouble();
  }

  String autoChargerName(ChargerProfile p) {
    // A profile created during the current session has no finalised power
    // stats yet; use the live smoothed watts. Name from typical (mean)
    // power, not a single high sample at plug-in, which can be spiky.
    final live = chargeTrail != null && chargeTrail!.profileId == p.id && p.id != 0 ? chargeTrail : null;
    final watts = p.powerN > 0
        ? p.powerSum / p.powerN
        : (live != null && live.powerSamples > 0 ? live.avgW : 0.0);
    final tier = chargeTierForWatts(watts);
    final base = switch (tier) {
      'standard' => 'Standard charger',
      'fast' => 'Fast charger',
      'super' => 'Super-fast charger',
      'ultra' => 'Ultra-fast charger',
      _ => p.plug == BbPlugged.usb
          ? 'USB charger'
          : (p.plug == BbPlugged.wireless ? 'Wireless charger' : 'Cable charger'),
    };
    if (watts > 0) return '$base · ~${watts.round()} W';
    return base;
  }

  String chargerDisplayName(ChargerProfile p) {
    final n = p.name?.trim();
    return (n != null && n.isNotEmpty) ? n : autoChargerName(p);
  }

  /// Hierarchical band rate for a charger profile: plug-type model blended
  /// with the profile's own observations (prior weight [kProfilePriorPoints]).
  double profileBandRate(ChargerProfile p, int b) {
    final base = chargeRates[plugCategory(p.plug)][b];
    final n = p.n[b];
    if (n <= 0) return base;
    final obsAvg = p.sumRates[b] / n;
    return (base * kProfilePriorPoints + obsAvg * n) / (kProfilePriorPoints + n);
  }

  List<double> profileBands(ChargerProfile p) => [for (var b = 0; b < 5; b++) profileBandRate(p, b)];

  /// Sum of band rates for the percentage points from [level] to 100.
  int msForBands(List<double> bands, double level) {
    if (level >= 100) return 0;
    var ms = 0.0;
    for (var p = level.floor(); p < 100; p++) {
      ms += bands[bandFor(p)];
    }
    return math.max(0, ms.round());
  }

  /// Effective milliseconds per percentage point for each of the five level
  /// bands on [plug]. Three layers, each shrinking toward the one below:
  ///   plug-type model → matched charger profile → pace of this session.
  /// The live layer scales the whole taper curve to what the current session
  /// is delivering (temperature, screen state) and blends observed bands.
  List<double> effectiveChargeBands(int plug, {ChargeTrail? trail, bool useTrail = true}) {
    final cat = plugCategory(plug);
    final base = [for (var b = 0; b < 5; b++) chargeRates[cat][b]];
    final t = useTrail ? (trail ?? chargeTrail) : null;
    if (t == null || plugCategory(t.plug) != cat) return base;
    final p = t.profileId != 0 ? profileById(t.profileId) : null;
    final curve = p != null ? profileBands(p) : base;
    if (t.observedPoints <= 0) return curve;
    var obsSum = 0.0;
    var predSum = 0.0;
    for (var b = 0; b < 5; b++) {
      final n = t.sessionN[b];
      if (n > 0) {
        obsSum += t.sessionSum[b];
        predSum += curve[b] * n;
      }
    }
    if (predSum <= 0) return curve;
    final rawFactor = obsSum / predSum;
    final w = t.observedPoints / (t.observedPoints + 4.0);
    // A charger with completed sessions is trusted to stay within normal
    // temperature/cable variation; an unknown or brand-new charger may be
    // far slower or faster than the fallback curve, so allow a wider range.
    final reliable = p != null && p.sessions > 0;
    final factor = _clamp(1.0 + (rawFactor - 1.0) * w, reliable ? 0.55 : 0.35, reliable ? 1.8 : 3.5);
    final out = List<double>.filled(5, 0.0);
    for (var b = 0; b < 5; b++) {
      final scaled = curve[b] * factor;
      final n = t.sessionN[b];
      if (n > 0) {
        final obsAvg = t.sessionSum[b] / n;
        final wb = n / (n + 2.0);
        out[b] = _clamp(scaled * (1 - wb) + obsAvg * wb, 5000.0, 600000.0);
      } else {
        out[b] = _clamp(scaled, 5000.0, 600000.0);
      }
    }
    return out;
  }

  /// Renames a charger profile. A blank name returns to the automatic label.
  bool renameCharger(int id, String name) {
    final p = profileById(id);
    if (p == null) return false;
    final t = name.trim();
    p.name = t.isEmpty ? null : (t.length > 40 ? t.substring(0, 40) : t);
    return true;
  }

  /// Display name of the charger used by a History session, if recognised.
  String? chargerNameForSession(int startTsMs) {
    for (final s in chargerSessions.reversed) {
      if ((s.startTs - startTsMs).abs() <= 120000) {
        if (s.profileId == 0) return null;
        final p = profileById(s.profileId);
        if (p != null) return chargerDisplayName(p);
      }
    }
    return null;
  }

  /// Learned (and prior-blended) milliseconds needed to reach 100% from
  /// [level] on the given plug type, using only the plug-level model.
  int chargeMsToFull(int plug, double level) {
    if (level >= 100) return 0;
    final cat = plugCategory(plug);
    var ms = 0.0;
    for (var p = level.floor(); p < 100; p++) {
      ms += chargeRates[cat][bandFor(p)];
    }
    return math.max(0, ms.round());
  }

  int profileMsToFull(ChargerProfile p, double level) => msForBands(profileBands(p), level);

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

  double? _sampleWatts(TelemetrySample s) {
    final c = s.currentMa;
    final mv = normalizeVoltageMv(s.voltageMv);
    if (c == null || mv <= 0) return null;
    final ma = c.abs();
    if (ma <= 0 || ma > 30000) return null;
    final w = (mv / 1000.0) * (ma / 1000.0);
    if (!w.isFinite || w < 0.2 || w > 300.0) return null;
    return w;
  }

  void _recordChargePower(ChargeTrail t, TelemetrySample s) {
    final w = _sampleWatts(s);
    if (w == null) return;
    t.powerSamples++;
    t.powerSum += w;
    if (w > t.peakW) t.peakW = w;
    t.powerEwma = t.powerEwma <= 0 ? w : t.powerEwma + 0.35 * (w - t.powerEwma);
  }

  void _learnSessionSegment(ChargeTrail t, int fromLevel, int toLevel, double dtMs) {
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
      t.sessionSum[b] += obs * pts;
      t.sessionN[b] += pts;
    }
  }

  double? _matchDistance(ChargerProfile p, ChargeTrail t) {
    var weighted = 0.0;
    var wsum = 0.0;
    for (var b = 0; b < 5; b++) {
      final n = t.sessionN[b];
      if (n <= 0) continue;
      final obs = t.sessionSum[b] / n;
      final pred = profileBandRate(p, b);
      if (obs <= 0 || pred <= 0) continue;
      weighted += (math.log(obs / pred)).abs() * n;
      wsum += n;
    }
    if (wsum <= 0) return null;
    var dist = weighted / wsum;
    if (t.powerSamples > 0 && p.powerN > 0) {
      final ow = t.avgW;
      final pw = p.powerSum / p.powerN;
      if (ow > 0 && pw > 0) dist = 0.7 * dist + 0.3 * (math.log(ow / pw)).abs();
    }
    return dist;
  }

  void _resolveChargerMatch(ChargeTrail t, TelemetrySample s) {
    if (t.profileId != 0) return;
    final obsPts = t.observedPoints;
    if (obsPts < 2 && t.powerSamples < 2) return;
    ChargerProfile? best;
    var bestD = double.infinity;
    for (final p in profiles) {
      if (plugCategory(p.plug) != plugCategory(t.plug)) continue;
      if (_profilePoints(p) < 4) continue;
      final d = _matchDistance(p, t);
      if (d != null && d < bestD) {
        bestD = d;
        best = p;
      }
    }
    if (best != null) {
      if (bestD <= kProfileMatchLogTol || (obsPts >= kProfileCreatePoints && bestD <= 0.5)) {
        t.profileId = best.id;
        return;
      }
    }
    if (obsPts >= kProfileCreatePoints) {
      _createProfileFor(t);
    }
  }

  void _createProfileFor(ChargeTrail t) {
    if (profiles.length >= kMaxChargerProfiles) {
      ChargerProfile? weakest;
      var weakestScore = 1 << 30;
      for (final p in profiles) {
        if (p.id == t.profileId) continue;
        final score = p.sessions * 1000 + _profilePoints(p).round();
        if (score < weakestScore) {
          weakestScore = score;
          weakest = p;
        }
      }
      if (weakest != null) profiles.remove(weakest);
    }
    final np = ChargerProfile(
      id: nextProfileId++,
      plug: t.plug,
      firstTs: t.startTs,
      lastTs: t.ts,
    );
    profiles.add(np);
    t.profileId = np.id;
  }

  void _finalizeChargeSession(ChargeTrail t) {
    if (t.observedPoints <= 0) return;
    final p = t.profileId != 0 ? profileById(t.profileId) : null;
    if (p != null) {
      for (var b = 0; b < 5; b++) {
        final n = t.sessionN[b];
        if (n > 0) {
          p.sumRates[b] += t.sessionSum[b];
          p.n[b] = math.min(p.n[b] + n, 240);
        }
      }
      p.sessions++;
      p.firstTs = p.firstTs == 0 ? t.startTs : math.min(p.firstTs, t.startTs);
      p.lastTs = math.max(p.lastTs, t.ts);
      if (t.powerSamples > 0) {
        p.peakW = math.max(p.peakW, t.peakW);
        p.powerSum += t.powerSum;
        p.powerN += t.powerSamples;
      }
    }
    chargerSessions.add(ChargingSessionRecord(
      startTs: t.startTs,
      endTs: t.ts,
      plug: t.plug,
      profileId: t.profileId,
      startLevel: t.startLevel,
      endLevel: t.level,
      peakW: t.peakW,
      avgW: t.avgW,
    ));
    if (chargerSessions.length > 80) {
      chargerSessions.removeRange(0, chargerSessions.length - 80);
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
          final dt = (s.ts - t.ts).toDouble();
          _learnChargeSegment(s.plugged, t.level, s.level, dt);
          _learnSessionSegment(t, t.level, s.level, dt);
        }
        _recordChargePower(t, s);
        t.ts = s.ts;
        t.level = s.level;
        _resolveChargerMatch(t, s);
      } else {
        if (t != null) _finalizeChargeSession(t);
        final nt = ChargeTrail(
          ts: s.ts,
          level: s.level,
          plug: s.plugged,
          boot: s.boot,
          startTs: s.ts,
          startLevel: s.level,
        );
        chargeTrail = nt;
        chargeSessionsStarted++;
        _recordChargePower(nt, s);
        _resolveChargerMatch(nt, s);
      }
      if (s.level < 100) {
        _maybeLogChargeForecast(s);
      }
    } else {
      final t = chargeTrail;
      if (t != null) _finalizeChargeSession(t);
      chargeTrail = null;
    }
  }

  double _chargeUncertainty(ChargeTrail? t) {
    final q = _quantile(chargeScores, 0.2);
    final p = t != null && t.profileId != 0 ? profileById(t.profileId) : null;
    double bump;
    if (t == null) {
      bump = 0.22;
    } else if (p != null && p.sessions > 0) {
      bump = 0.10;
    } else {
      bump = 0.2;
    }
    if (t != null && t.observedPoints >= 6) bump = math.min(bump, 0.14);
    return _clamp(math.max(math.max(q, bump), 0.08), 0.08, 0.6);
  }

  void _maybeLogChargeForecast(TelemetrySample s) {
    final t = chargeTrail;
    final enough = chargeLearnedPoints >= kMinChargePoints ||
        (t != null && t.observedPoints >= kProfileCreatePoints);
    if (!enough) return;
    final last = lastLogged['charge'];
    final due = last == null ||
        last.plug != s.plugged ||
        last.ts > s.ts ||
        s.ts - last.ts >= 10 * 60 * 1000 ||
        (s.level - last.level) >= 10 ||
        (last.level - s.level) >= 3;
    if (!due) return;
    final bands = effectiveChargeBands(s.plugged, trail: t);
    final ms = msForBands(bands, s.level.toDouble());
    final q = _chargeUncertainty(t);
    lastLogged['charge'] = LastLog(ts: s.ts, level: s.level, plug: s.plugged);
    _addPending(PendingForecast(
      kind: 'charge',
      ts: s.ts,
      level: s.level,
      fg: null,
      screenOn: s.screenOn,
      predMs: ms,
      loMs: (ms * (1 - q)).round(),
      hiMs: (ms * (1 + q)).round(),
      rate: 0,
      plug: s.plugged,
    ));
  }

  // ------------------------------------------------------ exposure model

  /// One telemetry interval of exposure to the screen-on or screen-off model.
  ///
  /// Each sample interval contributes its elapsed time as exposure and the
  /// battery drop observed in it as the outcome. Fitting drop/time against
  /// the context features over every interval (including the many zero-drop
  /// 30-second intervals) avoids the 1% rounding bias that short windows
  /// have: a drop of 1% after 5 minutes is simply one more outcome among the
  /// intervals of the same context, and the weights are proportional to
  /// exposure, so the fitted rate is an unbiased sample-weighted rate.
  void _handleIntervals(TelemetrySample s) {
    final last = lastSample;
    if (last == null || s.ts <= last.ts) return;
    if (!(last.dischargingUnplugged && s.dischargingUnplugged)) return;
    if (last.boot != s.boot) return;
    final dtMs = s.ts - last.ts;
    final maxGapMs = last.screenOn ? 10 * 60 * 1000 : 75 * 60 * 1000;
    if (dtMs > maxGapMs) return;
    final dtH = dtMs / 3600000.0;
    var drop = last.level - s.level;
    if (drop < 0) drop = 0; // level rose while unplugged: ignore

    if (last.screenOn) {
      if (drop > 0) {
        onDrops++;
        final pkg = last.fg;
        if (pkg != null && pkg.isNotEmpty) {
          final c = (appObs[pkg] ?? 0) + 1;
          appObs[pkg] = c;
          if (!slotOf.containsKey(pkg) && c >= kMinAppObs) _ensureSlot(pkg);
        }
      }
      final x = onFeatures(
        level: last.level.toDouble(),
        brightness: last.brightness01,
        saver: last.saver,
        tempC: last.tempC,
        fg: last.fg,
      );
      final pred = _clamp(onModel.dotX(x), kMinOnRate, kMaxOnRate);
      var w = dtH * 12.0;
      if (w > 0) {
        final y = _clamp(drop / dtH, 0.0, 120.0);
        final countResid = drop - pred * dtH;
        if (countResid.abs() > 3.0) w *= 3.0 / countResid.abs();
        onModel.update(x, y, w, lambda: 1.0);
      }
      calOnMs += dtMs;
      calOnDrop += drop;
      calOnPred += pred * dtH;
      if (calOnMs >= 15 * 60 * 1000) {
        _scoreBucket(
          on: true,
          exposureMs: calOnMs,
          drop: calOnDrop,
          predDrop: calOnPred,
        );
        calOnMs = 0;
        calOnDrop = 0;
        calOnPred = 0;
      }
    } else {
      if (drop > 0) offDrops++;
      final x = offFeatures(level: last.level.toDouble(), saver: last.saver, tempC: last.tempC);
      final pred = _clamp(offModel.dotX(x), kMinOffRate, kMaxOffRate);
      var w = dtH * 6.0;
      if (w > 0) {
        final y = _clamp(drop / dtH, 0.0, 25.0);
        final countResid = drop - pred * dtH;
        if (countResid.abs() > 3.0) w *= 3.0 / countResid.abs();
        offModel.update(x, y, w, lambda: 1.0);
      }
      calOffMs += dtMs;
      calOffDrop += drop;
      calOffPred += pred * dtH;
      if (calOffMs >= 60 * 60 * 1000) {
        _scoreBucket(
          on: false,
          exposureMs: calOffMs,
          drop: calOffDrop,
          predDrop: calOffPred,
        );
        calOffMs = 0;
        calOffDrop = 0;
        calOffPred = 0;
      }
    }
  }

  /// Scores a calibration bucket against the rate the model predicted while
  /// it filled, feeding the conformal quantile and the residual variance.
  void _scoreBucket({
    required bool on,
    required double exposureMs,
    required double drop,
    required double predDrop,
  }) {
    final hours = exposureMs / 3600000.0;
    if (hours <= 0) return;
    final actualRate = drop / hours;
    final predRate = predDrop / hours;
    final base = on ? math.max(predRate, 0.5) : math.max(predRate, 0.2);
    _pushScore(on ? onScores : offScores, (actualRate - predRate).abs() / base);
    final resid = actualRate - predRate;
    if (on) {
      onResidVar = _clamp(onResidVar + 0.06 * (resid * resid - onResidVar), 1.0, 400.0);
    } else {
      offResidVar = _clamp(offResidVar + 0.06 * (resid * resid - offResidVar), 0.05, 100.0);
    }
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
      // A screen-on forecast is conditional on the screen staying on; once
      // the screen goes off the premise has ended, so it is not scored
      // against a completely different standby regime.
      if (f.kind == 'on' && !s.screenOn) {
        _expire(f, s.ts);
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
    if (actualMs > 0) {
      final need = f.predMs >= actualMs
          ? (f.predMs / actualMs - 1.0)
          : (1.0 - f.predMs / actualMs);
      final list = f.screenOn ? onQNeed : offQNeed;
      list.add(_clamp(need, 0.0, 2.0));
      if (list.length > 200) list.removeAt(0);
    }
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
    chargeScores.add(_clamp(err.abs() / actualMs, 0.0, 3.0));
    if (chargeScores.length > 100) chargeScores.removeAt(0);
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
    _handleIntervals(s);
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
        'onQNeed': onQNeed,
        'offQNeed': offQNeed,
        'onResidVar': onResidVar,
        'offResidVar': offResidVar,
        'drops': {'on': onDrops, 'off': offDrops},
        'cal': {
          'onMs': calOnMs,
          'onDrop': calOnDrop,
          'onPred': calOnPred,
          'offMs': calOffMs,
          'offDrop': calOffDrop,
          'offPred': calOffPred,
        },
        'lastSample': lastSample?.toJson(),
        'chargeRates': chargeRates,
        'chargeNs': chargeNs,
        'chargeSessionsStarted': chargeSessionsStarted,
        'chargeTrail': chargeTrail?.toJson(),
        'profiles': profiles.map((e) => e.toJson()).toList(),
        'nextProfileId': nextProfileId,
        'chargeScores': chargeScores,
        'chargerSessions': chargerSessions.map((e) => e.toJson()).toList(),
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
          thetaMin: _onThetaMin,
          thetaMax: _onThetaMax,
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
      for (final v in (j['onQNeed'] as List?) ?? const []) {
        e.onQNeed.add((v as num).toDouble());
      }
      for (final v in (j['offQNeed'] as List?) ?? const []) {
        e.offQNeed.add((v as num).toDouble());
      }
      e.onResidVar = ((j['onResidVar'] as num?)?.toDouble() ?? 9.0).clamp(0.05, 400.0);
      e.offResidVar = ((j['offResidVar'] as num?)?.toDouble() ?? 4.0).clamp(0.01, 100.0);
      final drops = j['drops'];
      if (drops is Map) {
        e.onDrops = (drops['on'] as num?)?.toInt() ?? 0;
        e.offDrops = (drops['off'] as num?)?.toInt() ?? 0;
      }
      final cal = j['cal'];
      if (cal is Map) {
        e.calOnMs = (cal['onMs'] as num?)?.toDouble() ?? 0;
        e.calOnDrop = (cal['onDrop'] as num?)?.toDouble() ?? 0;
        e.calOnPred = (cal['onPred'] as num?)?.toDouble() ?? 0;
        e.calOffMs = (cal['offMs'] as num?)?.toDouble() ?? 0;
        e.calOffDrop = (cal['offDrop'] as num?)?.toDouble() ?? 0;
        e.calOffPred = (cal['offPred'] as num?)?.toDouble() ?? 0;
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
      for (final pr in (j['profiles'] as List?) ?? const []) {
        try {
          e.profiles.add(ChargerProfile.fromJson(Map<String, dynamic>.from(pr as Map)));
        } catch (_) {}
      }
      e.nextProfileId = (j['nextProfileId'] as num?)?.toInt() ??
          (e.profiles.isEmpty ? 1 : e.profiles.map((p) => p.id).reduce(math.max) + 1);
      for (final v in (j['chargeScores'] as List?) ?? const []) {
        e.chargeScores.add((v as num).toDouble());
      }
      for (final cs in (j['chargerSessions'] as List?) ?? const []) {
        try {
          e.chargerSessions.add(ChargingSessionRecord.fromJson(Map<String, dynamic>.from(cs as Map)));
        } catch (_) {}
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
