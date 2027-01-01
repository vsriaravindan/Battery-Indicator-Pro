# BatteryBot Pro

![CI](../../actions/workflows/android-e2e.yml/badge.svg)

BatteryBot Pro is a battery monitor for Android: a live dashboard, history
insights, threshold alarms, a configurable ongoing notification, two home
screen widgets and **BatteryBrain** — an on-device learning engine that
predicts remaining battery time from how this phone is actually used. All of
it is backed by a small foreground monitor that keeps working when the app is
closed.

This repository contains a ground-up rebuild of the app in Flutter with a
native Kotlin monitor, keeping the features people rely on and adding more.

## Download

Prebuilt release APKs (14.2.0, debug-signed, minSdk 26):

| Build | File | Size | SHA-256 |
| --- | --- | --- | --- |
| Standard — `com.darshancomputing.BatteryIndicatorPro`, all ABIs | [`dist/batterybot-pro-14.2.0.apk`](dist/batterybot-pro-14.2.0.apk) | 52.0 MB | `ed61c482cdb14e4895987325a4d0bf78f0b775fba70a188eebdb4fb53a6dba57` |
| Install-alongside — `com.darshancomputing.BatteryIndicatorPro.next`, "BatteryBot Pro Next", arm64 | [`dist/batterybot-pro-next-14.2.0-arm64.apk`](dist/batterybot-pro-next-14.2.0-arm64.apk) | 18.5 MB | `730cda1ed74979e237edf0bc58d1cd4818b77bad49084e4918ec90885c383d62` |

- The standard build uses the same application ID as BatteryBot Pro, so it
  installs as an update over the Play Store version only if signatures match;
  otherwise uninstall the old app first (history is stored on the device in the
  app's private database and is removed with it).
- The `.next` build installs alongside the store app (separate package id,
  second icon "BatteryBot Pro Next") and never collides with the store
  signature. It updates in place over earlier 13.0.0 / 14.0.0 `.next` builds
  because all are signed with the same debug key.

## What it does

**Now** — a live dashboard

- Animated charge gauge that shifts from lime to amber to coral as the level falls
- Smart Forecast: time until full / empty using BatteryBot's estimator
  (Auto blends the last five minutes with a long-term average; Last 5 minutes,
  This session and Long-term average are selectable)
- Vitals grid: status, power source, health, technology, temperature, voltage,
  current and power (voltage × current), plus charge counter when the device
  reports it

**Brain** — forecasts that learn (new in 14.0.0)

- **Learned forecast**: time left (or time to full) with an **80% likely
  range**, a confidence label and the context behind it — screen on with the
  app in front, or standby.
- **Telemetry recorder** in the background monitor: a lightweight sample every
  30 s with the screen on and every 2 min with it off (level, current,
  temperature, screen state, brightness, network, battery saver, doze, foreground
  app), plus an immediate sample on every screen on/off. Raw samples are kept
  indefinitely — nothing is auto-deleted. Whole-volt readings (3–4 V instead
  of 3800–4400 mV, seen on ColorOS/Oplus phones) are normalised, and an
  unplugged battery reported as `NOT_CHARGING` (status 4, also common on
  ColorOS/Oplus/MediaTek) counts as discharging everywhere.
- **App usage learning** via Android's usage access (the same data source
  Digital Wellbeing uses): foreground sessions, screen time for today / 7 days
  / 30 days and an estimated drain rate per app while it is in front. Apps earn
  a personal estimate after a few sessions; before that they read "Learning".
- **On-device engine** (pure Dart, unit-tested):
  - **exposure-weighted drain model**: every unplugged 30 s (screen on) /
    2 min (screen off) interval contributes its elapsed time as exposure and
    the level drop as outcome, fitted by Bayesian recursive least squares
    over baseline, brightness, battery saver, temperature and per-app effects
    (32 app slots with shrinkage toward the typical screen-on drain and
    least-used slot eviction, bounded to ±14 %/h). This avoids the downward
    bias and huge variance of short 1%-quantised windows;
  - screen-off model — learned standby drain from the same exposure method;
  - charging curve per plug type (AC / USB / wireless / other) across five
    level bands, blended with sensible priors until enough of your own sessions
    exist;
  - robust Huber weighting, outlier rejection, gap/reboot detection and
    out-of-order filtering.
- **Honest uncertainty**: every forecast's 80% range is the wider of the
  adaptive conformal quantile of recent errors and the model's own predictive
  variance, so ranges start wide and tighten as certainty grows.
- **Self-scoring**: every learned forecast is saved in SQLite and compared with
  the battery's real drop about 15–20 minutes later (a screen-on forecast is
  expired instead when the screen turns off first). The 80% conformal range is
  learned from those actual outcomes. The Accuracy card shows median error,
  how often the range was right, scored count, a 14-day daily error chart,
  week-over-week trend and the latest forecast outcomes.
- **Why this estimate**: an additive breakdown of the predicted drain rate (or
  the live charge taper by band), plus a "put it down now" idle estimate
  whenever the screen is on.
- **The classic estimator stays as the fallback** until the brain has enough
  drain readings (8 screen-on 1% drops or 6 screen-off drops — roughly the
  first hour of screen use); your existing Estimate type setting still
  controls that fallback. On first launch after updating, the existing
  telemetry table is replayed into the new model, so the forecast is ready
  straight away.
- **Notification and widgets** use the learned ETA while it is fresh, even
  when the app is closed.
- **Data controls**: export learning telemetry as CSV, or clear learning data
  (raw telemetry, app usage, scored forecasts and the trained model) without
  touching settings, alarms or battery history. Everything is computed on the
  phone; nothing is uploaded.

**Chargers & charging speed** (new in 14.1.0)

- **Charger profiles**: each plug-in session is fingerprinted by plug type,
  per-band charging pace and measured battery-side watts. Repeated chargers
  become saved profiles (up to 12) with a learned taper and typical (mean)
  battery-side watts plus peak watts; new chargers are recognised after a few
  percent of charge. Rename them from the
  dashboard card, Brain → Charging, or the live block ("My 67W Realme").
- **Live charger card** while charging: charger name, **watts into the battery**
  (voltage × current, battery-side — wall power is higher), %/min, peak watts,
  session gain and a speed tier pill — Standard (<10 W), Fast (10–30 W), Super
  fast (30–60 W), Ultra fast (60 W+). Tiers and automatic names use typical
  watts, not a single plug-in spike. The Name action sits right on the card.
- **Speed-coloured charging animation**: the gauge gradient and pulse speed
  follow the measured tier (blue → mint/lime → lime/amber → amber/coral), with
  a faster pulse for faster chargers. It reflects measured power, not the
  charger's marketing rating; on Realme/ColorOS the charger model and VOOC /
  SuperVOOC handshake are not exposed to apps, so chargers are recognised by
  their learned speed signature, not by a hardware ID.
- **More accurate time-to-full**: the forecast blends three layers — your
  learned plug-type curve, the matched charger profile's learned taper, and the
  pace of the current session (scaled across the remaining bands, with observed
  bands blended directly). If the phone is hot or a different charger is much
  slower/faster than learned, the live layer stretches or tightens the ETA; an
  unproven charger gets a wider adaptation range and its own new profile.
- **Adaptive charging ranges** from scored completed-charge forecasts, plus
  confidence bumps while a charger is still unproven.
- **Brain → Charging** shows the live session block, saved chargers with
  0–50 / 50–80 / 80–100% times and Rename/Name controls, and the plug-type
  fallback curves. History labels sessions with the recognised charger.
- The monitor samples every 30 s while charging even with the screen off, so a
  charging session learns faster and the ETA stays fresh.
- Note: charging watts are measured at the battery; a 67 W wall charger will
  typically read lower into the battery and taper as the phone warms or fills.

**History** — what happened over time

- SQLite log written on every level or status change; kept forever by default (pruning is optional)
- Level chart with 24 h / 7 d / 30 d / all ranges
- Charging sessions grouped automatically: gained %, duration and average speed
- Activity list grouped by day with status, temperature, voltage and power source
- Filters, newest/oldest order, CSV export and clear

**Alarms** — know when the battery needs you

- Conditions: becomes fully charged, charge drops below, charge rises above,
  temperature drops below, temperature rises above, health fails
- One-tap presets: Full charge, Low battery (20%), Charge limit (80%), Hot battery
- Two alert styles: **Notify** (one high-priority notification) and
  **Looping alarm** (alarm tone on the alarm stream plus vibration until you
  tap Stop, for up to five minutes)
- Per-alarm sound (alarm or notification tone), vibration and enabled state
- In-app ringing banner with Stop, and a dismissible notice after an alert fires
- Test button in the editor; alarms are evaluated by the native monitor even
  when the app is closed

**Ongoing notification** — your status at a glance

- Live preview in Settings while you adjust it
- Top and bottom lines: time remaining, vital signs, time in status or nothing
- Time-remaining style: Short, Normal or Full
- Status-bar icon families drawn for every level 0–100: Numbers, Compact, Battery
- Optional charging indicator, dynamic large icon and a progress bar
- Quiet low-importance channel; refreshes every battery change

**Settings**

- System / light / dark theme, Celsius / Fahrenheit
- Background monitor toggle, battery-log retention (Forever by default),
  start on boot behaviour
- Battery brain: usage-access status, learning history size, export learning
  CSV, clear learning data
- Default alert style, sound and vibration for new alarms
- Back up settings and alarms as JSON, restore from a backup
- Battery-optimization shortcut, system battery usage, app notification settings
- Add BatteryBot Full and Circle widgets to the home screen

**Widgets**

- **BatteryBot Circle** — level in a colour-coded ring with state label
- **BatteryBot Full** — level, state, time estimate, temperature, voltage and bar
- Both update on every battery change through the foreground monitor

**Help & privacy**

- Built-in guide covering the dashboard, BatteryBrain, alarms, notification,
  history, widgets and keeping alerts reliable
- No accounts, no ads, no analytics; battery readings, learning telemetry and
  (if you allow usage access) app usage stay on the device

## Screenshots

| | |
| --- | --- |
| ![Dashboard](docs/screenshots/01_dashboard_charging.png) | ![History](docs/screenshots/05_history.png) |
| ![Alarms](docs/screenshots/07_alarms_preset_added.png) | ![Alarm editor](docs/screenshots/08_alarm_editor.png) |
| ![Ringing alarm](docs/screenshots/10_alarm_ringing.png) | ![Settings](docs/screenshots/12_settings_dark.png) |
| ![Battery brain](docs/screenshots/16_brain_top.png) | ![Accuracy and charging](docs/screenshots/17_brain_why_accuracy.png) |
| ![Charging curve](docs/screenshots/18_brain_charging.png) | ![Learning data](docs/screenshots/19_brain_data.png) |
| ![Charging forecast](docs/screenshots/20_brain_charge_top.png) | ![Live charger](docs/screenshots/21_brain_charge_live.png) |
| ![Charger card](docs/screenshots/22_dashboard_charger.png) | |

All screenshots in `docs/screenshots/` are captured from the real debug APK on
an Android 14 emulator by the end-to-end flow (see [docs/TESTING.md](docs/TESTING.md)).
The Brain frames use deterministic seeded sessions imported through the native
`importLearningData` endpoint (Chrome at 24 %/h and Maps at 12 %/h over 20
discharge windows reported with unplugged status 4, like a ColorOS phone; two
fast-charger sessions plus a live 30→60% session at 5000 mA × 4400 mV for the
charger frames) so the learned forecasts, scored accuracy, app list and
charger profile are reproducible in CI.

## Build and run

Requirements:

- Flutter 3.50.2 (Dart 3.14.2) with the Android toolchain
- Android SDK platform 36, build-tools 36.1.0
- JDK 17

```bash
# dependencies
flutter pub get

# run on a connected device / emulator
flutter run

# debug APK -> build/app/outputs/flutter-apk/app-debug.apk
flutter build apk --debug

# release APK -> build/app/outputs/flutter-apk/app-release.apk
flutter build apk --release
```

Release builds are signed with the debug key so `flutter run --release` works
out of the box. Supply your own signing configuration in `android/app/build.gradle.kts`
before distributing a release.

### Tests

```bash
flutter analyze
flutter test test/                 # 96 unit, controller and widget tests
flutter test integration_test/ -d <device>   # on-device end-to-end flow
```

The emulator end-to-end flow and its host-side watcher are documented in
[docs/TESTING.md](docs/TESTING.md). In CI, `.github/workflows/android-e2e.yml`
runs the unit/widget tests and, on an Android 14 emulator, the full flow plus
native checks (service, notification, SQLite log, widget on the home screen,
learning tables and engine state, live telemetry sample, and a learned charger
profile with live watts). Verified green on:
- 14.2.0 — [fork run 53133442382](https://github.com/vsriaravindan/Battery-Indicator-Pro/actions/runs/53133442382) (22 emulator frames, `BRAIN_OK`, `CHARGE_OK`, `TELEMETRY_OK`; Brain seeded with unplugged status `4`)
- 14.1.0 — [fork run 52318702449](https://github.com/vsriaravindan/Battery-Indicator-Pro/actions/runs/52318702449) (22 emulator frames, `BRAIN_OK`, `CHARGE_OK`, `TELEMETRY_OK`)
- 14.0.0 — [fork run 52293717579](https://github.com/vsriaravindan/Battery-Indicator-Pro/actions/runs/52293717579)

### Regenerating artwork

All icons, status-bar icons, widget rings/bars and previews are generated and
checked in. To change them, edit `tools/gen_assets.py` and run:

```bash
python3 tools/gen_assets.py    # needs Pillow
```

## How it fits together

```
lib/
  main.dart                 app entry, theme wiring
  core/
    models.dart             snapshot, log entry, alarm, settings
    platform.dart           BatteryBridge + native MethodChannel/EventChannel
    fake_bridge.dart        in-memory bridge for tests
    app_controller.dart     state, snapshot stream, derived insights
    predictor.dart          Dart port of BatteryBot's time estimator
    insights.dart           charging sessions, summaries, status duration
    telemetry.dart          telemetry samples, usage sessions, forecast rows
    learning_engine.dart    on-device RLS/conformal learning engine, charger
                            profiles and charging time-to-full + scoring
    brain.dart              usage aggregation, accuracy history, charge summary
    format.dart             formatting, CSV, backup/restore
  ui/
    theme.dart              palettes and Material 3 theme for light/dark
    kit.dart                cards, pills, settings rows, alarm banner
    battery_gauge.dart      animated gauge painter
    dashboard_page.dart     Now tab
    history_page.dart       chart, sessions, activity, CSV
    alarms_page.dart        presets and alarm list
    brain_page.dart         BatteryBrain tab: forecast, why, apps, accuracy, data
    charger_dialogs.dart    charger tier colours, gauge style and rename dialog
    alarm_editor_page.dart  alarm editor with live preview
    settings_page.dart      grouped settings and notification preview
    help_page.dart          built-in guide
    home_shell.dart         bottom navigation

android/app/src/main/kotlin/com/darshancomputing/BatteryIndicatorPro/
  MainActivity.kt           Flutter host, channel methods, battery stream
  BatterySnapshot.kt        parses Android battery extras + BatteryManager props
  SettingsStore.kt          SharedPreferences config and runtime keys
  AppDatabase.kt            SQLite: logs, alarms, telemetry, usage, forecasts
  Telemetry.kt              telemetry sampler + usage-access event sync
  MonitorService.kt         foreground monitor: logging, telemetry ticker, notifications, ETA
  AlarmEngine.kt            threshold evaluation, notify / looping alarms
  AppNotifications.kt       channels, pending intents, sound URIs
  NotificationArt.kt        dynamic large icon for the ongoing notification
  Format.kt                 native text formatting for notifications/widgets
  Widgets.kt                widget rendering + providers
  Receivers.kt              boot receiver, alarm action receiver
```

**Data flow.** `MainActivity` parses the sticky `ACTION_BATTERY_CHANGED`
broadcast and streams snapshots to Dart over an `EventChannel`; Dart reads and
writes state through the `MethodChannel` (`batterybot/native`). The foreground
`MonitorService` runs in the same process and reacts to the same system
broadcast independently of the UI: it appends to SQLite, evaluates alarms,
updates the ongoing notification and repaints the widgets.

**Storage.** Battery history and alarms live in `batterybot.db` along with the
learning tables (`telemetry`, `usage_sessions`, `apps`, `forecasts`; schema v2,
migrated automatically). Settings and runtime state live in the
`batterybot_prefs` SharedPreferences file, and the trained model state lives in
`files/engine_state.json` so weeks of learning survive restarts while raw
telemetry keeps growing in SQLite. Nothing leaves the device unless the user
shares an export or backup. Clearing learning data resets the model and those
four tables; uninstalling removes everything.

**Notifications.**

- `bb_monitor` — ongoing status, low importance, silent
- `bb_looping` — looping alarms (sound and vibration played by the app so they
  can repeat until Stop)
- `bb_alert_alarm_vib` / `bb_alert_alarm_quiet` /
  `bb_alert_notify_vib` / `bb_alert_notify_quiet` — one-shot alerts

**Permissions.** `POST_NOTIFICATIONS` (requested on first launch, Android 13+),
`FOREGROUND_SERVICE` + `FOREGROUND_SERVICE_SPECIAL_USE` (monitor),
`RECEIVE_BOOT_COMPLETED` (start on boot), `VIBRATE`, `WAKE_LOCK` (looping alarm),
`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` (optional reliability shortcut),
`ACCESS_NETWORK_STATE` (to tag samples as Wi-Fi / cellular) and
`PACKAGE_USAGE_STATS` — special **usage access** the user turns on in system
Settings, used only to see which app is in front and for how long. Deny it and
the engine still learns overall screen-on and standby drain; app names, screen
time and per-app drain simply stay hidden.

## Credits and licence

BatteryBot Pro is free software: you can redistribute it and/or modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version. See [LICENSE](LICENSE).

The original BatteryBot was created by Darshan Computing, LLC. Typefaces Sora
and Manrope are used under the SIL Open Font License 1.1 (licence texts in
`assets/fonts/`).
