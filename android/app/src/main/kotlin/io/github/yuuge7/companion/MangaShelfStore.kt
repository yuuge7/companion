package io.github.yuuge7.companion

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.util.Calendar

/**
 * The shelf as the Flutter app saves it: one JSON array string in the
 * plugin's SharedPreferences file. The widget reads and edits it in place,
 * mirroring the app's own rules in lib/models/manga_entry.dart.
 */
object MangaShelfStore {
    private const val PREFS = "FlutterSharedPreferences"
    private const val KEY = "flutter.manga-entries-v1"

    /** Same as MangaEntry._foldWindow: steps this close fold into one event. */
    private const val FOLD_MS = 30L * 60 * 1000

    /** Called on the main thread after the widget changes the shelf. */
    @Volatile
    var onChanged: (() -> Unit)? = null

    /** Serializes every widget write in this process. */
    private val lock = Any()

    private fun raw(context: Context): String? =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY, null)

    private fun parse(raw: String?): JSONArray? {
        if (raw == null) return JSONArray()
        return try {
            JSONArray(raw)
        } catch (e: Exception) {
            null // damaged; never overwrite it from here
        }
    }

    fun load(context: Context): JSONArray? = parse(raw(context))

    /**
     * Applies [change] to a fresh copy of the shelf. The app shares this
     * in-memory preferences instance, so the shelf is read again right before
     * writing; if the app saved meanwhile, the change is redone on top of it.
     */
    private fun update(context: Context, change: (JSONArray) -> Boolean): Boolean {
        return synchronized(lock) {
            repeat(3) {
                val before = raw(context)
                val shelf = parse(before) ?: return false
                if (!change(shelf)) return false
                if (raw(context) == before) {
                    // A failed write must not show as a saved change.
                    return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                        .edit().putString(KEY, shelf.toString()).commit()
                }
            }
            false // the app kept saving; the tap is dropped rather than overwrite it
        }
    }

    /** Titles on the reading shelf, most recently touched first. */
    fun reading(shelf: JSONArray): List<JSONObject> =
        (0 until shelf.length())
            .mapNotNull { shelf.optJSONObject(it) }
            .filter { it.optString("status", "reading") == "reading" }
            .sortedByDescending { it.optLong("lastUpdated") }

    private fun count(e: JSONObject, key: String): Int? =
        if (e.isNull(key)) null else e.optInt(key).takeIf { it > 0 }

    /** Same as MangaEntry.countsVolumes; missing means chapters. */
    fun countsVolumes(e: JSONObject): Boolean = e.optBoolean("countsVolumes")

    fun position(e: JSONObject): Int =
        e.optInt(if (countsVolumes(e)) "currentVolume" else "currentChapter")

    fun total(e: JSONObject): Int? =
        count(e, if (countsVolumes(e)) "totalVolumes" else "totalChapters")

    fun isDone(e: JSONObject): Boolean {
        val total = total(e) ?: return false
        return position(e) >= total
    }

    private fun find(shelf: JSONArray, id: String): JSONObject? =
        (0 until shelf.length())
            .mapNotNull { shelf.optJSONObject(it) }
            .firstOrNull { it.optString("id") == id }

    /** One chapter forward, logged in the title's history, or one volume. */
    fun bump(context: Context, id: String): Boolean = update(context) { shelf ->
        val e = find(shelf, id) ?: return@update false
        if (isDone(e)) return@update false
        val now = System.currentTimeMillis()
        val volumes = countsVolumes(e)
        val from = position(e)
        e.put(if (volumes) "currentVolume" else "currentChapter", from + 1)
        e.put("lastUpdated", now)
        if (e.isNull("startedAt")) e.put("startedAt", now)
        val status = e.optString("status")
        if (status == "planned" || status == "on-hold") e.put("status", "reading")
        // History counts chapters, so volumes are not logged.
        if (!volumes) appendEvent(e, now, from, from + 1)
        true
    }

    fun markRead(context: Context, id: String): Boolean = update(context) { shelf ->
        val e = find(shelf, id) ?: return@update false
        val now = System.currentTimeMillis()
        e.put("status", "read")
        e.put("lastUpdated", now)
        e.put("finishedAt", now)
        true
    }

    /** Mirrors MangaEntry.appendEvent. */
    private fun appendEvent(e: JSONObject, now: Long, from: Int, to: Int) {
        val history = e.optJSONArray("history") ?: JSONArray().also { e.put("history", it) }
        val last = if (history.length() > 0) history.optJSONArray(history.length() - 1) else null
        if (last != null && last.length() >= 3) {
            val lastAt = last.optLong(0)
            val lastFrom = last.optInt(1)
            val lastTo = last.optInt(2)
            if (lastTo == from && now - lastAt < FOLD_MS && sameDay(lastAt, now)) {
                history.remove(history.length() - 1)
                if (lastFrom != to) history.put(JSONArray().put(now).put(lastFrom).put(to))
                return
            }
        }
        history.put(JSONArray().put(now).put(from).put(to))
    }

    private fun sameDay(a: Long, b: Long): Boolean {
        val x = Calendar.getInstance().apply { timeInMillis = a }
        val y = Calendar.getInstance().apply { timeInMillis = b }
        return x.get(Calendar.YEAR) == y.get(Calendar.YEAR) &&
            x.get(Calendar.DAY_OF_YEAR) == y.get(Calendar.DAY_OF_YEAR)
    }
}
