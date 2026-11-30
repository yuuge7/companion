import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_library.dart';
import 'package:companion/books/models/book.dart';
import 'package:companion/books/models/reading_session.dart';
import 'package:companion/books/services/library_model.dart';
import 'package:companion/books/services/storage_service.dart';
import 'package:companion/books/services/theme_notifier.dart';
import 'package:companion/core/automatic_backup.dart';
import 'package:companion/core/companion_backup.dart';
import 'package:companion/core/companion_data.dart';
import 'package:companion/core/title_lookup.dart';
import 'package:companion/film/app_state.dart' as film;
import 'package:companion/film/import_plan.dart';
import 'package:companion/film/models/shelf_entry.dart';
import 'package:companion/film/storage.dart';
import 'package:companion/manga/app_state.dart' as manga;
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/storage.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

class _Settings extends ThemeNotifier {
  _Settings({required super.storage});
  @override
  Future<void> applyPrivacy() async {}
}

class _Anime extends AnimeLibrary {
  _Anime(super.directory);
  bool failNextRestore = false;
  @override
  Future<void> restoreCompanion(Map<String, dynamic> state) async {
    if (failNextRestore) {
      failNextRestore = false;
      throw const FileSystemException('Disk full');
    }
    await super.restoreCompanion(state);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late CompanionData data;
  late CompanionBackup backup;

  setUp(() async {
    messenger.setMockMethodCallHandler(
      LibraryModel.platform,
      (_) async => null,
    );
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    directory = await Directory.systemTemp.createTemp('companion-reliable-');
    final storage = StorageService(
      directory: Directory('${directory.path}/books'),
    );
    final books = LibraryModel(storage: storage)..autoSnapshots = false;
    final settings = _Settings(storage: storage);
    await books.load();
    await settings.load();
    data = CompanionData(
      books: books,
      settings: settings,
      mangaLibrary: manga.AppState(MangaStore(prefs)),
      filmLibrary: film.AppState(await ShelfStore.open(memoryOnly: true)),
      anime: _Anime(Directory('${directory.path}/anime')),
      preferences: prefs,
    );
    backup = CompanionBackup(data);
  });
  tearDown(() async {
    data.dispose();
    data.books.dispose();
    data.settings.dispose();
    data.mangaLibrary.dispose();
    data.filmLibrary.dispose();
    data.anime.dispose();
    await directory.delete(recursive: true);
  });

  MangaEntry entry(String id, String title) =>
      MangaEntry(id: id, title: title, addedAt: 1, lastUpdated: 1);

  /// Saves [count] books with different real cover pictures.
  Future<void> addCovers(int count) async {
    final random = Random(1);
    final books = <Book>[];
    for (var i = 0; i < count; i++) {
      final picture = img.Image(width: 120, height: 180);
      for (final pixel in picture) {
        pixel.setRgb(
          random.nextInt(256),
          random.nextInt(256),
          random.nextInt(256),
        );
      }
      final path = await data.books.storage.storeCover(img.encodePng(picture));
      books.add(Book(id: '$i', title: 'Book $i', coverImagePath: path));
    }
    await data.books.storage.saveBooks(books);
    await data.books.load();
  }

  group('complete backup', () {
    test('stores each cover once however many snapshots use it', () async {
      const count = 5;
      await addCovers(count);
      var size = 0;
      for (final book in data.books.books) {
        size += await File(book.coverImagePath!).length();
      }
      for (var i = 0; i < 10; i++) {
        await data.books.storage.snapshot(data.books.allBooks, force: true);
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      final bytes = await backup.createVerified();
      // Covers used to be stored 11 times: in the library and 10 snapshots.
      expect(bytes.length, lessThan(size * 2));
      final names = ZipDecoder().decodeBytes(bytes).files.map((f) => f.name);
      expect(names.where((n) => n.startsWith('book-covers/')), hasLength(5));

      // Everything comes back, including complete snapshots on the device.
      final preview = backup.decode(bytes);
      expect(preview.books.covers, hasLength(count));
      expect(preview.bookSnapshots, hasLength(10));
      await data.books.restoreCompanion(ImportData([]));
      await data.books.storage.cleanupCovers([]);
      await backup.restore(preview);
      for (final book in data.books.books) {
        expect(await File(book.coverImagePath!).exists(), isTrue);
      }
      final snapshots = await data.books.storage.snapshots();
      expect(snapshots, hasLength(10));
      for (final snapshot in snapshots) {
        final restored = data.books.storage.decodeBackup(
          await snapshot.readAsBytes(),
        );
        expect(restored.covers, hasLength(count));
      }
    });

    test('covers used only by a snapshot are kept', () async {
      await addCovers(1);
      await data.books.storage.snapshot(data.books.allBooks, force: true);
      await data.books.restoreCompanion(ImportData([]));
      final preview = backup.decode(await backup.createVerified());
      expect(preview.books.covers, isEmpty);
      expect(preview.covers, hasLength(1));
      await backup.restore(preview);
      final snapshot = (await data.books.storage.snapshots()).single;
      expect(
        data.books.storage.decodeBackup(await snapshot.readAsBytes()).covers,
        hasLength(1),
      );
    });

    test('version 1 backups with their own covers still restore', () async {
      await addCovers(2);
      await data.books.storage.snapshot(data.books.allBooks, force: true);
      final snapshot = (await data.books.storage.snapshots()).single;
      final current = ZipDecoder().decodeBytes(await backup.create());
      final files = <String, List<int>>{
        for (final file in current.files)
          if (file.name.endsWith('.json') && file.name != 'manifest.json')
            file.name: file.content,
        'books.bcbackup': await data.books.storage.backupBytes(
          data.books.allBooks,
        ),
        'book-snapshots/2025-01-01.bcbackup': await snapshot.readAsBytes(),
      };
      Uint8List pack(Map<String, List<int>> files) {
        final archive = Archive();
        for (final file in files.entries) {
          archive.addFile(ArchiveFile(file.key, file.value.length, file.value));
        }
        final manifest = utf8.encode(
          jsonEncode({
            'app': 'Companion',
            'schemaVersion': 1,
            'createdAt': '2025-01-01T00:00:00Z',
            'files': {
              for (final file in files.entries)
                file.key: '${sha256.convert(file.value)}',
            },
          }),
        );
        archive.addFile(
          ArchiveFile('manifest.json', manifest.length, manifest),
        );
        return Uint8List.fromList(ZipEncoder().encode(archive));
      }

      final preview = backup.decode(pack(files));
      expect(preview.books.covers, hasLength(2));
      await data.books.restoreCompanion(ImportData([]));
      await backup.restore(preview);
      expect(data.books.books, hasLength(2));
      expect(
        (await data.books.storage.snapshots()).single.path,
        endsWith('2025-01-01.bcbackup'),
      );
      expect(
        () => backup.decode(
          pack({...files, 'book-covers/${'a' * 64}.jpg': utf8.encode('x')}),
        ),
        throwsFormatException,
      );
    });

    test('missing, changed or misnamed shared covers are rejected', () async {
      await addCovers(1);
      final source = ZipDecoder().decodeBytes(await backup.create());
      Uint8List rebuild(void Function(Map<String, List<int>>) change) {
        final files = <String, List<int>>{
          for (final file in source.files)
            if (file.name != 'manifest.json') file.name: file.content,
        };
        change(files);
        final archive = Archive();
        final manifest = utf8.encode(
          jsonEncode({
            'app': 'Companion',
            'schemaVersion': 2,
            'createdAt': '2025-01-01T00:00:00Z',
            'files': {
              for (final file in files.entries)
                file.key: '${sha256.convert(file.value)}',
            },
          }),
        );
        for (final file in {...files, 'manifest.json': manifest}.entries) {
          archive.addFile(ArchiveFile(file.key, file.value.length, file.value));
        }
        return Uint8List.fromList(ZipEncoder().encode(archive));
      }

      final name = source.files
          .map((f) => f.name)
          .singleWhere((n) => n.startsWith('book-covers/'));
      expect(backup.decode(rebuild((_) {})).books.covers, hasLength(1));
      for (final change in <void Function(Map<String, List<int>>)>[
        (files) => files.remove(name),
        (files) => files[name] = utf8.encode('another picture'),
        (files) => files['book-covers/${'b' * 64}.jpg'] = files.remove(name)!,
      ]) {
        expect(() => backup.decode(rebuild(change)), throwsFormatException);
      }
    });

    test('a damaged snapshot cannot block the backup', () async {
      await data.mangaLibrary.add(entry('m', 'Manga'));
      final folder = Directory('${directory.path}/books/snapshots');
      await folder.create(recursive: true);
      final damaged = File('${folder.path}/2025-01-01.bcbackup');
      await damaged.writeAsString('damaged');
      final preview = backup.decode(await backup.createVerified());
      expect(preview.bookSnapshots, isEmpty);
      expect(preview.mangaEntries.single.title, 'Manga');
      expect(await damaged.exists(), isTrue);

      // The recovery copy cannot hold it, so restoring must not delete it.
      await backup.restore(preview);
      await backup.restore(preview);
      expect(await data.books.storage.snapshots(), isEmpty);
      final kept = folder.listSync().whereType<File>().single;
      expect(kept.path, contains('2025-01-01.bcbackup.kept-'));
      expect(await kept.readAsString(), 'damaged');
    });

    test('covers of a rejected snapshot are left out', () async {
      await addCovers(1);
      final source = ZipDecoder().decodeBytes(
        await data.books.storage.backupBytes(data.books.allBooks),
      );
      final invalid = Archive();
      for (final file in source.files) {
        final content = file.name == 'library.json'
            ? utf8.encode('{}')
            : file.content;
        invalid.addFile(ArchiveFile(file.name, content.length, content));
      }
      final folder = Directory('${directory.path}/books/snapshots');
      await folder.create(recursive: true);
      await File('${folder.path}/2025-01-01.bcbackup')
          .writeAsBytes(ZipEncoder().encode(invalid));
      await data.books.restoreCompanion(ImportData([]));
      final preview = backup.decode(await backup.createVerified());
      expect(preview.bookSnapshots, isEmpty);
      expect(preview.covers, isEmpty);
    });

    test('restored snapshots keep their order for later cleanup', () async {
      await data.books.addBook(Book(id: 'b', title: 'Book'));
      final names = <String>[];
      for (var i = 0; i < 10; i++) {
        await data.books.storage.snapshot(data.books.allBooks, force: true);
        final newest = (await data.books.storage.snapshots()).toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        await newest.last.setLastModified(DateTime(2025, 1, 1 + i));
        names.add(newest.last.uri.pathSegments.last);
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await backup.restore(backup.decode(await backup.createVerified()));
      Future<List<String>> current() async => [
        for (final file in await data.books.storage.snapshots())
          file.uri.pathSegments.last,
      ];
      expect(await current(), names.reversed);
      await data.books.storage.snapshot(data.books.allBooks, force: true);
      final remaining = await current();
      expect(remaining, hasLength(10));
      expect(remaining, isNot(contains(names.first)));
      expect(remaining, contains(names.last));
    });

    test('native callers get the reason a backup cannot be made', () async {
      data.books.saveError = 'Disk full';
      await expectLater(
        AutomaticBackup.prepareForNative(data, '${directory.path}/x'),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'backup_invalid')
              .having((e) => e.message, 'message', contains('save error')),
        ),
      );
      data.books.saveError = null;
    });

    test('never changes this phone\'s app lock', () async {
      for (final (saved, current) in [(true, false), (false, true)]) {
        await data.settings.update({'appLock': saved, 'theme': 'dark'});
        final preview = backup.decode(await backup.createVerified());
        await data.settings.update({'appLock': current, 'theme': 'light'});
        await backup.restore(preview);
        expect(data.settings.appLock, current);
        expect(data.settings.mode.name, 'dark');
      }
    });
  });

  group('manga that share an id', () {
    const shared = '[{"id":"x","title":"One"},{"id":"x","title":"Two"}]';

    test('are imported, backed up and restored separately', () async {
      final parsed = MangaStore.parseExport(shared)!;
      expect(parsed.map((e) => e.id), ['x', 'x-2']);
      await data.mangaLibrary.applyMerge(data.mangaLibrary.planMerge(parsed));
      final preview = backup.decode(await backup.createVerified());
      expect(preview.mangaEntries.map((e) => e.title), ['One', 'Two']);
    });

    test('in a backup made by an older version can be restored', () async {
      await data.mangaLibrary.restoreCompanion([
        entry('x', 'One'),
        entry('x', 'Two'),
      ]);
      final preview = backup.decode(await backup.create());
      expect(preview.mangaEntries.map((e) => e.id), ['x', 'x-2']);
    });

    test('already saved get the same new ids on every load', () async {
      SharedPreferences.setMockInitialValues({'manga-entries-v1': shared});
      final store = MangaStore(await SharedPreferences.getInstance());
      final first = store.load().map((e) => e.id).toList();
      expect(store.repairedIds, isTrue);
      expect(store.load().map((e) => e.id), first);
      await store.save(store.load());
      expect(store.load().map((e) => e.id), first);
      expect(store.repairedIds, isFalse);
      expect(
        MangaEntry.withUniqueIds([
          entry('a', '1'),
          entry('a-2', '2'),
          entry('a', '3'),
        ]).map((e) => e.id),
        ['a', 'a-2', 'a-3'],
      );
    });

    test('never merge into one title', () async {
      await data.mangaLibrary.add(entry('x', 'Two'));
      final plan = data.mangaLibrary.planMerge([
        entry('x', 'One').copyWith(lastUpdated: 5),
        entry('y', 'Two').copyWith(lastUpdated: 5),
      ]);
      await data.mangaLibrary.applyMerge(plan);
      final saved = data.mangaLibrary.entries;
      expect(saved.map((e) => e.title).toSet(), {'One', 'Two'});
      expect(saved.map((e) => e.id).toSet(), hasLength(2));
    });

    test('match by exact id first, whatever the file order', () async {
      await data.mangaLibrary.add(
        entry('1', 'Foo').copyWith(currentChapter: 50, lastUpdated: 100),
      );
      final incoming = [
        entry('9', 'Foo').copyWith(currentChapter: 3, lastUpdated: 200),
        entry('1', 'Foo Deluxe').copyWith(currentChapter: 1, lastUpdated: 5),
      ];
      for (final rows in [incoming, incoming.reversed.toList()]) {
        final plan = data.mangaLibrary.planMerge(rows);
        expect(plan.updated, isEmpty);
        expect(plan.skipped.single.title, 'Foo Deluxe');
        expect(plan.added.single.id, '9');
      }
    });
  });

  group('recovery', () {
    test(
      'manga works right after recovering, keeping only the damage',
      () async {
        SharedPreferences.setMockInitialValues({'manga-entries-v1': '{broken'});
        final prefs = await SharedPreferences.getInstance();
        final state = manga.AppState(MangaStore(prefs));
        expect(state.loadFailed, isTrue);
        await state.replaceAll([entry('a', 'Recovered')]);
        expect(state.loadFailed, isFalse);
        await state.setRating('a', 3);
        final copies = prefs.getKeys().where((k) => k.contains('damaged'));
        expect(prefs.getString(copies.single), '{broken');
      },
    );

    test('a damaged film library is copied before it is replaced', () async {
      for (final recoverable in [false, true]) {
        final folder = Directory('${directory.path}/film-$recoverable');
        await folder.create();
        await File('${folder.path}/shelf-v2.json').writeAsString('DAMAGED');
        if (recoverable) {
          await File('${folder.path}/shelf-v2.previous.json').writeAsString(
            '{"schemaVersion":2,"entries":[],"trash":[],"snapshot":null}',
          );
        }
        final state = film.AppState(await ShelfStore.open(directory: folder));
        expect(state.loadFailed, !recoverable);
        final title = ShelfEntry(
          id: 'f',
          title: 'Film',
          addedAt: 1,
          lastUpdated: 1,
        );
        await state.applyImport(
          ImportPlan(state.entries, [title]),
          replace: false,
        );
        await state.setRating(state.entries.single, 4);
        final copies = folder.listSync().whereType<File>().where(
          (f) => f.path.contains('.damaged-'),
        );
        expect(copies.single.readAsStringSync(), 'DAMAGED');
        expect(state.entries.single.title, 'Film');
        state.dispose();
      }
    });

    Future<void> interrupt() async {
      await data.mangaLibrary.add(entry('m', 'Half restored'));
      final storage = data.books.storage;
      await (await storage.directory).create(recursive: true);
      await (await storage.file('companion-restore-pending.json'))
          .writeAsString('{"pending":true}');
      await (await storage.file('companion-before-restore.companion'))
          .writeAsString('damaged');
      await expectLater(
        backup.recoverInterruptedRestore(),
        throwsFormatException,
      );
    }

    Iterable<String> kept() =>
        Directory('${directory.path}/books')
            .listSync()
            .map((f) => f.path)
            .where((path) => path.contains('.kept-'));

    test('a failed restore recovery can use another backup', () async {
      await data.mangaLibrary.add(entry('good', 'From a backup'));
      final good = await backup.createVerified();
      await data.mangaLibrary.restoreCompanion([]);
      await interrupt();
      await backup.restoreAfterFailedRecovery(backup.decode(good));
      expect(data.mangaLibrary.entries.single.title, 'From a backup');
      expect(kept(), hasLength(2));
      // What was there before can still be reviewed and restored.
      final before = backup.decode(await backup.recoveryBytes());
      expect(before.mangaEntries.single.title, 'Half restored');
      await backup.recoverInterruptedRestore();
      expect(data.mangaLibrary.entries.single.title, 'From a backup');
    });

    test('an old copy is never reused for a later failed recovery', () async {
      final good = await backup.createVerified();
      final storage = data.books.storage;
      final recovery = await storage.file('companion-before-restore.companion');
      final before = await storage.file('companion-before-recovery.companion');

      Future<void> failOnce(String title) async {
        await data.mangaLibrary.restoreCompanion([]);
        await interrupt();
        await data.mangaLibrary.restoreCompanion([entry('m', title)]);
        (data.anime as _Anime).failNextRestore = true;
        await expectLater(
          backup.restoreAfterFailedRecovery(backup.decode(good)),
          throwsFormatException,
        );
        expect(await before.exists(), isTrue);
      }

      // Trying again works, so the copy from the failed attempt is out of date.
      await failOnce('First problem');
      await recovery.writeAsBytes(good);
      await backup.recoverInterruptedRestore();
      expect(await before.exists(), isFalse);

      // A later problem must save the libraries as they are by then.
      await failOnce('Newer edits');
      await backup.restoreAfterFailedRecovery(backup.decode(good));
      expect(
        backup.decode(await backup.recoveryBytes()).mangaEntries.single.title,
        'Newer edits',
      );

      // Leftovers are also set aside by the next start and by normal restores.
      for (final clean in [
        backup.recoverInterruptedRestore,
        () => backup.restore(backup.decode(good)),
      ]) {
        await before.writeAsString('leftover');
        await clean();
        expect(await before.exists(), isFalse);
      }
      final contents = [
        for (final path in kept().where((p) => p.contains('before-recovery')))
          File(path).lengthSync(),
      ];
      expect(contents.where((size) => size == 'leftover'.length), hasLength(2));
    });

    test('a recovery that fails again still asks on the next start', () async {
      final good = backup.decode(await backup.createVerified());
      await interrupt();
      (data.anime as _Anime).failNextRestore = true;
      await expectLater(
        backup.restoreAfterFailedRecovery(good),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('could not be fully restored'),
          ),
        ),
      );
      // The recovery files are untouched, and retries reuse the first copy.
      expect(kept(), isEmpty);
      final before = await data.books.storage.file(
        'companion-before-recovery.companion',
      );
      final firstCopy = await before.readAsBytes();
      final recovery = await data.books.storage.file(
        'companion-before-restore.companion',
      );
      expect(await recovery.readAsString(), 'damaged');
      await expectLater(
        backup.recoverInterruptedRestore(),
        throwsFormatException,
      );
      await backup.restoreAfterFailedRecovery(good);
      expect(await backup.recoveryBytes(), firstCopy);
      expect(await before.exists(), isFalse);
      await backup.recoverInterruptedRestore();

      // If the app closed just before the last rename, the next start does it.
      await recovery.rename(before.path);
      await backup.recoverInterruptedRestore();
      expect(await backup.recoveryBytes(), firstCopy);
    });

    test(
      'a failed restore recovery can be skipped without losing files',
      () async {
        await interrupt();
        await backup.skipFailedRecovery();
        expect(kept(), hasLength(2));
        await backup.recoverInterruptedRestore();
        expect(data.mangaLibrary.entries.single.title, 'Half restored');
      },
    );
  });

  test('app lock stays on when its saved value is missing', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(LibraryModel.platform, (call) async {
      if (call.method == 'appLockEnabled') return true;
      calls.add('${call.method}:${call.arguments}');
      return null;
    });
    final folder = Directory('${directory.path}/settings');
    await folder.create();
    final file = File('${folder.path}/settings.json');
    for (final (saved, expected) in [
      (null, true),
      ('{"theme":"dark"}', true),
      ('{"appLock":false}', false),
      ('{"appLock":true}', true),
    ]) {
      calls.clear();
      if (saved != null) await file.writeAsString(saved);
      final settings = ThemeNotifier(
        storage: StorageService(directory: folder),
      );
      await settings.load();
      expect(settings.appLock, expected, reason: '$saved');
      expect(calls, contains('widgetPrivacy:$expected'));
      settings.dispose();
    }
  });

  test('book progress can be saved after the clock goes back', () async {
    final now = DateTime.now();
    await data.books.addBook(
      Book(
        id: 'b',
        title: 'Book',
        totalPages: 300,
        status: BookStatus.reading,
        sessions: [
          ReadingSession(
            id: 's',
            startDate: now,
            currentPage: 50,
            totalLength: 300,
            progress: [
              ProgressEntry(
                date: now.add(const Duration(hours: 5)),
                page: 50,
                fromPage: 0,
              ),
            ],
          ),
        ],
      ),
    );
    expect(await data.books.updatePage(data.books.books.single, 60), isTrue);
    await data.books.load();
    final progress = data.books.books.single.openSession!.progress;
    expect(progress.map((p) => p.page), [50, 60]);

    final saved = progress.last.toJson();
    expect(saved['date'], endsWith('Z'));
    expect(ProgressEntry.fromJson(saved).date, progress.last.date);
    expect(ProgressEntry.fromJson(saved).date.isUtc, isFalse);
    final old = ProgressEntry.fromJson({
      'date': '2025-03-04T21:30:00.000',
      'page': 5,
    });
    expect(old.date, DateTime(2025, 3, 4, 21, 30));
  });

  group('anime', () {
    test('Undo restores the exact copy that was deleted', () async {
      final library = data.anime;
      await library.save(AnimeEntry(id: 'a', title: 'Show', currentEpisode: 3));
      await library.importEntries([
        AnimeEntry(id: 'a', title: 'Show', currentEpisode: 10),
      ], replace: true);
      final deleted = await library.remove('a');
      final reopened = AnimeLibrary(library.directory);
      await reopened.load();
      expect(reopened.trash.map((item) => item.id), contains(deleted));
      await reopened.restore(deleted);
      expect(reopened.entries.single.currentEpisode, 10);
      await expectLater(
        reopened.restore(reopened.trash.single.id),
        throwsFormatException,
      );
      expect(reopened.error, isNull);
      expect(reopened.trash.single.entry.currentEpisode, 3);
      reopened.dispose();
    });

    test('trash from older versions gets its own ids', () async {
      final state = data.anime.companionState();
      final row = {
        'entry': AnimeEntry(id: 'a', title: 'Show').toJson(),
        'deletedAt': DateTime.now().millisecondsSinceEpoch,
      };
      await data.anime.restoreCompanion({
        ...state,
        'trash': [row, row],
      });
      expect(data.anime.trash.map((item) => item.id).toSet(), hasLength(2));
    });

    test('completing a title dates it once and adds it to the diary', () async {
      final show = AnimeEntry(id: 'a', title: 'Show', currentEpisode: 11);
      final done = show.withStatus(
        AnimeStatus.completed,
        now: DateTime(2025, 6, 7, 23, 30),
      );
      expect(done.finishedDate, '2025-06-07');
      expect(
        done
            .withStatus(AnimeStatus.watching)
            .withStatus(AnimeStatus.completed)
            .finishedDate,
        '2025-06-07',
      );
      // An undated title that was already completed stays undated.
      final undated = AnimeEntry(title: 'Old', status: AnimeStatus.completed);
      expect(undated.withStatus(AnimeStatus.completed).finishedDate, '');
      expect(show.withStatus(AnimeStatus.dropped).finishedDate, '');
      await data.anime.save(done);
      final event = data.diary().single;
      expect((event.completed, event.year), (true, 2025));
    });

    test('bulk changes are one save, and all or nothing', () async {
      var saves = 0;
      data.anime.addListener(() {
        if (!data.anime.busy) saves++;
      });
      await data.anime.saveAll([
        for (var i = 0; i < 50; i++) AnimeEntry(id: '$i', title: 'Anime $i'),
      ]);
      await data.anime.removeAll({'1', '2'});
      expect(saves, 2);
      expect(data.anime.entries, hasLength(48));
      expect(data.anime.trash.map((item) => item.entry.id), ['1', '2']);
    });
  });

  group('title lookup', () {
    Uint8List kitsu() => Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'data': [
            {
              'id': '1',
              'attributes': {'canonicalTitle': 'Found', 'slug': 'found'},
            },
          ],
        }),
      ),
    );

    test('a Jikan outage is remembered across screens', () async {
      final status = CatalogStatus();
      var jikan = 0;
      TitleLookup screen() => TitleLookup(
        status: status,
        fetch: (uri) async {
          if (uri.host != 'api.jikan.moe') return kitsu();
          jikan++;
          throw const SocketException('unavailable');
        },
      );
      for (final title in ['One', 'Two']) {
        final found = await screen().search(TitleCatalog.anime, title);
        expect(found.single.title, 'Found');
      }
      expect(jikan, 1);
    });

    test('being offline is not remembered as an outage', () async {
      final status = CatalogStatus();
      final lookup = TitleLookup(
        status: status,
        fetch: (_) async => throw const SocketException('offline'),
      );
      await expectLater(
        lookup.search(TitleCatalog.anime, 'One'),
        throwsFormatException,
      );
      expect(status.skipJikan, isFalse);
      // If Kitsu stops answering during an outage, Jikan gets another chance.
      status.jikanFailed();
      await expectLater(
        lookup.search(TitleCatalog.anime, 'One'),
        throwsFormatException,
      );
      expect(status.skipJikan, isFalse);
    });
  });
}
