import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../core/diagnostics.dart';
import 'importers.dart';
import 'models/manga_entry.dart';
import 'storage.dart';

enum SortMode { recent, title, progress, rating }

/// Where a deleted title sat, so undo can put it back in the same place.
typedef RemovedEntry = ({int index, MangaEntry entry});

/// What merging a backup would do, worked out before anything changes so
/// the user can see it first.
class ImportPlan {
  /// Titles not on the shelf yet.
  final List<MangaEntry> added;

  /// Titles on the shelf where the file's copy is newer. Already carry the
  /// shelf's id, so applying them replaces in place.
  final List<MangaEntry> updated;

  /// Titles on the shelf where your copy is newer or the same. Left alone.
  final List<MangaEntry> skipped;

  const ImportPlan({
    required this.added,
    required this.updated,
    required this.skipped,
  }) : _planned = null;

  const ImportPlan._planned(
    this.added,
    this.updated,
    this.skipped,
    this._planned,
  );

  /// What [AppState.planMerge] was given, and which version of the shelf it
  /// compared against.
  final ({List<MangaEntry> imported, BackupSource source, int version})?
  _planned;

  bool get changesAnything => added.isNotEmpty || updated.isNotEmpty;
}

int _now() => DateTime.now().millisecondsSinceEpoch;

class AppState extends ChangeNotifier {
  final MangaStore _store;

  /// Called after every save, e.g. to refresh the home screen widget.
  final VoidCallback? onSaved;

  List<MangaEntry> _entries;
  SortMode sortMode;

  AppState(this._store, {this.onSaved})
    : _entries = _store.load(),
      sortMode =
          SortMode.values.asNameMap()[_store.loadSortMode()] ?? SortMode.recent;

  Future<void> settle() => _store.settle();

  Future<void> restoreCompanion(List<MangaEntry> incoming) async {
    await _store.save(incoming);
    _version++;
    _entries = incoming.toList();
    _takeOutsideChanges();
    _store.loadFailed = false;
    notifyListeners();
    onSaved?.call();
  }

  /// Read-only view, not a copy: cheap to read often. Take [snapshot] to
  /// keep the shelf as it is now.
  List<MangaEntry> get entries => UnmodifiableListView(_entries);

  /// The saved shelf was there but unreadable. Drives the recovery state.
  bool get loadFailed => _store.loadFailed;

  /// Counts in-memory changes, so a reload started before one never
  /// replaces it with an older copy.
  int _edits = 0;

  /// Changes whenever [_entries] does, also by a reload, so an [ImportPlan]
  /// made before is not applied as it is.
  int _version = 0;

  Future<void> _persist() async {
    _edits++;
    _version++;
    try {
      await _store.save(_entries);
    } catch (_) {
      // Memory must match what is saved, or the next unrelated save would
      // write this change after all.
      _entries = _store.load();
      notifyListeners();
      rethrow;
    }
    _takeOutsideChanges();
    notifyListeners();
    onSaved?.call();
  }

  /// The save kept titles the home screen widget changed while this list
  /// was older; take them so memory matches what was written.
  void _takeOutsideChanges() {
    if (!_store.hasOutsideChanges) return;
    var changed = false;
    for (var i = 0; i < _entries.length; i++) {
      final outside = _store.outsideVersion(_entries[i]);
      if (outside != null) {
        _entries[i] = outside;
        changed = true;
      }
    }
    if (changed) _version++;
  }

  /// Picks up changes written outside the app, e.g. by the home screen
  /// widget.
  Future<void> reloadFromDisk() async {
    final edits = _edits;
    final List<MangaEntry> fresh;
    try {
      fresh = await _store.reload();
    } catch (error, stack) {
      // Runs unawaited on resume; the shelf in memory stays as it is.
      Diagnostics.record(error, stack, source: 'manga reload');
      return;
    }
    // A change made meanwhile is newer and already queued to be saved.
    if (edits != _edits) return;
    _version++;
    _entries = fresh;
    notifyListeners();
  }

  MangaEntry? byId(String id) {
    for (final e in _entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  Future<void> _replace(MangaEntry next) async {
    final i = _entries.indexWhere((e) => e.id == next.id);
    if (i < 0) throw StateError('This title is no longer on your shelf.');
    _entries[i] = next;
    await _persist();
  }

  // ------------------------------------------------------------- queries

  int countFor(ShelfStatus status) =>
      _entries.where((e) => e.status == status).length;

  List<MangaEntry> visible(ShelfStatus status, String search) {
    final q = search.trim().toLowerCase();
    final list = _entries
        .where(
          (e) =>
              e.status == status &&
              (q.isEmpty || e.title.toLowerCase().contains(q)),
        )
        .toList();
    switch (sortMode) {
      case SortMode.recent:
        // By activity, except shelves of things not being read, which go
        // by when they were added.
        if (status == ShelfStatus.dropped || status == ShelfStatus.planned) {
          list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
        } else {
          list.sort((a, b) => b.lastUpdated.compareTo(a.lastUpdated));
        }
      case SortMode.title:
        list.sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
        );
      case SortMode.progress:
        list.sort((a, b) => b.progress.compareTo(a.progress));
      case SortMode.rating:
        list.sort((a, b) => b.rating.compareTo(a.rating));
    }
    return list;
  }

  /// A title already on the shelf under the same name, written loosely
  /// ("Kaguya-sama: Love Is War" matches "kaguya sama love is war").
  MangaEntry? findDuplicate(String title, {String? exceptId}) {
    final key = MangaEntry.titleKey(title);
    if (key.isEmpty) return null;
    for (final e in _entries) {
      if (e.id != exceptId && MangaEntry.titleKey(e.title) == key) return e;
    }
    return null;
  }

  Future<void> restoreSort(SortMode mode) async {
    await _store.saveSortMode(mode.name);
    sortMode = mode;
    notifyListeners();
  }

  void setSort(SortMode mode) {
    sortMode = mode;
    notifyListeners();
    // Losing the sort is harmless; an uncaught async error is not.
    unawaited(
      _store.saveSortMode(mode.name).catchError((Object error, StackTrace st) {
        Diagnostics.record(error, st, source: 'manga sort save');
      }),
    );
  }

  // ------------------------------------------------------------- changes

  Future<void> add(MangaEntry entry) async {
    _entries.insert(0, entry);
    await _persist();
  }

  Future<void> update(MangaEntry entry) => _replace(entry);

  /// Returns where the title was, for [restoreRemoved]. Null if it was
  /// already gone.
  Future<RemovedEntry?> remove(String id) async {
    final i = _entries.indexWhere((e) => e.id == id);
    if (i < 0) return null;
    final entry = _entries.removeAt(i);
    await _persist();
    return (index: i, entry: entry);
  }

  /// Undo for [remove].
  Future<void> restoreRemoved(RemovedEntry removed) async {
    if (_entries.any((e) => e.id == removed.entry.id)) return;
    _entries.insert(removed.index.clamp(0, _entries.length), removed.entry);
    await _persist();
  }

  /// Steps the chapter by [dir] and logs it, or the volume for a title
  /// followed by volume. Stepping forward on a title
  /// that is planned or on hold puts it back on reading. Returns the entry
  /// as it was, or null when nothing changed.
  Future<MangaEntry?> bumpChapter(String id, int dir) async {
    final before = byId(id);
    if (before == null) return null;
    if (dir > 0 && before.isDone) return null;
    if (dir < 0 && before.position <= 0) return null;
    final now = _now();
    var next = before.countsVolumes
        ? before.recordVolume(before.currentVolume + dir, now: now)
        : before.recordProgress(before.currentChapter + dir, now: now);
    if (dir > 0 &&
        (next.status == ShelfStatus.planned ||
            next.status == ShelfStatus.onHold)) {
      next = next.moveTo(ShelfStatus.reading, now: now);
    }
    await _replace(next);
    return before;
  }

  /// Returns the entry as it was, for undo.
  Future<MangaEntry?> setStatus(String id, ShelfStatus status) async {
    final before = byId(id);
    if (before == null || before.status == status) return null;
    await _replace(before.moveTo(status, now: _now()));
    return before;
  }

  Future<void> setRating(String id, num rating) async {
    final e = byId(id);
    if (e != null) {
      await _replace(e.copyWith(rating: rating, lastUpdated: _now()));
    }
  }

  /// Starts a finished title over. Returns the entry as it was, for undo.
  Future<MangaEntry?> startReread(String id) async {
    final before = byId(id);
    if (before == null) return null;
    await _replace(before.startReread(now: _now()));
    return before;
  }

  /// Whole shelf as it is now, for undoing changes to many titles.
  /// Entries are immutable, so a shallow copy is enough.
  List<MangaEntry> snapshot() => List.of(_entries);

  /// Swaps the whole shelf. Used by Replace imports and by undo.
  Future<void> replaceAll(List<MangaEntry> items) async {
    _entries = List.of(items);
    await _persist();
  }

  /// Undo for a change to [ids] only: their copies in [before] come back,
  /// those that were not there go, and every other title keeps any edit
  /// made since.
  Future<void> restoreSome(List<MangaEntry> before, Set<String> ids) async {
    final now = {for (final e in _entries) e.id: e};
    final earlier = {for (final e in before) e.id};
    _entries = [
      for (final e in before)
        if (ids.contains(e.id)) e else ?now[e.id],
      // Titles added since the snapshot, other than by the undone change.
      for (final e in _entries)
        if (!earlier.contains(e.id) && !ids.contains(e.id)) e,
    ];
    await _persist();
  }

  Future<void> setStatusMany(Set<String> ids, ShelfStatus status) async {
    final now = _now();
    _entries = [
      for (final e in _entries)
        ids.contains(e.id) ? e.moveTo(status, now: now) : e,
    ];
    await _persist();
  }

  Future<void> removeMany(Set<String> ids) async {
    _entries = _entries.where((e) => !ids.contains(e.id)).toList();
    await _persist();
  }

  // -------------------------------------------------------------- import

  /// Matches each incoming title to the shelf by id, or by title so a copy
  /// from another app does not duplicate. A match only wins when its
  /// [MangaEntry.lastUpdated] is newer, so an old backup can never roll
  /// your progress back.
  ///
  /// Only the app's own backups from [source] always carry volumes, so only
  /// there does 0 mean none read. An Anime-Planet list also restores what
  /// older versions lost when they imported it.
  /// The chapter a merge keeps, or null for the file's own. Another
  /// tracker's file never moves progress back (it has no edit times, so it
  /// counts as new), and never past the total the merge keeps.
  static int? _mergedChapter(MangaEntry mine, MangaEntry inc, bool partial) {
    // A file that only counts volumes says nothing about chapters.
    if (partial && inc.countsVolumes) return mine.currentChapter;
    var chapter = inc.currentChapter;
    if (partial && chapter < mine.currentChapter) chapter = mine.currentChapter;
    final total = inc.totalChapters ?? mine.totalChapters;
    if (total != null && total > 0 && chapter > total) chapter = total;
    return chapter == inc.currentChapter ? null : chapter;
  }

  /// The volume a merge keeps, or null for the file's own; never past the
  /// total the merge keeps.
  static int? _mergedVolume(MangaEntry mine, MangaEntry inc, bool partial) {
    var volume = partial && inc.currentVolume == 0
        ? mine.currentVolume
        : inc.currentVolume;
    final total = inc.totalVolumes ?? (partial ? mine.totalVolumes : null);
    if (total != null && total > 0 && volume > total) volume = total;
    return volume == inc.currentVolume ? null : volume;
  }

  ImportPlan planMerge(
    List<MangaEntry> imported, {
    BackupSource source = BackupSource.mangaCompanion,
  }) {
    final partial = source != BackupSource.mangaCompanion;
    // A file can list the same title twice; keep its newest copy. Only the
    // exact title counts: "Re:Zero" and "Re Zero" in one file are both kept.
    final byTitle = <String, MangaEntry>{};
    for (final inc in imported) {
      final key = inc.title.trim().toLowerCase();
      final seen = byTitle[key];
      if (seen == null || inc.lastUpdated > seen.lastUpdated) {
        byTitle[key] = inc;
      }
    }

    // Indexed once, so a big file against a big shelf stays linear.
    final mineById = {for (final e in _entries) e.id: e};
    final mineByKey = <String, MangaEntry>{};
    for (final e in _entries) {
      mineByKey.putIfAbsent(MangaEntry.titleKey(e.title), () => e);
    }

    final added = <MangaEntry>[];
    final updated = <MangaEntry>[];
    final skipped = <MangaEntry>[];
    // Two incoming titles must never claim one entry or share an id.
    // Exact ids are matched first, so the order of the file does not matter.
    final usedIds = mineById.keys.toSet();
    final matches = <String, MangaEntry>{};
    final claimed = <String>{};
    for (final MapEntry(key: key, value: inc) in byTitle.entries) {
      final mine = mineById[inc.id];
      if (mine != null && claimed.add(mine.id)) matches[key] = mine;
    }
    for (final MapEntry(key: key, value: inc) in byTitle.entries) {
      final mine = mineByKey[MangaEntry.titleKey(inc.title)];
      if (!matches.containsKey(key) && mine != null && claimed.add(mine.id)) {
        matches[key] = mine;
      }
    }
    for (final MapEntry(key: key, value: inc) in byTitle.entries) {
      final mine = matches[key];
      if (mine == null) {
        added.add(
          usedIds.add(inc.id) ? inc : inc.copyWith(id: MangaEntry.newId()),
        );
        continue;
      }
      final legacy =
          source == BackupSource.animePlanet && _isLegacyCopy(mine, inc);
      // Older versions saved the start as the added date too. One that still
      // matches was never edited; use the file's, even if it has none.
      final replaceStart = legacy && mine.startedAt == mine.addedAt;
      if (inc.lastUpdated <= mine.lastUpdated) {
        if (legacy && _lostDetails(mine, inc)) {
          updated.add(
            mine.copyWith(
              rating: inc.rating,
              currentVolume: inc.currentVolume,
              totalVolumes: inc.totalVolumes,
              countsVolumes: inc.countsVolumes,
              addedAt: inc.addedAt,
              startedAt: replaceStart ? inc.startedAt : mine.startedAt,
            ),
          );
        } else {
          skipped.add(inc);
        }
        continue;
      }
      final keepUnit =
          partial &&
          inc.currentChapter == 0 &&
          (mine.currentChapter > 0 || !inc.countsVolumes);
      final chapter = _mergedChapter(mine, inc, partial);
      final volume = _mergedVolume(mine, inc, partial);
      // Mihon marks every unfinished favourite as reading; it knows nothing
      // of on hold, dropped or planned. New progress still moves a planned,
      // on-hold or finished title to reading, as stepping a chapter does.
      final advanced =
          (chapter ?? inc.currentChapter) > mine.currentChapter ||
          (volume ?? inc.currentVolume) > mine.currentVolume;
      final keepStatus =
          source == BackupSource.mihon &&
          inc.status != ShelfStatus.read &&
          (mine.status == ShelfStatus.dropped || !advanced);
      // Other trackers' files carry less than ours (no cover, no rating,
      // no history), so keep what the shelf has wherever the file is blank.
      updated.add(
        inc.copyWith(
          id: mine.id,
          addedAt: legacy || inc.addedAt < mine.addedAt
              ? inc.addedAt
              : mine.addedAt,
          coverUrl: inc.coverUrl.isEmpty ? mine.coverUrl : null,
          readUrl: inc.readUrl.isEmpty ? mine.readUrl : null,
          status: keepStatus ? mine.status : null,
          // A file that only counts volumes says nothing about chapters.
          currentChapter: chapter,
          totalChapters: inc.totalChapters ?? mine.totalChapters,
          currentVolume: volume,
          totalVolumes:
              inc.totalVolumes ?? (partial ? mine.totalVolumes : null),
          countsVolumes: keepUnit ? mine.countsVolumes : null,
          rating: inc.rating == 0 ? mine.rating : null,
          rereads: inc.rereads == 0 ? mine.rereads : null,
          startedAt: replaceStart
              ? inc.startedAt
              : inc.startedAt ?? mine.startedAt,
          finishedAt: inc.finishedAt ?? mine.finishedAt,
          history: inc.history.isEmpty ? mine.history : null,
          collection: inc.collection.isTracked ? null : mine.collection,
        ),
      );
    }
    return ImportPlan._planned(added, updated, skipped, (
      imported: imported,
      source: source,
      version: _version,
    ));
  }

  /// Older versions saved [inc]'s start as local midnight on its UTC date.
  /// Later versions keep the exact time, so a repaired copy, or one they
  /// imported, never matches.
  static bool _isLegacyCopy(MangaEntry mine, MangaEntry inc) {
    final utc = DateTime.fromMillisecondsSinceEpoch(inc.addedAt, isUtc: true);
    final midnight = DateTime(
      utc.year,
      utc.month,
      utc.day,
    ).millisecondsSinceEpoch;
    return mine.addedAt == midnight && inc.addedAt != midnight;
  }

  /// [mine] still holds what older versions saved for [inc]: the same shelf
  /// and chapter, no reading logged, no volumes and a whole-star rating.
  static bool _lostDetails(MangaEntry mine, MangaEntry inc) =>
      mine.status == inc.status &&
      mine.currentChapter == inc.currentChapter &&
      mine.history.isEmpty &&
      mine.currentVolume == 0 &&
      mine.totalVolumes == null &&
      mine.rating == inc.rating.round();

  /// Applies [plan], worked out again if the shelf changed since it was
  /// made (an edit, or a reload while the preview was open), so it never
  /// writes back stale copies. Returns the plan that was applied.
  Future<ImportPlan> applyMerge(ImportPlan plan) async {
    final planned = plan._planned;
    if (planned != null && planned.version != _version) {
      plan = planMerge(planned.imported, source: planned.source);
    }
    for (final next in plan.updated) {
      final i = _entries.indexWhere((e) => e.id == next.id);
      if (i >= 0) _entries[i] = next;
    }
    _entries.addAll(plan.added);
    await _persist();
    return plan;
  }

  String exportJson() => MangaStore.toExportJson(_entries);

  // --------------------------------------------------------------- stats

  int get totalChaptersRead =>
      _entries.fold(0, (sum, e) => sum + e.currentChapter);

  int get totalVolumesRead =>
      _entries.fold(0, (sum, e) => sum + e.currentVolume);

  double get averageRating {
    final rated = _entries.where(
      (e) => e.status == ShelfStatus.read && e.rating > 0,
    );
    if (rated.isEmpty) return 0;
    return rated.fold<num>(0, (s, e) => s + e.rating) / rated.length;
  }
}
