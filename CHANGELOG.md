# Changelog

## 14.1.0 — chargers, live watts and accurate charging time

Charging is now learned per charger and the charging screen shows what the
phone is actually pulling.

### New

- **Charger profiles**: every charging session is fingerprinted by plug type,
  per-band pace and measured battery-side watts. Sessions cluster into saved
  chargers (e.g. "Fast charger · ~22 W"); new chargers are created
  automatically after a few percent of charge, matched within a few samples on
  later plug-ins, and can be renamed ("My 67W Realme", "Office 18W"). Up to 12
  chargers are kept; names and curves persist in the engine state.
- **Live charger card on the dashboard** while charging: charger name or
  "Identifying charger…", measured watts into the battery, %/min, peak watts,
  session gain, and a speed tier pill (Standard <10 W, Fast 10–30 W, Super fast
  30–60 W, Ultra fast 60 W+), with a one-tap Name action.
- **Speed-coloured charging animation**: the gauge gradient and pulse speed
  follow the measured tier — standard (blue, slow pulse), fast (mint→lime),
  super fast (lime→amber, faster), ultra fast (amber→coral, fastest). Colour
  reflects measured battery-side power, not the charger's advertised rating.
- **Three-layer time-to-full estimate**: the learned plug-type curve, shrunk
  toward the matched charger profile's own learned taper, then scaled to the
  current session's observed pace and blended with bands already observed in
  this session. A slow or hot session stretches the ETA; a charger far off the
  learned curve is handled as a new/unproven charger with a wider live
  adaptation range instead of being forced into the old curve.
- **Adaptive charging range**: 80% ranges for charge forecasts now come from
  scored completed-charge forecasts plus a confidence bump while a charger is
  still unproven, so the range narrows as chargers learn.
- **Brain → Charging** now shows the live session block (watts, %/min,
  session gain, tier), saved chargers with learned 0–50 / 50–80 / 80–100%
  times and rename controls, plus the plug-type fallback curves. The "Why this
  estimate" card for charging shows the live effective taper by band.
- **History** labels charging sessions with the recognised charger name.
- **Charging cadence**: the background monitor samples every 30 s while
  charging even with the screen off (previously 2 min), feeding fresher watts
  and pace into the profile and ETA.

### Under the hood

- Engine: `ChargerProfile`, `ChargeTrail` per-session observations and power
  stats, `ChargeInfo` on charging forecasts, `ChargingSessionRecord` history,
  hierarchical band blending, charger matching/creation, conformal charge
  scores, full JSON persistence of profiles and active trail.
- Native: charging-aware telemetry interval in `MonitorService`.
- Screens & dialogs: `charger_dialogs.dart` (tier colours, gauge style, rename
  dialog), dashboard charger card, tier-coloured `BatteryGauge` with adjustable
  pulse.
- 93 unit, controller and widget tests; emulator flow now also verifies a
  seeded charger learn → match → live-watts → dashboard charger card sequence
  (`CHARGE_OK`, measured 22.0 W, ETA 30.7 min against a 30.7 min true remaining
  time from 60%, 22 frames total). Green run:
  https://github.com/vsriaravindan/Battery-Indicator-Pro/actions/runs/52318702449
- Also adds `colorMode` to the activity's `configChanges`: a system dynamic-colour
  change no longer recreates MainActivity (which killed a running test/UI
  isolate and could interrupt an in-progress charging session UI).

## 14.0.0 — BatteryBrain

On-device learning engine that predicts remaining battery time from how this
phone is actually used. No account, network or cloud — everything runs on the
phone.

### New

- **BatteryBrain tab** with a learned forecast: time left (or time to full),
  an 80% likely range, a confidence label and what the phone is doing right now
  (screen on with which app, or standby).
- **Telemetry recorder** in the background monitor: one lightweight sample
  every 30 s with the screen on and every 2 min with it off — level, current,
  temperature, screen state, brightness, network, battery saver, doze and the
  foreground app. Triggered immediately on screen on/off.
- **App usage learning** through Android's usage access (the same source
  Digital Wellbeing uses): foreground sessions, per-app screen time for today /
  7 days / 30 days, and an estimated drain rate per app while it is in front.
- **Hybrid prediction engine** (pure Dart, unit-tested):
  - screen-on model: Bayesian recursive least squares with exponential
    forgetting over baseline, brightness, battery saver, charge level,
    temperature and per-app effects (up to 32 apps with hierarchical shrinkage
    and slot eviction);
  - screen-off model: learned standby drain;
  - per-plug charging curve across five level bands (AC, USB, wireless, other);
  - robust Huber weighting, outlier and out-of-order rejection, reboot/gap
    detection.
- **Honest uncertainty**: adaptive 80% interval from conformal residual
  scoring plus the model's own predictive variance, so it starts wide and
  tightens as the engine learns.
- **Self-scoring forecasts**: every learned forecast is stored in SQLite and
  scored against the battery's real drop about 15–20 minutes later. The
  Accuracy card shows median error, range hit rate, scored count, a 14-day
  daily error chart, week-over-week trend and the latest forecast outcomes.
- **Why this estimate**: additive breakdown of the predicted drain rate (or
  charge taper) in %/h, plus a "put it down now" idle estimate when the screen
  is on.
- **Charging card**: learned time bands per plug type with `Learned` / `Default`
  badges.
- **Forever data**: raw learning telemetry is never auto-deleted; the battery
  log retention default is now Forever (older entries prune only if you choose
  a limit). Export telemetry CSV, clear learning data independently from
  history, alarms and settings.
- **Notification and widgets** use the learned ETA while it is fresh, even
  when the app UI is closed.

### Under the hood

- SQLite schema v2 adds `telemetry`, `usage_sessions`, `apps` and `forecasts`
  tables (automatic migration from v1).
- New native pieces: `Telemetry.kt` (sampler + usage-event sync), monitor
  telemetry ticker, screen on/off boundary capture, new method-channel
  endpoints, `PACKAGE_USAGE_STATS` special access and `ACCESS_NETWORK_STATE`.
- New Dart core: `telemetry.dart`, `learning_engine.dart`, `brain.dart`;
  controller syncs telemetry incrementally and persists engine state as JSON in
  app storage.
- 83 unit, controller and widget tests plus the emulator flow extended with
  the Brain tab and live telemetry checks.

## 13.0.0 — rebuild

A ground-up rebuild of BatteryBot Pro in Flutter with a native Android
monitor.

### New

- **Dashboard** with an animated charge gauge, colour-coded by level, live
  status pill and quick metrics (temperature, voltage, power, health).
- **Smart Forecast** with selectable estimate types: Auto, Last 5 minutes,
  This session and Long-term average.
- **History** with a level chart (24 h / 7 d / 30 d / all), automatic
  **charging sessions** (gained %, duration, average speed), filters, newest /
  oldest order, CSV export and clear.
- **Alarms**: six conditions (fully charged, charge drops below, charge rises
  above, temperature drops below, temperature rises above, health fails),
  quick presets, live preview, **Notify** and **Looping alarm** styles,
  per-alarm sound and vibration, Test button, in-app Stop / Dismiss banner.
- **Configurable ongoing notification** with live preview, top/bottom line
  selection (time remaining, vital signs, time in status, none), time-remaining
  verbosity, and status-bar icon sets (Numbers, Compact, Battery) drawn for
  every level 0–100 with an optional charging indicator.
- **Backup and restore** of settings and alarms as JSON.
- **Light / dark / system theme**, Celsius / Fahrenheit, dynamic large
  notification icon, and a built-in Help & guides screen.
- **Home screen widgets**: BatteryBot Circle and BatteryBot Full, redrawn on
  every battery update.

### Kept and improved

- Foreground monitor with the ongoing notification, history logging and
  threshold alarms that keep working while the app is closed.
- Start on boot (Always / If it was running / Never), battery-optimization
  shortcut, battery-use shortcut and privacy statement.
- Alarm evaluation uses tested edge-triggered conditions with an in-app alert
  banner and notification actions.

### Under the hood

- Flutter 3.50 UI (`lib/`) on the Material 3 `material_ui` package, backed by a
  Kotlin layer (`android/app/src/main/kotlin/...`) that owns the database,
  notification channels, alarms, widgets and monitor service.
- Reimplemented time-remaining estimator ported from BatteryBot's predictor.
- 49 unit, controller and widget tests plus an Android 14 emulator end-to-end
  flow with real battery broadcasts, alarm firing and widget pinning.
