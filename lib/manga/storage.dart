import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/backup_type.dart';
import 'models/manga_entry.dart';

/// Persists the list as one JSON array string
class MangaStore {
  final String key;
  final String sortKey;

  final SharedPreferences _prefs;
  MangaStore(
    this._prefs, {
    this.key = 'manga-entries-v1',
    this.sortKey = 'manga-sort-mode',
  });

  /// True when the saved blob existed but could not be read back. The UI
  /// shows a recovery state for this instead of pretending the shelf is
  /// empty.
  bool loadFailed = false;

  /// True when loading gave entries that shared an id new ones. Save the
  /// loaded list so the home screen widget sees the same ids.
  bool repairedIds = false;

  /// Rows of the saved list that could not be read and were left out. The
  /// next save keeps a copy of the saved data first, so they are never
  /// silently lost.
  int skippedOnLoad = 0;
  Future<void> _writes = Future.value();
  Future<void> settle() => _writes;
  Future<void> _write(Future<void> Function() action) {
    final result = _writes.then((_) => action());
    _writes = result.catchError((Object _) {});
    return result;
  }

  static Future<MangaStore> open() async =>
      MangaStore(await SharedPreferences.getInstance());

  /// The saved list as this store last read or wrote it, and each title in
  /// it by id. A different list on disk was written by someone else: the
  /// home screen widget.
  String? _known;
  Map<String, String> _knownTitles = {};

  /// Titles the widget changed that the app's memory may not have yet: the
  /// widget's copy, and every earlier copy it replaced. Kept until the app
  /// either takes the widget's copy or edits the title itself.
  final _outside = <String, ({MangaEntry entry, Set<String> replaced})>{};

  static String _encode(MangaEntry e) => jsonEncode(e.toJson());

  void _remember(String? raw, Iterable<MangaEntry> entries) {
    _known = raw;
    _knownTitles = {for (final e in entries) e.id: _encode(e)};
  }

  List<MangaEntry> load() {
    loadFailed = false;
    repairedIds = false;
    skippedOnLoad = 0;
    _outside.clear();
    _remember(null, const []);
    final raw = _prefs.getString(key);
    if (raw == null) return [];
    try {
      final decoded = jsonDecode(raw);
      requireBackupType(decoded, CompanionMode.manga);
      if (decoded is! List) {
        loadFailed = true;
        return [];
      }
      final (:entries, :skipped) = _readRows(decoded);
      skippedOnLoad = skipped;
      final unique = MangaEntry.withUniqueIds(entries);
      repairedIds = !identical(unique, entries);
      _remember(raw, unique);
      return unique;
    } catch (_) {
      loadFailed = true;
      return [];
    }
  }

  /// Whether a save kept titles the widget changed, which the app has not
  /// taken yet with [outsideVersion].
  bool get hasOutsideChanges => _outside.isNotEmpty;

  /// The widget's copy of [current], when [current] is still the copy the
  /// widget changed. The app takes these after a save, so its memory matches
  /// what was written.
  MangaEntry? outsideVersion(MangaEntry current) {
    final outside = _outside[current.id];
    if (outside == null) return null;
    return outside.replaced.contains(_encode(current)) ? outside.entry : null;
  }

  /// Notes titles the widget changed since this store last read or wrote
  /// the list. Never fails a save: without a readable copy, nothing is noted.
  Future<void> _noteOutsideChanges() async {
    if (loadFailed || _known == null) return;
    try {
      await _prefs.reload();
    } catch (_) {
      return;
    }
    final raw = _prefs.getString(key);
    if (raw == null || raw == _known) return;
    final List rows;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      rows = decoded;
    } catch (_) {
      return;
    }
    for (final entry in _readRows(rows).entries) {
      final known = _knownTitles[entry.id];
      if (known == null) continue;
      final copy = _encode(entry);
      if (copy == known) continue;
      // A second tap replaces both the first tap's copy and, if the app has
      // not caught up yet, the app's own older copy.
      _outside[entry.id] = (
        entry: entry,
        replaced: {...?_outside[entry.id]?.replaced, known},
      );
    }
  }

  /// [entries] with the widget's copy of each title the app has not edited
  /// since the widget changed it. A title both changed keeps the app's edit.
  List<MangaEntry> _withOutsideChanges(List<MangaEntry> entries) {
    if (_outside.isEmpty) return entries;
    final present = <String>{};
    final merged = <MangaEntry>[];
    for (final e in entries) {
      present.add(e.id);
      final outside = _outside[e.id];
      if (outside != null && outside.replaced.contains(_encode(e))) {
        merged.add(outside.entry);
        continue;
      }
      // Caught up, or edited in the app: either way the app's copy rules now.
      _outside.remove(e.id);
      merged.add(e);
    }
    // Removed in the app.
    _outside.removeWhere((id, _) => !present.contains(id));
    return merged;
  }

  /// Re-reads from disk, dropping the in-memory cache. Needed after the
  /// home screen widget writes to the same store.
  Future<List<MangaEntry>> reload() async {
    // Queued like a write, so no save can land between the re-read and
    // the parse.
    late List<MangaEntry> fresh;
    await _write(() async {
      await _prefs.reload();
      fresh = load();
    });
    return fresh;
  }

  /// Writes [entries], keeping what the home screen widget changed meanwhile
  /// in titles the app did not edit: the app's list was read before the tap.
  /// Afterwards, [outsideVersion] gives the app those titles as written.
  Future<void> save(List<MangaEntry> entries) {
    final mine = List.of(entries);
    return _write(() async {
      await _noteOutsideChanges();
      final next = _withOutsideChanges(mine);
      final titles = [for (final e in next) _encode(e)];
      // The same text jsonEncode gives the whole list.
      final raw = '[${titles.join(',')}]';
      // Rows skipped on load are still in the saved data; keep that copy
      // before this save writes over them.
      if (loadFailed || skippedOnLoad > 0) {
        final damaged = _prefs.getString(key);
        if (damaged != null &&
            !await _set(
              '$key-damaged-${DateTime.now().millisecondsSinceEpoch}',
              damaged,
            )) {
          throw StateError('Could not preserve damaged manga data.');
        }
      }
      if (!await _set(key, raw)) {
        throw StateError('Manga could not be saved.');
      }
      _known = raw;
      _knownTitles = {
        for (var i = 0; i < next.length; i++) next[i].id: titles[i],
      };
      // Saved data is readable again; only the original damage is kept.
      loadFailed = false;
      repairedIds = false;
      skippedOnLoad = 0;
    });
  }

  /// SharedPreferences caches a value before writing it, so after a failed
  /// write [load] would return data that was never saved. False or an error
  /// re-reads the cache from disk first.
  Future<bool> _set(String name, String value) async {
    final bool saved;
    try {
      saved = await _prefs.setString(name, value);
    } catch (_) {
      await _resync();
      rethrow;
    }
    if (!saved) await _resync();
    return saved;
  }

  Future<void> _resync() async {
    try {
      await _prefs.reload();
    } catch (_) {
      // Nothing better to read; the caller reports the failed save.
    }
  }

  /// Name of the last chosen sort, or null if none was ever picked.
  String? loadSortMode() => _prefs.getString(sortKey);

  Future<void> saveSortMode(String name) => _write(() async {
    if (!await _prefs.setString(sortKey, name)) {
      throw StateError('Manga sort could not be saved.');
    }
  });

  /// Reads each row on its own, so one malformed row (say `"title": 5`)
  /// never costs the rest. [skipped] counts the rows left out.
  static ({List<MangaEntry> entries, int skipped}) _readRows(List rows) {
    final entries = <MangaEntry>[];
    var skipped = 0;
    for (final row in rows) {
      try {
        entries.add(MangaEntry.fromJson(row as Map<String, dynamic>));
      } catch (_) {
        skipped++;
      }
    }
    return (entries: entries, skipped: skipped);
  }

  /// Returns null when the file is not a JSON array of entries.
  static List<MangaEntry>? parseExport(String raw) =>
      parseExportRows(raw)?.entries;

  /// [parseExport], also counting the rows that could not be read.
  static ({List<MangaEntry> entries, int skipped})? parseExportRows(
    String raw,
  ) {
    try {
      final decoded = jsonDecode(raw);
      requireBackupType(decoded, CompanionMode.manga);
      if (decoded is! List) return null;
      final (:entries, :skipped) = _readRows(decoded);
      return (
        entries: MangaEntry.withUniqueIds(
          entries.where((e) => e.title.trim().isNotEmpty).toList(),
        ),
        skipped: skipped,
      );
    } catch (_) {
      return null;
    }
  }

  static String toExportJson(List<MangaEntry> entries) =>
      const JsonEncoder.withIndent('  ')
          .convert(entries.map((e) => e.toJson()).toList());
}
