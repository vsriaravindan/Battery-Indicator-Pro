package com.darshancomputing.BatteryIndicatorPro

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import org.json.JSONArray
import org.json.JSONObject

data class AlarmRecord(
    val id: Long,
    val enabled: Boolean,
    val type: String,
    val threshold: Double,
    val sound: String,
    val vibrate: Boolean,
    val style: String,
    val createdAt: Long,
    val lastTriggered: Long,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("enabled", enabled)
        put("type", type)
        put("threshold", threshold)
        put("sound", sound)
        put("vibrate", vibrate)
        put("style", style)
        put("createdAt", createdAt)
        put("lastTriggered", lastTriggered)
    }
}

data class LogRow(
    val id: Long,
    val ts: Long,
    val level: Int,
    val status: Int,
    val plugged: Int,
    val tempC: Double,
    val voltageMv: Int,
    val currentMa: Int?,
    val health: Int,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("ts", ts)
        put("level", level)
        put("status", status)
        put("plugged", plugged)
        put("tempC", tempC)
        put("voltageMv", voltageMv)
        put("currentMa", currentMa ?: JSONObject.NULL)
        put("health", health)
    }
}

/**
 * On-device storage for the battery history log, alarms, the learning
 * telemetry stream, app usage sessions and forecast scoring. Both the
 * background monitor and the UI (through MethodChannel calls) use this single
 * synchronized helper, so the database schema has one owner.
 */
class AppDatabase private constructor(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION) {

    override fun onCreate(db: SQLiteDatabase) {
        createBaseTables(db)
        createLearningTables(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) createLearningTables(db)
    }

    private fun createBaseTables(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS logs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts INTEGER NOT NULL,
                level INTEGER NOT NULL,
                status INTEGER NOT NULL,
                plugged INTEGER NOT NULL,
                temp REAL NOT NULL,
                voltage INTEGER NOT NULL,
                current INTEGER,
                health INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_logs_ts ON logs(ts)")
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS alarms (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                enabled INTEGER NOT NULL DEFAULT 1,
                type TEXT NOT NULL,
                threshold REAL NOT NULL DEFAULT 0,
                sound TEXT NOT NULL DEFAULT 'alarm',
                vibrate INTEGER NOT NULL DEFAULT 1,
                style TEXT NOT NULL DEFAULT 'notify',
                created_at INTEGER NOT NULL,
                last_triggered INTEGER NOT NULL DEFAULT 0
            )
            """.trimIndent()
        )
    }

    private fun createLearningTables(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts INTEGER NOT NULL,
                level INTEGER NOT NULL,
                status INTEGER NOT NULL,
                plugged INTEGER NOT NULL,
                temp REAL NOT NULL,
                voltage INTEGER NOT NULL,
                current INTEGER,
                charge REAL,
                screen INTEGER NOT NULL,
                fg TEXT,
                saver INTEGER NOT NULL,
                brightness INTEGER NOT NULL,
                net TEXT NOT NULL,
                doze INTEGER NOT NULL,
                boot INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_telemetry_ts ON telemetry(ts)")
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS usage_sessions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                pkg TEXT NOT NULL,
                start_ts INTEGER NOT NULL,
                end_ts INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_usage_start ON usage_sessions(start_ts)")
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS apps (
                pkg TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS forecasts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts INTEGER NOT NULL,
                kind TEXT NOT NULL,
                level INTEGER NOT NULL,
                fg TEXT,
                screen INTEGER NOT NULL,
                pred_ms INTEGER NOT NULL,
                lo_ms INTEGER NOT NULL,
                hi_ms INTEGER NOT NULL,
                rate REAL NOT NULL,
                resolved_ts INTEGER,
                actual_ms INTEGER,
                error_ms INTEGER,
                covered INTEGER,
                outcome TEXT
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_forecasts_ts ON forecasts(ts)")
    }

    // ------------------------------------------------------------------ logs

    @Synchronized
    fun insertLog(snapshot: BatterySnapshot) {
        val values = ContentValues().apply {
            put("ts", snapshot.timestamp)
            put("level", snapshot.percent)
            put("status", snapshot.status)
            put("plugged", snapshot.plugged)
            put("temp", snapshot.tempC)
            put("voltage", snapshot.voltageMv)
            if (snapshot.currentMa != null) put("current", snapshot.currentMa) else putNull("current")
            put("health", snapshot.health)
        }
        writableDatabase.insert("logs", null, values)
    }

    @Synchronized
    fun logs(limit: Int = 3000): List<LogRow> {
        val out = ArrayList<LogRow>()
        val c = readableDatabase.query(
            "logs", null, null, null, null, null, "ts DESC, id DESC", limit.toString()
        )
        c.use {
            while (it.moveToNext()) out.add(rowFromCursor(it))
        }
        return out
    }

    @Synchronized
    fun recentLogs(cutoffTs: Long): List<LogRow> {
        val out = ArrayList<LogRow>()
        val c = readableDatabase.query(
            "logs", null, "ts >= ?", arrayOf(cutoffTs.toString()), null, null, "ts ASC, id ASC"
        )
        c.use { while (it.moveToNext()) out.add(rowFromCursor(it)) }
        return out
    }

    @Synchronized
    fun lastLog(): LogRow? {
        val c = readableDatabase.query("logs", null, null, null, null, null, "ts DESC, id DESC", "1")
        c.use { return if (it.moveToFirst()) rowFromCursor(it) else null }
    }

    @Synchronized
    fun logCount(): Int {
        val c = readableDatabase.rawQuery("SELECT COUNT(*) FROM logs", null)
        c.use { return if (it.moveToFirst()) it.getInt(0) else 0 }
    }

    @Synchronized
    fun pruneLogsOlderThan(cutoffTs: Long) {
        writableDatabase.delete("logs", "ts < ?", arrayOf(cutoffTs.toString()))
    }

    @Synchronized
    fun trimLogs(maxRows: Int) {
        writableDatabase.execSQL(
            "DELETE FROM logs WHERE id NOT IN (SELECT id FROM logs ORDER BY ts DESC, id DESC LIMIT $maxRows)"
        )
    }

    @Synchronized
    fun clearLogs() {
        writableDatabase.delete("logs", null, null)
    }

    private fun rowFromCursor(c: Cursor): LogRow = LogRow(
        id = c.getLong(c.getColumnIndexOrThrow("id")),
        ts = c.getLong(c.getColumnIndexOrThrow("ts")),
        level = c.getInt(c.getColumnIndexOrThrow("level")),
        status = c.getInt(c.getColumnIndexOrThrow("status")),
        plugged = c.getInt(c.getColumnIndexOrThrow("plugged")),
        tempC = c.getDouble(c.getColumnIndexOrThrow("temp")),
        voltageMv = c.getInt(c.getColumnIndexOrThrow("voltage")),
        currentMa = if (c.isNull(c.getColumnIndexOrThrow("current"))) null else c.getInt(c.getColumnIndexOrThrow("current")),
        health = c.getInt(c.getColumnIndexOrThrow("health")),
    )

    // ---------------------------------------------------------------- alarms

    @Synchronized
    fun alarms(): List<AlarmRecord> {
        val out = ArrayList<AlarmRecord>()
        val c = readableDatabase.query("alarms", null, null, null, null, null, "created_at ASC, id ASC")
        c.use { while (it.moveToNext()) out.add(alarmFromCursor(it)) }
        return out
    }

    @Synchronized
    fun saveAlarm(json: JSONObject): Long {
        val id = json.optLong("id", 0L)
        val values = ContentValues().apply {
            put("enabled", if (json.optBoolean("enabled", true)) 1 else 0)
            put("type", json.optString("type", "fully_charged"))
            put("threshold", json.optDouble("threshold", 0.0))
            put("sound", json.optString("sound", "alarm"))
            put("vibrate", if (json.optBoolean("vibrate", true)) 1 else 0)
            put("style", json.optString("style", "notify"))
            if (id == 0L) put("created_at", json.optLong("createdAt", System.currentTimeMillis()))
        }
        return if (id > 0L) {
            writableDatabase.update("alarms", values, "id = ?", arrayOf(id.toString()))
            id
        } else {
            writableDatabase.insert("alarms", null, values)
        }
    }

    @Synchronized
    fun deleteAlarm(id: Long) {
        writableDatabase.delete("alarms", "id = ?", arrayOf(id.toString()))
    }

    @Synchronized
    fun markAlarmTriggered(id: Long, ts: Long) {
        val values = ContentValues().apply { put("last_triggered", ts) }
        writableDatabase.update("alarms", values, "id = ?", arrayOf(id.toString()))
    }

    private fun alarmFromCursor(c: Cursor): AlarmRecord = AlarmRecord(
        id = c.getLong(c.getColumnIndexOrThrow("id")),
        enabled = c.getInt(c.getColumnIndexOrThrow("enabled")) == 1,
        type = c.getString(c.getColumnIndexOrThrow("type")),
        threshold = c.getDouble(c.getColumnIndexOrThrow("threshold")),
        sound = c.getString(c.getColumnIndexOrThrow("sound")),
        vibrate = c.getInt(c.getColumnIndexOrThrow("vibrate")) == 1,
        style = c.getString(c.getColumnIndexOrThrow("style")),
        createdAt = c.getLong(c.getColumnIndexOrThrow("created_at")),
        lastTriggered = c.getLong(c.getColumnIndexOrThrow("last_triggered")),
    )

    // ------------------------------------------------------------- telemetry

    private fun telemetryValues(o: JSONObject): ContentValues = ContentValues().apply {
        put("ts", o.optLong("ts", 0L))
        put("level", o.optInt("level", 0))
        put("status", o.optInt("status", 1))
        put("plugged", o.optInt("plugged", 0))
        put("temp", o.optDouble("temp", 0.0))
        put("voltage", o.optInt("voltage", 0))
        if (o.isNull("current")) putNull("current") else put("current", o.optInt("current", 0))
        if (o.isNull("charge")) putNull("charge") else put("charge", o.optDouble("charge", 0.0))
        put("screen", if (o.optBoolean("screen", false)) 1 else 0)
        if (o.isNull("fg")) putNull("fg") else put("fg", o.optString("fg", ""))
        put("saver", if (o.optBoolean("saver", false)) 1 else 0)
        put("brightness", o.optInt("brightness", -1))
        put("net", o.optString("net", "none"))
        put("doze", if (o.optBoolean("doze", false)) 1 else 0)
        put("boot", o.optLong("boot", 0L))
    }

    @Synchronized
    fun insertTelemetry(o: JSONObject): Long {
        return writableDatabase.insert("telemetry", null, telemetryValues(o))
    }

    @Synchronized
    fun exportTelemetryCsv(): String {
        val sb = StringBuilder("id,ts,iso_time,level,status,plugged,temp_c,voltage_mv,current_ma,charge_mah,screen,foreground_app,battery_saver,brightness,network,doze\n")
        val c = readableDatabase.query("telemetry", null, null, null, null, null, "ts ASC, id ASC")
        val iso = java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssZ", java.util.Locale.US)
        c.use {
            while (it.moveToNext()) {
                val ts = it.getLong(it.getColumnIndexOrThrow("ts"))
                fun s(col: String): String = if (it.isNull(it.getColumnIndexOrThrow(col))) "" else it.getString(it.getColumnIndexOrThrow(col))
                sb.append(it.getLong(it.getColumnIndexOrThrow("id"))).append(',')
                sb.append(ts).append(',')
                sb.append(iso.format(java.util.Date(ts))).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("level"))).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("status"))).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("plugged"))).append(',')
                sb.append(it.getDouble(it.getColumnIndexOrThrow("temp"))).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("voltage"))).append(',')
                sb.append(s("current")).append(',')
                sb.append(s("charge")).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("screen"))).append(',')
                sb.append(csvCell(s("fg"))).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("saver"))).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("brightness"))).append(',')
                sb.append(s("net")).append(',')
                sb.append(it.getInt(it.getColumnIndexOrThrow("doze"))).append('\n')
            }
        }
        return sb.toString()
    }

    private fun csvCell(v: String): String {
        if (v.isEmpty()) return ""
        return if (v.any { it == ',' || it == '"' || it == '\n' }) "\"" + v.replace("\"", "\"\"") + "\"" else v
    }

    @Synchronized
    fun telemetryPage(sinceId: Long, fromTs: Long, limit: Int): JSONArray {
        val arr = JSONArray()
        val lim = limit.coerceIn(1, 5000)
        val c = if (fromTs > 0L) {
            readableDatabase.query(
                "telemetry", null, "ts >= ?", arrayOf(fromTs.toString()), null, null, "ts ASC, id ASC", lim.toString()
            )
        } else {
            readableDatabase.query(
                "telemetry", null, "id > ?", arrayOf(sinceId.toString()), null, null, "id ASC", lim.toString()
            )
        }
        c.use {
            while (it.moveToNext()) {
                arr.put(JSONObject().apply {
                    put("id", it.getLong(it.getColumnIndexOrThrow("id")))
                    put("ts", it.getLong(it.getColumnIndexOrThrow("ts")))
                    put("level", it.getInt(it.getColumnIndexOrThrow("level")))
                    put("status", it.getInt(it.getColumnIndexOrThrow("status")))
                    put("plugged", it.getInt(it.getColumnIndexOrThrow("plugged")))
                    put("temp", it.getDouble(it.getColumnIndexOrThrow("temp")))
                    put("voltage", it.getInt(it.getColumnIndexOrThrow("voltage")))
                    val ci = it.getColumnIndexOrThrow("current")
                    put("current", if (it.isNull(ci)) JSONObject.NULL else it.getInt(ci))
                    val ch = it.getColumnIndexOrThrow("charge")
                    put("charge", if (it.isNull(ch)) JSONObject.NULL else it.getDouble(ch))
                    put("screen", it.getInt(it.getColumnIndexOrThrow("screen")) == 1)
                    val fi = it.getColumnIndexOrThrow("fg")
                    put("fg", if (it.isNull(fi)) JSONObject.NULL else it.getString(fi))
                    put("saver", it.getInt(it.getColumnIndexOrThrow("saver")) == 1)
                    put("brightness", it.getInt(it.getColumnIndexOrThrow("brightness")))
                    put("net", it.getString(it.getColumnIndexOrThrow("net")))
                    put("doze", it.getInt(it.getColumnIndexOrThrow("doze")) == 1)
                    put("boot", it.getLong(it.getColumnIndexOrThrow("boot")))
                })
            }
        }
        return arr
    }

    // ---------------------------------------------------------- usage & apps

    @Synchronized
    fun insertUsageSession(pkg: String, start: Long, end: Long): Long {
        val v = ContentValues().apply {
            put("pkg", pkg)
            put("start_ts", start)
            put("end_ts", end)
        }
        return writableDatabase.insert("usage_sessions", null, v)
    }

    @Synchronized
    fun updateUsageSessionEnd(id: Long, end: Long) {
        val v = ContentValues().apply { put("end_ts", end) }
        writableDatabase.update("usage_sessions", v, "id = ?", arrayOf(id.toString()))
    }

    @Synchronized
    fun usageSessions(fromTs: Long, limit: Int): JSONArray {
        val arr = JSONArray()
        val lim = limit.coerceIn(1, 20000)
        val c = if (fromTs > 0L) {
            readableDatabase.query(
                "usage_sessions", null, "end_ts >= ?", arrayOf(fromTs.toString()), null, null, "start_ts ASC, id ASC", lim.toString()
            )
        } else {
            readableDatabase.query("usage_sessions", null, null, null, null, null, "start_ts ASC, id ASC", lim.toString())
        }
        c.use {
            while (it.moveToNext()) {
                arr.put(JSONObject().apply {
                    put("id", it.getLong(it.getColumnIndexOrThrow("id")))
                    put("pkg", it.getString(it.getColumnIndexOrThrow("pkg")))
                    put("start", it.getLong(it.getColumnIndexOrThrow("start_ts")))
                    put("end", it.getLong(it.getColumnIndexOrThrow("end_ts")))
                })
            }
        }
        return arr
    }

    @Synchronized
    fun upsertApp(pkg: String, label: String, now: Long) {
        val v = ContentValues().apply {
            put("pkg", pkg)
            put("label", label)
            put("updated_at", now)
        }
        writableDatabase.insertWithOnConflict("apps", null, v, SQLiteDatabase.CONFLICT_REPLACE)
    }

    @Synchronized
    fun apps(): JSONArray {
        val arr = JSONArray()
        val c = readableDatabase.query("apps", null, null, null, null, null, "label COLLATE NOCASE ASC")
        c.use {
            while (it.moveToNext()) {
                arr.put(JSONObject().apply {
                    put("pkg", it.getString(it.getColumnIndexOrThrow("pkg")))
                    put("label", it.getString(it.getColumnIndexOrThrow("label")))
                })
            }
        }
        return arr
    }

    // ------------------------------------------------------------- forecasts

    @Synchronized
    fun saveForecasts(arr: JSONArray): JSONArray {
        val ids = JSONArray()
        val db = writableDatabase
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val v = ContentValues().apply {
                put("ts", o.optLong("ts", 0L))
                put("kind", o.optString("kind", "on"))
                put("level", o.optInt("level", 0))
                if (o.isNull("fg")) putNull("fg") else put("fg", o.optString("fg", ""))
                put("screen", if (o.optBoolean("screen", true)) 1 else 0)
                put("pred_ms", o.optLong("predMs", 0L))
                put("lo_ms", o.optLong("loMs", 0L))
                put("hi_ms", o.optLong("hiMs", 0L))
                put("rate", o.optDouble("rate", 0.0))
            }
            ids.put(db.insert("forecasts", null, v))
        }
        return ids
    }

    @Synchronized
    fun resolveForecasts(arr: JSONArray) {
        val db = writableDatabase
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val v = ContentValues().apply {
                put("resolved_ts", o.optLong("resolvedTs", 0L))
                if (o.isNull("actualMs")) putNull("actual_ms") else put("actual_ms", o.optLong("actualMs", 0L))
                if (o.isNull("errorMs")) putNull("error_ms") else put("error_ms", o.optLong("errorMs", 0L))
                if (o.isNull("covered")) putNull("covered") else put("covered", if (o.optBoolean("covered", false)) 1 else 0)
                put("outcome", o.optString("outcome", "resolved"))
            }
            db.update("forecasts", v, "id = ?", arrayOf(o.optLong("id", 0L).toString()))
        }
    }

    @Synchronized
    fun forecasts(limit: Int): JSONArray {
        val arr = JSONArray()
        val c = readableDatabase.query("forecasts", null, null, null, null, null, "ts DESC, id DESC", limit.coerceIn(1, 2000).toString())
        c.use {
            while (it.moveToNext()) {
                arr.put(JSONObject().apply {
                    put("id", it.getLong(it.getColumnIndexOrThrow("id")))
                    put("ts", it.getLong(it.getColumnIndexOrThrow("ts")))
                    put("kind", it.getString(it.getColumnIndexOrThrow("kind")))
                    put("level", it.getInt(it.getColumnIndexOrThrow("level")))
                    val fi = it.getColumnIndexOrThrow("fg")
                    put("fg", if (it.isNull(fi)) JSONObject.NULL else it.getString(fi))
                    put("screen", it.getInt(it.getColumnIndexOrThrow("screen")) == 1)
                    put("predMs", it.getLong(it.getColumnIndexOrThrow("pred_ms")))
                    put("loMs", it.getLong(it.getColumnIndexOrThrow("lo_ms")))
                    put("hiMs", it.getLong(it.getColumnIndexOrThrow("hi_ms")))
                    put("rate", it.getDouble(it.getColumnIndexOrThrow("rate")))
                    val ri = it.getColumnIndexOrThrow("resolved_ts")
                    put("resolvedTs", if (it.isNull(ri)) JSONObject.NULL else it.getLong(ri))
                    val ai = it.getColumnIndexOrThrow("actual_ms")
                    put("actualMs", if (it.isNull(ai)) JSONObject.NULL else it.getLong(ai))
                    val ei = it.getColumnIndexOrThrow("error_ms")
                    put("errorMs", if (it.isNull(ei)) JSONObject.NULL else it.getLong(ei))
                    val ci = it.getColumnIndexOrThrow("covered")
                    put("covered", if (it.isNull(ci)) JSONObject.NULL else it.getInt(ci) == 1)
                    val oi = it.getColumnIndexOrThrow("outcome")
                    put("outcome", if (it.isNull(oi)) JSONObject.NULL else it.getString(oi))
                })
            }
        }
        return arr
    }

    // ------------------------------------------------------------- learning

    @Synchronized
    fun learningStats(): JSONObject {
        fun count(table: String): Long {
            val c = readableDatabase.rawQuery("SELECT COUNT(*) FROM $table", null)
            c.use { return if (it.moveToFirst()) it.getLong(0) else 0L }
        }
        fun minMax(): Pair<Long, Long> {
            val c = readableDatabase.rawQuery("SELECT MIN(ts), MAX(ts) FROM telemetry", null)
            c.use {
                if (it.moveToFirst() && !it.isNull(0)) return Pair(it.getLong(0), it.getLong(1))
            }
            return Pair(0L, 0L)
        }
        val (first, last) = minMax()
        return JSONObject().apply {
            put("telemetry", count("telemetry"))
            put("usage", count("usage_sessions"))
            put("apps", count("apps"))
            put("forecasts", count("forecasts"))
            put("firstTs", first)
            put("lastTs", last)
        }
    }

    @Synchronized
    fun clearLearningData() {
        val db = writableDatabase
        db.delete("telemetry", null, null)
        db.delete("usage_sessions", null, null)
        db.delete("forecasts", null, null)
        db.delete("apps", null, null)
    }

    companion object {
        private const val DB_NAME = "batterybot.db"
        private const val DB_VERSION = 2

        @Volatile
        private var instance: AppDatabase? = null

        fun get(context: Context): AppDatabase =
            instance ?: synchronized(this) {
                instance ?: AppDatabase(context).also { instance = it }
            }
    }
}

/** Convenience helpers for MethodChannel results. */
fun logsToJsonArray(rows: List<LogRow>): JSONArray {
    val arr = JSONArray()
    for (row in rows) arr.put(row.toJson())
    return arr
}

fun alarmsToJsonArray(rows: List<AlarmRecord>): JSONArray {
    val arr = JSONArray()
    for (a in rows) arr.put(a.toJson())
    return arr
}
