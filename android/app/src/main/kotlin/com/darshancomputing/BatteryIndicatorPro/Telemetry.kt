package com.darshancomputing.BatteryIndicatorPro

import android.app.AppOpsManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.pm.ApplicationInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import org.json.JSONObject

/**
 * Samples battery and context signals into the local telemetry table and
 * mirrors Android's usage-access foreground-app stream into usage_sessions.
 * Everything stays on the device; the learning engine in Dart consumes these
 * rows through the method channel.
 */
class TelemetryRecorder(
    private val context: Context,
    private val db: AppDatabase,
    private val settings: SettingsStore,
) {
    private val knownApps = HashSet<String>()

    fun sample(now: Long = System.currentTimeMillis()): Boolean {
        try {
            syncUsage(now)
            val snap = BatterySnapshot.current(context)
            val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            val screenOn = pm.isInteractive
            val fg = if (screenOn) settings.getString(SettingsStore.RT_USAGE_OPEN_PKG, null) else null
            val brightness = try {
                Settings.System.getInt(context.contentResolver, Settings.System.SCREEN_BRIGHTNESS, -1)
            } catch (_: Exception) {
                -1
            }
            val o = JSONObject().apply {
                put("ts", snap.timestamp)
                put("level", snap.percent)
                put("status", snap.status)
                put("plugged", snap.plugged)
                put("temp", snap.tempC)
                put("voltage", snap.voltageMv)
                put("current", snap.currentMa ?: JSONObject.NULL)
                put("charge", if (snap.chargeMah != null) snap.chargeMah.toDouble() else JSONObject.NULL)
                put("screen", screenOn)
                put("fg", fg ?: JSONObject.NULL)
                put("saver", pm.isPowerSaveMode)
                put("brightness", brightness)
                put("net", networkType())
                put("doze", pm.isDeviceIdleMode)
                put("boot", now - SystemClock.elapsedRealtime())
            }
            db.insertTelemetry(o)
            return true
        } catch (_: Exception) {
            return false
        }
    }

    // -------------------------------------------------------------- usage app

    /**
     * Drains foreground/screen events from UsageStatsManager since the last
     * poll and keeps usage_sessions (and the currently open session) current.
     * A no-op until the user grants usage access.
     */
    @Synchronized
    fun syncUsage(now: Long = System.currentTimeMillis()) {
        if (!hasUsageAccess(context)) return
        try {
            val usm = context.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
            var lastTs = settings.getLong(SettingsStore.RT_USAGE_LAST_TS, 0L)
            var openId = settings.getLong(SettingsStore.RT_USAGE_OPEN_ID, 0L)
            var openPkg = settings.getString(SettingsStore.RT_USAGE_OPEN_PKG, null)
            var openStart = settings.getLong(SettingsStore.RT_USAGE_OPEN_START, 0L)

            // Heal stale state from a killed process.
            if (openId > 0L && openStart > 0L && now - openStart > 18L * 3600_000L) {
                db.updateUsageSessionEnd(openId, openStart)
                openId = 0L
                openPkg = null
                openStart = 0L
            }

            val firstRun = lastTs <= 0L || now - lastTs > 24L * 3600_000L || now < lastTs
            val queryFrom = if (firstRun) now - 10L * 60_000L else lastTs - 1000L
            val events = try {
                usm.queryEvents(queryFrom, now + 1000L)
            } catch (_: Exception) {
                null
            } ?: return
            val ev = UsageEvents.Event()
            while (events.hasNextEvent()) {
                events.getNextEvent(ev)
                if (ev.timeStamp <= lastTs) continue
                val ts = minOf(ev.timeStamp, now)
                lastTs = ts
                val pkg = ev.packageName
                when (ev.eventType) {
                    UsageEvents.Event.ACTIVITY_RESUMED, UsageEvents.Event.MOVE_TO_FOREGROUND -> {
                        if (pkg.isNullOrEmpty()) continue
                        if (openId > 0L && openPkg == pkg) continue
                        if (openId > 0L) {
                            db.updateUsageSessionEnd(openId, maxOf(openStart, ts))
                            openId = 0L
                        }
                        openPkg = pkg
                        openStart = ts
                        openId = db.insertUsageSession(pkg, ts, ts)
                        rememberApp(pkg, ts)
                    }
                    UsageEvents.Event.ACTIVITY_PAUSED, UsageEvents.Event.MOVE_TO_BACKGROUND -> {
                        if (openId > 0L && pkg != null && pkg == openPkg) {
                            db.updateUsageSessionEnd(openId, maxOf(openStart, ts))
                            openId = 0L
                            openPkg = null
                            openStart = 0L
                        }
                    }
                    UsageEvents.Event.SCREEN_NON_INTERACTIVE, UsageEvents.Event.KEYGUARD_SHOWN, 26 /* DEVICE_SHUTDOWN */ -> {
                        if (openId > 0L) {
                            db.updateUsageSessionEnd(openId, maxOf(openStart, ts))
                            openId = 0L
                            openPkg = null
                            openStart = 0L
                        }
                    }
                    else -> {}
                }
            }
            // Keep the currently open session extending to "now" so queries
            // always include the app in front of the user.
            if (openId > 0L && now > openStart) {
                db.updateUsageSessionEnd(openId, now)
            }
            settings.putLong(SettingsStore.RT_USAGE_LAST_TS, lastTs)
            settings.putLong(SettingsStore.RT_USAGE_OPEN_ID, openId)
            settings.putString(SettingsStore.RT_USAGE_OPEN_PKG, openPkg)
            settings.putLong(SettingsStore.RT_USAGE_OPEN_START, openStart)
        } catch (_: Exception) {
        }
    }

    private fun rememberApp(pkg: String, now: Long) {
        if (knownApps.contains(pkg)) return
        knownApps.add(pkg)
        val label = try {
            val ai: ApplicationInfo = context.packageManager.getApplicationInfo(pkg, 0)
            context.packageManager.getApplicationLabel(ai).toString().ifBlank { pkg }
        } catch (_: Exception) {
            pkg
        }
        try {
            db.upsertApp(pkg, label, now)
        } catch (_: Exception) {
        }
    }

    private fun networkType(): String {
        return try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val network = cm.activeNetwork ?: return "none"
            val caps = cm.getNetworkCapabilities(network) ?: return "none"
            when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
                else -> "other"
            }
        } catch (_: Exception) {
            "none"
        }
    }

    companion object {
        /** True when the user has granted the special "usage access" permission. */
        fun hasUsageAccess(context: Context): Boolean {
            return try {
                val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    appOps.unsafeCheckOpNoThrow(
                        AppOpsManager.OPSTR_GET_USAGE_STATS,
                        android.os.Process.myUid(),
                        context.packageName
                    )
                } else {
                    @Suppress("DEPRECATION")
                    appOps.checkOpNoThrow(
                        AppOpsManager.OPSTR_GET_USAGE_STATS,
                        android.os.Process.myUid(),
                        context.packageName
                    )
                }
                mode == AppOpsManager.MODE_ALLOWED
            } catch (_: Exception) {
                false
            }
        }
    }
}
