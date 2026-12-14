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

  List<MangaEntry> load() {
    loadFailed = false;
    repairedIds = false;
    skippedOnLoad = 0;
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
      return unique;
    } catch (_) {
      loadFailed = true;
      return [];
    }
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

  Future<void> save(List<MangaEntry> entries) {
    final raw = jsonEncode(entries.map((e) => e.toJson()).toList());
    return _write(() async {
      // Rows skipped on load are still in the saved data; keep that copy
      // before this save writes over them.
      if (loadFailed || skippedOnLoad > 0) {
        final damaged = _prefs.getString(key);
        if (damaged != null &&
            !await _prefs.setString(
              '$key-damaged-${DateTime.now().millisecondsSinceEpoch}',
              damaged,
            )) {
          throw StateError('Could not preserve damaged manga data.');
        }
      }
      if (!await _prefs.setString(key, raw)) {
        throw StateError('Manga could not be saved.');
      }
      // Saved data is readable again; only the original damage is kept.
      loadFailed = false;
      repairedIds = false;
      skippedOnLoad = 0;
    });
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
