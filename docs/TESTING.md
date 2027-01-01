# Testing

Three layers prove the app: pure Dart tests, Flutter widget tests, and an
on-device end-to-end flow on an Android 14 emulator through GitHub Actions.

## 1. Static analysis and unit/widget tests

```bash
flutter analyze
flutter test test/
```

| File | Coverage |
| --- | --- |
| `test/predictor_test.dart` | charging / discharging rate learning, session reset, defaults, all estimate modes |
| `test/insights_test.dart` | charging session grouping, summaries, status duration, filters, chart ranges |
| `test/format_test.dart` | durations, temperatures, units, alarm titles, notification lines, CSV, backup round-trip |
| `test/models_test.dart` | snapshot / log / alarm / settings JSON round-trips, label mapping, unplugged NOT_CHARGING as Discharging |
| `test/controller_test.dart` | controller init, broadcasts, alarms, settings, history, backup/restore |
| `test/app_widget_test.dart` | dashboard, navigation, history UI, alarm presets/editor/ringing banner, settings, preview, backup/restore, help |
| `test/learning_engine_test.dart` | RLS recovery, per-app drain learning and forecast ordering, warm-up gating, screen-off standby learning, feature effects (brightness / saver / temperature), real-phone quirks (unplugged status 4 / NOT_CHARGING learning, whole-volt normalisation, typical-watt charger naming), charging-curve learning and priors, charger profiles (fast vs slow separation, matching, live-session adaptation, watts tiers, rename/auto-name, persistence, accuracy vs plug-only), forecast scoring, conformal range widening on noisy data, JSON persistence |
| `test/learning_flow_test.dart` | controller loads telemetry + engine state, learned vs classic prediction, state reuse across restarts, incremental ingest, usage access later, clear learning data, CSV export, charge fallback; brain report helpers (usage windows, accuracy trend, charge summaries) |
| `test/brain_widget_test.dart` | Brain tab hero / why / apps / accuracy / charging / data cards, usage-access prompt and grant flow, dashboard learned forecast opens Brain, charging dashboard (charger card, watts, tier pill, tier-coloured gauge + pulse, inline rename), Brain charging card (live session, saved charger, Name flow), settings export + clear learning data, Forever retention |

Widget tests load the bundled Sora and Manrope fonts and run at a phone-sized
viewport (411 × 914 dp). 96 tests in total.

`tool/backtest_csv.dart` replays a real exported `batterybot-brain-*.csv`
offline through the same engine and reports learned readings, app rates,
charger profiles and 20–30 minute ahead forecast error:

```bash
dart run tool/backtest_csv.dart path/to/batterybot-brain-YYYYMMDDHHMM.csv
```

## 2. Emulator end-to-end flow

Workflow: `.github/workflows/android-e2e.yml` (jobs `unit` and `e2e`).

The `e2e` job builds the real debug APK, boots a Pixel 6 AVD (API 34,
`google_apis`, x86_64, KVM) and runs `scripts/ci_e2e.sh`.

### Integration flow

`integration_test/app_flows_test.dart` drives the real app and native monitor:

1. **Dashboard** — sets the emulator battery to 76% charging, checks the live
   gauge and forecast, scrolls through vitals.
2. **Real battery walk** — unplugs at 46% (amber gauge), plugs in and climbs one
   point every ~12 s to 51%, giving the history log and estimator a real
   charging session over a minute long, then unplugs.
3. **History** — verifies the chart, the `46% → 51%` charging session and
   activity rows drawn from the real SQLite log.
4. **Alarms** — adds the Low battery preset (20%), opens the editor, switches
   it to a looping alarm, saves, drops the battery to 18% and waits for the
   native monitor to fire it. The in-app ringing banner is checked and Stop is
   tapped. Notification dumps are taken while the alarm is ringing and after it
   is stopped.
5. **Settings** — captures the live notification preview, switches to dark
   theme, changes the top notification line to Time in status, then captures
   the dark dashboard and history.
6. **BatteryBrain** — clears learning data, imports a deterministic synthetic
   session through the native `importLearningData` endpoint (20 ten-minute
   discharge windows alternating Chrome at 24 %/h and Maps at 12 %/h, imported
   with unplugged status `4` like a ColorOS phone, plus app sessions),
   refreshes the engine and waits for 60 drain readings and a ready learned
   forecast. Asserts the learned ETA contains "left", then captures the Brain
   hero, accuracy, charging and data sections. With usage access granted by
   the host script, the tab shows Chrome/Maps labels and estimated impact.
7. **Charging & charger profiles** — switches the emulator battery to 60%
   charging, clears learning data, imports a deterministic charging session
   through `importLearningData` (two complete fast-charger sessions at 5000 mA
   × 4400 mV to learn the taper, then an in-progress 30→60% session), waits for
   a ready matched charging forecast and asserts: prediction source `learned`,
   tier `fast`, ~22 W into battery, profile name "Fast charger", ETA within
   20–48 min. Captures the Brain charging hero, the live charging card and the
   dashboard charger card, and checks the gauge pulse is on the fast tier
   (2.1 s). The watcher pulls `brain-charge.db` + `engine-charge.json` first.

### Host watcher

The test runs inside the app and cannot call adb, so it writes markers to
logcat (tag `BBOT`) and `scripts/e2e_watcher.sh` reacts:

| Marker | Action |
| --- | --- |
| `E2E:BATTERY:level=46,status=3,plugged=unplug,temp=360,voltage=3920` | runs `adb shell dumpsys battery ...` |
| `E2E:SHOT:<name>` | pulls the in-app rendered PNG from `cache/e2e_shots/<name>.png` (falls back to `adb screencap`) |
| `E2E:DUMP:notifications:<name>` | saves `dumpsys notification --noredact` to `artifacts/notifications-<name>.txt` |
| `E2E:DUMP:brain` | pulls `databases/batterybot.db` and `files/engine_state.json` to `artifacts/` while the app is still installed |
| `E2E:DUMP:braincharge` | pulls the same files as `brain-charge.db` / `engine-charge.json` after the charging block |
| `E2E:CHARGE:...` | logged only (charger, tier, watts, ETA) |
| `E2E:DONE` | stops the watcher |

The watcher also grants `POST_NOTIFICATIONS` and `GET_USAGE_STATS` (usage
access) every couple of seconds while the test build is being installed, so
the system prompt never covers the UI and the learning engine can see the
foreground app.

### Native checks after the flow

`scripts/ci_e2e.sh` then installs the saved debug APK the way a user would,
walks the battery from 64% to 61% with the app in the background, and checks:

- `MonitorService` is running as a foreground service
- the ongoing notification exists on channel `bb_monitor` and shows 61%
- `batterybot.db` exists and contains the logged levels down to 61
- after the integration flow, the learning tables and state persist:
  `telemetry` (≥ 200 rows), `usage_sessions`, `apps`, `forecasts` (≥ 1 with a
  resolved/scored outcome) and `files/engine_state.json` holding ≥ 20 learned
  screen-on windows (`BRAIN_OK`)
- with the UI closed and usage access granted via `appops`, the monitor records
  a real telemetry sample at level 61 with screen-on context (`TELEMETRY_OK`)
- after the charging block, `CHARGE_OK`: telemetry ≥ 40 rows, at least one
  charge forecast, one saved charger profile with ≥ 2 learned sessions and
  peak > 15 W, matched to the active session trail
- both widget providers are registered
- `scripts/ui_widget_e2e.py` opens Settings, taps **Add BatteryBot Full
  widget**, confirms the launcher dialog, and reads the home screen back to
  confirm the widget shows `BATTERYBOT` and a live percentage
- logcat has no fatal exception for the app

### Artifacts

The `e2e-artifacts` upload contains:

- `screenshots/*.png` — one in-app frame per checkpoint (1080 × 2400); 22 frames, including the four Brain screens and three charging frames
- `brain-test.db`, `engine_state.json` — the learning database and model state pulled by the watcher at the `E2E:DUMP:brain` marker, before `flutter test` uninstalls the app
- `brain-charge.db`, `engine-charge.json` — the same files after the charging block (`E2E:DUMP:braincharge`), used for the `CHARGE_OK` check
- `integration-test.txt`, `watcher.log`, `battery-log.txt`, `logcat-test.txt`
- `notifications-ringing.txt`, `notifications-stopped.txt`, `notifications-final.txt`
- `batterybot.db`, `batterybot_prefs.xml`, `services-final.txt`, `checks.txt`
- `widget-home.png`, `home_ui.xml`, `appwidget.txt`, `final-screen.png`

## 3. Adding a flow step

1. Add UI keys to new widgets (tests locate controls by `Key`).
2. Drive it in `integration_test/app_flows_test.dart`; use `shot('NN_name')`
   for checkpoints and `mark('E2E:BATTERY:...')` for battery changes.
3. If the step needs a new host action, add a marker branch in
   `scripts/e2e_watcher.sh`.
4. Update the expected screenshot count in `scripts/ci_e2e.sh`.
