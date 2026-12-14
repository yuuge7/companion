import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:companion/anime/anime_backup.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/books/models/book.dart';
import 'package:companion/books/models/reading_session.dart';
import 'package:companion/books/services/library_model.dart';
import 'package:companion/books/services/reading_stats.dart';
import 'package:companion/books/services/storage_service.dart';
import 'package:companion/core/physical_collection.dart';
import 'package:companion/core/zip_limits.dart';
import 'package:companion/manga/app_state.dart';
import 'package:companion/manga/importers.dart';
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

MangaEntry _manga(
  String title, {
  int chapter = 0,
  int? total,
  int updated = 1000,
}) => MangaEntry(
  id: 'id-$title',
  title: title,
  currentChapter: chapter,
  totalChapters: total,
  addedAt: 1,
  lastUpdated: updated,
);

Future<AppState> _shelf(List<MangaEntry> items) async {
  SharedPreferences.setMockInitialValues({});
  final store = await MangaStore.open();
  await store.save(items);
  return AppState(store);
}

void main() {
  group('archives', () {
    test('an entry is capped by what inflates, not what it declares', () {
      final big = Uint8List(2 * 1024 * 1024);
      final zip = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile('a.bin', big.length, big)),
      );
      final file = ZipDecoder().decodeBytes(zip).files.single;
      expect(
        () =>
            readZipEntry(file, 1024, () => const FormatException('too large')),
        throwsFormatException,
      );
      final again = ZipDecoder().decodeBytes(zip).files.single;
      expect(
        readZipEntry(again, big.length, () => const FormatException('x')),
        hasLength(big.length),
      );
    });

    test('a book backup whose header understates its size is refused', () {
      final library = utf8.encode('x' * (101 * 1024 * 1024));
      final manifest = utf8.encode(
        jsonEncode({'app': 'book_companion', 'schemaVersion': 2}),
      );
      final bytes = Uint8List.fromList(
        ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile('manifest.json', manifest.length, manifest))
            ..addFile(ArchiveFile('library.json', library.length, library)),
        ),
      );
      // Rewrite every recorded uncompressed size of library.json to 1 byte.
      final data = ByteData.sublistView(bytes);
      for (var i = 0; i + 4 <= bytes.length; i++) {
        final signature = data.getUint32(i, Endian.little);
        if (signature == 0x04034b50 || signature == 0x02014b50) {
          final central = signature == 0x02014b50;
          final nameLength = data.getUint16(
            i + (central ? 28 : 26),
            Endian.little,
          );
          final name = utf8.decode(
            bytes.sublist(
              i + (central ? 46 : 30),
              i + (central ? 46 : 30) + nameLength,
            ),
            allowMalformed: true,
          );
          if (name == 'library.json') {
            data.setUint32(i + (central ? 24 : 22), 1, Endian.little);
          }
        }
      }
      expect(bytes.length, lessThan(StorageService.maxImportBytes));
      expect(
        () => StorageService().decodeBackup(bytes),
        throwsA(
          isA<LibraryFormatException>().having(
            (e) => e.message,
            'message',
            'Expanded backup exceeds 100 MB.',
          ),
        ),
      );
    });
  });

  group('manga', () {
    test(
      'another tracker never moves progress back or past the total',
      () async {
        final state = await _shelf([
          _manga('Back', chapter: 50, updated: 10),
          _manga('Over', chapter: 10, total: 40, updated: 10),
        ]);
        final plan = state.planMerge([
          _manga('Back', chapter: 30, updated: 20),
          _manga('Over', chapter: 120, updated: 20),
        ], source: BackupSource.myAnimeList);
        final byTitle = {for (final e in plan.updated) e.title: e};
        expect(byTitle['Back']!.currentChapter, 50);
        expect(byTitle['Over']!.currentChapter, 40);
        expect(byTitle['Over']!.totalChapters, 40);
      },
    );

    test(
      'undoing a bulk change keeps edits made since to other titles',
      () async {
        final state = await _shelf([
          _manga('A', chapter: 1),
          _manga('B', chapter: 1),
        ]);
        final before = state.snapshot();
        await state.removeMany({'id-A'});
        await state.update(state.byId('id-B')!.copyWith(currentChapter: 9));
        await state.restoreSome(before, {'id-A'});
        expect(state.entries.map((e) => e.title), ['A', 'B']);
        expect(state.byId('id-B')!.currentChapter, 9);
      },
    );

    test('a reload never replaces an edit made while it runs', () async {
      final state = await _shelf([_manga('A', chapter: 1)]);
      final reload = state.reloadFromDisk();
      final edit = state.update(
        state.byId('id-A')!.copyWith(currentChapter: 7),
      );
      await Future.wait([reload, edit]);
      expect(state.byId('id-A')!.currentChapter, 7);
    });

    test('a file from another section says where it belongs', () {
      final film = utf8.encode(
        jsonEncode({'app': 'Screen Companion', 'entries': []}),
      );
      expect(
        () => parseBackupFile(Uint8List.fromList(film)),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Open Film'),
          ),
        ),
      );
    });
  });

  group('anime', () {
    Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));
    const xml = '''<myanimelist><anime>
      <series_animedb_id>7</series_animedb_id><series_title>Seven</series_title>
      <series_type>TV</series_type><series_episodes>12</series_episodes>
      <my_watched_episodes>2</my_watched_episodes><my_status>Watching</my_status>
      <my_score>0</my_score><my_start_date>0000-00-00</my_start_date>
      <my_finish_date>0000-00-00</my_finish_date>
      </anime></myanimelist>''';

    test('a MyAnimeList re-import keeps history, links and newer progress', () {
      final incoming = AnimeBackup.parse(bytes(xml)).single;
      final mine = AnimeEntry(
        id: 'mal-7',
        title: 'Seven',
        malId: 7,
        currentEpisode: 5,
        totalEpisodes: 12,
        rating: 4,
        posterUrl: 'https://example.com/p.jpg',
        studio: 'Studio',
        history: [
          {'at': 1, 'unit': 'episodes', 'from': 4, 'to': 5},
        ],
        updatedAt: 1,
      );
      // The row has no dates or edit time, so it is older than any local
      // edit and a merge keeps the local copy. Applied anyway, it still
      // keeps local-only fields.
      expect(incoming.updatedAt, 0);
      expect(incoming.importUpdates(mine), isFalse);
      final merged = incoming.importOver(mine);
      expect(merged.id, 'mal-7');
      expect(merged.currentEpisode, 5);
      expect(merged.rating, 4);
      expect(merged.posterUrl, 'https://example.com/p.jpg');
      expect(merged.studio, 'Studio');
      expect(merged.history, hasLength(1));
    });

    test('finishing by progress records a finish date', () {
      final done = AnimeEntry(
        title: 'Short',
        status: AnimeStatus.watching,
        currentEpisode: 11,
        totalEpisodes: 12,
      ).withProgress(12);
      expect(done.status, AnimeStatus.completed);
      expect(
        done.finishedDate,
        DateTime.now().toIso8601String().substring(0, 10),
      );
    });
  });

  group('books', () {
    test('a book without updatedAt is dated from its creation', () {
      final book = Book.fromJson({
        'id': 'a',
        'title': 'Old file',
        'createdAt': '2020-01-01T00:00:00.000Z',
      });
      expect(book.updatedAt, book.createdAt);
    });

    test('a pace too slow to mean anything gives no finish date', () {
      final book = Book(
        id: 'slow',
        title: 'Slow',
        totalPages: 100000,
        status: BookStatus.reading,
        sessions: [
          ReadingSession(
            id: 's',
            startDate: DateTime(2000),
            format: BookFormat.paperback,
            totalLength: 100000,
            currentPage: 1,
            progress: [ProgressEntry(date: DateTime(2000), page: 1)],
          ),
        ],
      );
      expect(
        () => ReadingStats.predictedFinish(book, today: DateTime(2026)),
        returnsNormally,
      );
      expect(ReadingStats.predictedFinish(book, today: DateTime(2026)), isNull);
    });

    test('an unreadable cover is left out of a backup', () async {
      final directory = await Directory.systemTemp.createTemp('cover-');
      addTearDown(() => directory.delete(recursive: true));
      final notImage = File('${directory.path}/cover.txt')
        ..writeAsStringSync('not an image');
      final storage = StorageService(directory: directory);
      final bytes = await storage.backupBytes([
        Book(id: 'a', title: 'A', coverImagePath: notImage.path),
      ]);
      final restored = storage.decodeBackup(bytes).books.single;
      expect(restored.coverImagePath, isNull);
    });

    test('undoing a shelf move keeps a read started since', () async {
      final directory = await Directory.systemTemp.createTemp('putback-');
      addTearDown(() => directory.delete(recursive: true));
      final library = LibraryModel(
        storage: StorageService(directory: directory),
      )..autoSnapshots = false;
      addTearDown(library.dispose);
      await library.load();
      await library.addBook(
        Book(id: 'a', title: 'A', totalPages: 100, status: BookStatus.toRead),
      );
      await library.startReading(library.byId('a')!);
      final before = library.currentReadsRemovedBy(['a'], BookStatus.toRead);
      await library.setStatus(library.byId('a')!, BookStatus.toRead);
      await library.startReading(library.byId('a')!);
      final started = library.byId('a')!.openSession!.id;
      await library.putBack(before);
      expect(library.byId('a')!.openSession?.id, started);
    });
  });

  test('a collection summary counts only volumes within the series', () {
    const collection = PhysicalCollection(
      ownership: Ownership.owned,
      totalVolumes: 5,
      volumes: [1, 2, 3, 4, 5, 6, 7, 8],
    );
    expect(collection.summary, contains('5 of 5 volumes'));
    expect(
      const PhysicalCollection(
        totalVolumes: 10000,
        volumes: [1],
      ).missingPreview(3),
      '2, 3, 4…',
    );
  });
}
