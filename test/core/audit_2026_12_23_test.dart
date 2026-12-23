import 'dart:convert';

import 'package:companion/anime/anime_backup.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/film/models/shelf_entry.dart';
import 'package:companion/film/storage.dart';
import 'package:companion/manga/app_state.dart';
import 'package:companion/manga/csv_export.dart';
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Behaves like the plugin: a value is cached before it is written, and a
/// failed write leaves it in the cache until [reload].
class _CachingPrefs implements SharedPreferences {
  final _disk = <String, Object>{};
  final _cache = <String, Object>{};
  bool failWrites = false;

  @override
  String? getString(String key) => _cache[key] as String?;

  @override
  Future<bool> setString(String key, String value) async {
    _cache[key] = value;
    if (failWrites) return false;
    _disk[key] = value;
    return true;
  }

  @override
  Future<void> reload() async => _cache
    ..clear()
    ..addAll(_disk);

  /// What the home screen widget does: edits the saved shelf on disk,
  /// behind the app's cache.
  void widgetChanges(
    String id,
    Map<String, dynamic> Function(Map<String, dynamic>) change,
  ) {
    final rows = jsonDecode(_disk['manga-entries-v1']! as String) as List;
    _disk['manga-entries-v1'] = jsonEncode([
      for (final row in rows.cast<Map<String, dynamic>>())
        row['id'] == id ? change({...row}) : row,
    ]);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

MangaEntry _manga(String id, String title) =>
    MangaEntry(id: id, title: title, addedAt: 1, lastUpdated: 1);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('manga: a failed save never shows as saved', () {
    test('an added title that could not be saved is not kept', () async {
      final prefs = _CachingPrefs();
      final state = AppState(MangaStore(prefs));
      await state.add(_manga('a', 'Saved'));
      prefs.failWrites = true;
      await expectLater(state.add(_manga('b', 'Unsaved')), throwsStateError);
      expect(state.entries.map((e) => e.id), ['a']);
      // The next successful save must not write the failed change after all.
      prefs.failWrites = false;
      await state.setRating('a', 4);
      expect(MangaStore(prefs).load().map((e) => e.id), ['a']);
    });

    test('a step that could not be saved is undone', () async {
      final prefs = _CachingPrefs();
      final state = AppState(MangaStore(prefs));
      await state.add(_manga('a', 'Title'));
      prefs.failWrites = true;
      await expectLater(state.bumpChapter('a', 1), throwsStateError);
      expect(state.byId('a')!.currentChapter, 0);
    });
  });

  group('CSV exports never start a cell with a formula after blanks', () {
    const formula = ' =HYPERLINK("http://example.com")';

    test('manga', () {
      final csv = toCsv([_manga('a', formula)]);
      expect(csv, contains("'$formula".replaceAll('"', '""')));
    });

    test('film', () {
      final csv = ShelfStore.toCsv([
        ShelfEntry.fromJson({'title': formula}),
      ]);
      expect(csv, contains("'$formula".replaceAll('"', '""')));
    });

    test('anime', () {
      final csv = AnimeBackup.csv([AnimeEntry(title: 'A', note: formula)]);
      expect(csv, contains("'$formula".replaceAll('"', '""')));
    });
  });

  group('manga: the app never writes over a widget tap', () {
    Map<String, dynamic> bump(Map<String, dynamic> row) => row
      ..['currentChapter'] = (row['currentChapter'] as int) + 1
      ..['lastUpdated'] = 99;

    Future<(_CachingPrefs, AppState)> shelf() async {
      final prefs = _CachingPrefs();
      final state = AppState(MangaStore(prefs));
      await state.add(_manga('x', 'Widget title'));
      await state.add(_manga('y', 'App title'));
      return (prefs, state);
    }

    test('an edit to another title keeps the tap', () async {
      final (prefs, state) = await shelf();
      prefs.widgetChanges('x', bump);
      await state.setRating('y', 3);
      expect(state.byId('x')!.currentChapter, 1);
      final saved = MangaStore(prefs);
      expect(
        {for (final e in saved.load()) e.id: (e.currentChapter, e.rating)},
        {'x': (1, 0), 'y': (0, 3)},
      );
    });

    test('an edit to the same title wins over the tap', () async {
      final (prefs, state) = await shelf();
      prefs.widgetChanges('x', bump);
      await state.setRating('x', 4);
      final x = MangaStore(prefs).load().firstWhere((e) => e.id == 'x');
      expect((x.currentChapter, x.rating), (0, 4));
    });

    test('a second tap after the app caught up is kept too', () async {
      final (prefs, state) = await shelf();
      prefs.widgetChanges('x', bump);
      await state.setRating('y', 1);
      prefs.widgetChanges('x', bump);
      await state.setRating('y', 2);
      expect(state.byId('x')!.currentChapter, 2);
      expect(
        MangaStore(prefs).load().firstWhere((e) => e.id == 'x').currentChapter,
        2,
      );
    });

    test('saves queued before the app caught up keep the tap', () async {
      final (prefs, state) = await shelf();
      prefs.widgetChanges('x', bump);
      final first = state.setRating('y', 1);
      final second = state.setRating('y', 2);
      await Future.wait([first, second]);
      expect(
        MangaStore(prefs).load().firstWhere((e) => e.id == 'x').currentChapter,
        1,
      );
      expect(state.byId('x')!.currentChapter, 1);
    });

    test("undo of the app's own change still goes back", () async {
      final (prefs, state) = await shelf();
      final before = state.snapshot();
      await state.setStatus('x', ShelfStatus.dropped);
      await state.restoreSome(before, {'x'});
      expect(
        MangaStore(prefs).load().firstWhere((e) => e.id == 'x').status,
        ShelfStatus.reading,
      );
    });

    test('a title removed in the app stays removed', () async {
      final (prefs, state) = await shelf();
      prefs.widgetChanges('x', bump);
      await state.remove('x');
      expect(MangaStore(prefs).load().map((e) => e.id), ['y']);
    });
  });
}
