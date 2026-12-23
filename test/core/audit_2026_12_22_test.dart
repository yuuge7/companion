import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:companion/anime/anime_backup.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_library.dart';
import 'package:companion/anime/anime_screen.dart';
import 'package:companion/books/services/storage_service.dart';
import 'package:companion/core/widgets/star_rating.dart';
import 'package:companion/core/zip_limits.dart';
import 'package:companion/manga/app_state.dart';
import 'package:companion/manga/importers.dart';
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _zipWith(ArchiveFile file) =>
    Uint8List.fromList(ZipEncoder().encode(Archive()..add(file)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('zip headers are checked before inflating', () {
    Exception unsafe() => const FormatException('unsafe');

    test('a symbolic link entry is refused', () {
      final bytes = _zipWith(ArchiveFile.symlink('link', 'target'));
      expect(
        () => checkZipHeaders(bytes, 1 << 20, unsafe),
        throwsFormatException,
      );
    });

    test('entries declaring more than the limit are refused', () {
      final bytes = _zipWith(ArchiveFile.bytes('a.json', Uint8List(2048)));
      expect(() => checkZipHeaders(bytes, 1024, unsafe), throwsFormatException);
      checkZipHeaders(bytes, 4096, unsafe);
    });
  });

  group('books', () {
    late Directory directory;
    late StorageService storage;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('audit-books-');
      storage = StorageService(directory: directory);
    });
    tearDown(() => directory.delete(recursive: true));

    test('JSON saved with a byte order mark imports', () {
      final books = storage.parseJson(
        '\uFEFF${jsonEncode([
          {'id': 'a', 'title': 'Dune'},
        ])}',
      );
      expect(books.single.title, 'Dune');
    });

    test('a transparent cover is backed with white, not black', () {
      final png = img.encodePng(
        img.Image(width: 4, height: 4, numChannels: 4)
          ..clear(img.ColorRgba8(0, 0, 0, 0)),
      );
      final cover = img.decodeJpg(cleanCover(png))!;
      expect(cover.getPixel(1, 1).r, greaterThan(240));
    });

    test('a local snapshot may be larger than an import', () {
      expect(
        StorageService.maxSnapshotBytes,
        greaterThan(StorageService.maxImportBytes),
      );
    });

    test('a size error names the limit that applied', () {
      expect(
        () => storage.decodeBackup(Uint8List(3 << 20), limit: 2 << 20),
        throwsA(
          isA<LibraryFormatException>().having(
            (e) => e.message,
            'message',
            contains('2 MB'),
          ),
        ),
      );
    });

    test('a backup decodes off the UI isolate', () async {
      final book = storage.parseJson(
        jsonEncode([
          {'id': 'a', 'title': 'Dune'},
        ]),
      );
      final file = File('${directory.path}/a.bcbackup')
        ..writeAsBytesSync(await storage.backupBytes(book));
      final data = await storage.decodeBackupFile(file.path);
      expect(data.books.single.title, 'Dune');
    });

    test('a damaged backup decoded off the UI isolate names the problem', () {
      final file = File('${directory.path}/b.bcbackup')
        ..writeAsBytesSync([80, 75, 1, 2, 3]);
      expect(
        storage.decodeBackupFile(file.path),
        throwsA(isA<LibraryFormatException>()),
      );
    });
  });

  group('manga', () {
    test('a huge finite rating clamps instead of crashing', () {
      expect(MangaEntry.halfStars(1e308), 5);
      expect(MangaEntry.halfStars(-1e308), 0);
    });

    test('reading events stay within chapter bounds', () {
      final event = ReadEvent.fromJson([1000, -5, 1e300])!;
      expect(event.from, 0);
      expect(event.to, MangaEntry.maxCount);
    });

    test('a Mihon merge keeps a shelf Mihon has no word for', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await MangaStore.open());
      await state.replaceAll([
        MangaEntry(
          id: 'mine',
          title: 'Berserk',
          currentChapter: 10,
          status: ShelfStatus.dropped,
          addedAt: 1,
          lastUpdated: 1000,
        ),
      ]);
      final plan = state.planMerge([
        MangaEntry(
          id: 'mihon',
          title: 'Berserk',
          currentChapter: 12,
          status: ShelfStatus.reading,
          addedAt: 1,
          lastUpdated: 2000,
        ),
      ], source: BackupSource.mihon);
      await state.applyMerge(plan);
      final merged = state.entries.single;
      expect(merged.currentChapter, 12);
      expect(merged.status, ShelfStatus.dropped);
    });

    test('new Mihon progress moves a planned title to reading', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await MangaStore.open());
      await state.replaceAll([
        MangaEntry(
          id: 'mine',
          title: 'Monster',
          status: ShelfStatus.planned,
          addedAt: 1,
          lastUpdated: 1000,
        ),
        MangaEntry(
          id: 'held',
          title: 'Vagabond',
          currentChapter: 5,
          status: ShelfStatus.onHold,
          addedAt: 1,
          lastUpdated: 1000,
        ),
      ]);
      final plan = state.planMerge([
        MangaEntry(
          id: 'm1',
          title: 'Monster',
          currentChapter: 20,
          status: ShelfStatus.reading,
          addedAt: 1,
          lastUpdated: 2000,
        ),
        MangaEntry(
          id: 'm2',
          title: 'Vagabond',
          currentChapter: 5,
          status: ShelfStatus.reading,
          addedAt: 1,
          lastUpdated: 2000,
        ),
      ], source: BackupSource.mihon);
      await state.applyMerge(plan);
      expect(state.byId('mine')!.status, ShelfStatus.reading);
      expect(state.byId('mine')!.currentChapter, 20);
      expect(state.byId('held')!.status, ShelfStatus.onHold);
    });
  });

  group('anime', () {
    test('Completed fills progress to the known end', () {
      final done = AnimeEntry(
        title: 'Frieren',
        totalEpisodes: 28,
      ).withProgress(3).withStatus(AnimeStatus.completed);
      expect(done.currentEpisode, 28);
      expect(done.status, AnimeStatus.completed);
      // The diary sees the episodes that completing filled in.
      expect(done.history.last['from'], 3);
      expect(done.history.last['to'], 28);
    });

    test('Completed keeps progress set in the same edit', () {
      final done = AnimeEntry(
        title: 'Frieren',
        totalEpisodes: 28,
      ).withStatus(AnimeStatus.completed, fillProgress: false);
      expect(done.currentEpisode, 0);
      expect(done.status, AnimeStatus.completed);
    });

    test('a damaged MyAnimeList export names the problem', () {
      expect(
        () => AnimeBackup.parse(
          Uint8List.fromList(utf8.encode('<myanimelist><anime>')),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('damaged'),
          ),
        ),
      );
    });

    test('a merge that changes nothing keeps the pre-import library', () async {
      final directory = await Directory.systemTemp.createTemp('audit-anime-');
      final library = AnimeLibrary(directory);
      addTearDown(() async {
        library.dispose();
        await directory.delete(recursive: true);
      });
      await library.load();
      final original = AnimeEntry(title: 'Original');
      await library.saveAll([original]);
      final imported = AnimeEntry(title: 'Imported');
      await library.importEntries([imported], replace: true);
      await library.importEntries([imported], replace: false);
      await library.restoreSnapshot();
      expect(library.entries.map((e) => e.title), ['Original']);
    });

    testWidgets('changing only the rating asks before discarding', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<AnimeEntry>(
                  builder: (_) => const AnimeEditor(),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final star = find.byTooltip('3 out of 5');
      await tester.ensureVisible(star);
      await tester.pumpAndSettle();
      await tester.tap(star);
      await tester.pump();
      expect(
        tester.widget<SharedStarRating>(find.byType(SharedStarRating)).value,
        3,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Discard changes?'), findsOneWidget);
    });
  });
}
