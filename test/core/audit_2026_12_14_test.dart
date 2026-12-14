import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion/anime/anime_entry.dart';
import 'package:companion/books/services/book_lookup.dart';
import 'package:companion/books/services/storage_service.dart';
import 'package:companion/core/import_text.dart';
import 'package:companion/core/physical_collection.dart';
import 'package:companion/film/app_state.dart' as film;
import 'package:companion/film/import_plan.dart';
import 'package:companion/film/models/shelf_entry.dart';
import 'package:companion/film/storage.dart';
import 'package:companion/manga/importers.dart';
import 'package:companion/manga/models/manga_entry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

ShelfEntry _film(String title, {int updated = 10}) => ShelfEntry(
  id: title,
  title: title,
  year: 1995,
  runtime: 90,
  addedAt: 1,
  lastUpdated: updated,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('volume ranges', () {
    test('overlapping ranges merge into sorted unique volumes', () {
      expect(PhysicalCollection.parseVolumes('7, 1-4, 3-5, 9, 4'), [
        1,
        2,
        3,
        4,
        5,
        7,
        9,
      ]);
    });

    test('a pasted wall of wide ranges stays fast', () {
      final text = List.filled(1000, '1-10000').join(',');
      final watch = Stopwatch()..start();
      final volumes = PhysicalCollection.parseVolumes(text);
      watch.stop();
      expect(volumes.length, 10000);
      expect(volumes.first, 1);
      expect(volumes.last, 10000);
      expect(watch.elapsedMilliseconds, lessThan(500));
    });
  });

  group('manga entries from files', () {
    test('timestamps outside DateTime range never reach the shelf', () {
      final entry = MangaEntry.fromJson({
        'title': 'Far future',
        'lastUpdated': 9000000000000000,
        'addedAt': -9000000000000000,
        'startedAt': 9000000000000000,
        'history': [
          [9000000000000001, 0, 1],
          [1000, 0, 1],
        ],
      });
      expect(entry.lastUpdated.abs(), lessThanOrEqualTo(MangaEntry.maxTime));
      expect(entry.addedAt.abs(), lessThanOrEqualTo(MangaEntry.maxTime));
      expect(entry.startedAt, isNull);
      expect(entry.history.map((e) => e.at), [1000]);
      // Building a date from every timestamp must not throw.
      DateTime.fromMillisecondsSinceEpoch(entry.lastUpdated);
    });

    test('non-finite and oversized counts are tamed', () {
      final entry = MangaEntry.fromJson({
        'title': 'Huge',
        'currentChapter': double.infinity,
        'totalChapters': 5000000,
        'rereads': double.nan,
      });
      expect(entry.currentChapter, 0);
      expect(entry.totalChapters, MangaEntry.maxCount);
      expect(entry.rereads, 0);
    });

    test('an infinite Anime-Planet chapter does not abort the import', () {
      final rows = parseAnimePlanetJson(
        '{"entries":[{"name":"X","status":"reading","ch":1e400},'
        '{"name":"Y","status":"reading","ch":4}]}',
      )!;
      expect(rows.map((e) => e.title), ['X', 'Y']);
      expect(rows.first.currentChapter, 0);
      expect(rows.last.currentChapter, 4);
    });

    test('a huge MyAnimeList update time does not overflow', () {
      final entry = parseMalXml(
        '<myanimelist><manga><manga_title>X</manga_title>'
        '<my_read_chapters>3</my_read_chapters>'
        '<my_last_updated>9999999999999999</my_last_updated>'
        '</manga></myanimelist>',
      )!.single;
      expect(entry.lastUpdated, greaterThan(0));
      expect(
        entry.lastUpdated,
        lessThanOrEqualTo(DateTime.now().millisecondsSinceEpoch),
      );
    });
  });

  test('anime links from files must be web links', () {
    final entry = AnimeEntry.fromJson({
      'title': 'Links',
      'animeFormat': 'tv',
      'status': 'watching',
      'posterUrl': 'file:///data/data/x/secret.png',
      'watchUrl': 'javascript:alert(1)',
      'malId': 150000,
    });
    expect(entry.posterUrl, '');
    expect(entry.watchUrl, '');
    expect(entry.malId, 150000);
    final web = AnimeEntry.fromJson({
      'title': 'Links',
      'animeFormat': 'tv',
      'status': 'watching',
      'posterUrl': 'https://example.com/p.jpg',
    });
    expect(web.posterUrl, 'https://example.com/p.jpg');
  });

  group('book lookup', () {
    test('an HTML answer gives a retry message, not a parser error', () async {
      final lookup = BookLookup(
        fetch: (_) async =>
            Uint8List.fromList(utf8.encode('<html>Sign in to Wi-Fi</html>')),
      );
      await expectLater(
        lookup.search('Dune'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('unexpected answer'),
          ),
        ),
      );
    });

    test('a JSON list answer gives the same retry message', () async {
      final lookup = BookLookup(
        fetch: (_) async => Uint8List.fromList(utf8.encode('[]')),
      );
      await expectLater(lookup.search('Dune'), throwsA(isA<FormatException>()));
    });
  });

  test('book exports past the import limit are refused', () async {
    final dir = await Directory.systemTemp.createTemp('book-export-');
    addTearDown(() => dir.delete(recursive: true));
    final storage = _HugeBackupStorage(dir);
    await expectLater(
      storage.exportBackupBytes(const []),
      throwsA(isA<LibraryFormatException>()),
    );
  });

  test('Latin-1 import files are read instead of rejected', () {
    final bytes = latin1.encode('{"title":"Amélie"}');
    expect(decodeImportBytes(bytes), '{"title":"Amélie"}');
    expect(decodeImportBytes([0xEF, 0xBB, 0xBF, ...utf8.encode('[]')]), '[]');
  });

  test('a film import that cannot be saved keeps the older snapshot', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('film-snapshot-');
    addTearDown(() => dir.delete(recursive: true));
    final store = await ShelfStore.open(directory: dir);
    final state = film.AppState(store);
    await state.add(_film('First'));
    await state.importEntries([_film('Second')], replace: false);
    final before = state.snapshotAt;
    expect(before, isNotNull);
    await Directory('${dir.path}/shelf-v2.json.tmp').create();
    await expectLater(
      state.applyImport(
        ImportPlan(state.entries, [_film('Third')]),
        replace: false,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(state.snapshotAt, before);
  });
}

class _HugeBackupStorage extends StorageService {
  _HugeBackupStorage(Directory dir) : super(directory: dir);

  @override
  Future<Uint8List> backupBytes(books) async =>
      Uint8List(StorageService.maxImportBytes + 1);
}
