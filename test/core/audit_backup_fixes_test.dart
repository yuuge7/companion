import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_library.dart';
import 'package:companion/books/services/library_model.dart';
import 'package:companion/books/services/storage_service.dart';
import 'package:companion/books/services/theme_notifier.dart';
import 'package:companion/core/automatic_backup.dart';
import 'package:companion/core/companion_backup.dart';
import 'package:companion/core/companion_data.dart';
import 'package:companion/core/import_text.dart';
import 'package:companion/core/physical_collection.dart';
import 'package:companion/film/app_state.dart' as film;
import 'package:companion/film/storage.dart';
import 'package:companion/manga/app_state.dart' as manga;
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/storage.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Settings extends ThemeNotifier {
  _Settings({required super.storage});
  @override
  Future<void> applyPrivacy() async {}
}

/// Lists a snapshot that is pruned before it can be read.
class _Storage extends StorageService {
  _Storage(Directory directory) : super(directory: directory);
  bool vanish = false;
  @override
  Future<List<File>> snapshots() async => [
    ...await super.snapshots(),
    if (vanish) File('${(await directory).path}/snapshots/2025-01-01.bcbackup'),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late _Storage storage;
  late CompanionData data;
  late CompanionBackup backup;

  setUp(() async {
    messenger.setMockMethodCallHandler(
      LibraryModel.platform,
      (_) async => null,
    );
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    directory = await Directory.systemTemp.createTemp('companion-audit-');
    storage = _Storage(Directory('${directory.path}/books'));
    final books = LibraryModel(storage: storage)..autoSnapshots = false;
    final settings = _Settings(storage: storage);
    await books.load();
    await settings.load();
    data = CompanionData(
      books: books,
      settings: settings,
      mangaLibrary: manga.AppState(MangaStore(prefs)),
      filmLibrary: film.AppState(await ShelfStore.open(memoryOnly: true)),
      anime: AnimeLibrary(Directory('${directory.path}/anime')),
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

  Future<CompanionBackupPreview> previewWithManga(String title) async {
    await data.mangaLibrary.restoreCompanion([entry(title, title)]);
    return backup.decode(await backup.createVerified());
  }

  test('a second restore keeps the recovery copy of the first', () async {
    final second = await previewWithManga('Second');
    final third = await previewWithManga('Third');
    await data.mangaLibrary.restoreCompanion([entry('first', 'First')]);

    await backup.restore(second);
    await backup.restore(third);

    expect(data.mangaLibrary.entries.single.title, 'Third');
    final latest = backup.decode(await backup.recoveryBytes());
    expect(latest.mangaEntries.single.title, 'Second');
    final kept = Directory('${directory.path}/books')
        .listSync()
        .whereType<File>()
        .where(
          (f) => f.path.contains('companion-before-restore.companion.kept-'),
        )
        .toList();
    expect(kept, hasLength(1));
    final original = backup.decode(await kept.single.readAsBytes());
    expect(original.mangaEntries.single.title, 'First');
  });

  test('a backup made during a restore waits for all of it', () async {
    await data.mangaLibrary.restoreCompanion([entry('new', 'New manga')]);
    await data.anime.save(AnimeEntry(id: 'a', title: 'New anime'));
    final preview = backup.decode(await backup.createVerified());
    await data.mangaLibrary.restoreCompanion([entry('old', 'Old manga')]);
    await data.anime.removeAll({'a'});

    final restoring = backup.restore(preview);
    // Another instance, as the automatic backup handler makes its own.
    final during = CompanionBackup(data).createVerified();
    await restoring;
    final made = backup.decode(await during);
    expect(made.mangaEntries.single.title, 'New manga');
    expect(
      ((made.animeState['library'] as Map)['entries'] as List).single['title'],
      'New anime',
    );
  });

  test('a restore carries on when a snapshot is pruned mid-restore', () async {
    final preview = await previewWithManga('Restored');
    await data.mangaLibrary.restoreCompanion([entry('old', 'Old')]);
    storage.vanish = true;
    await backup.restore(preview);
    expect(data.mangaLibrary.entries.single.title, 'Restored');
  });

  test('a file that is not a zip asks for a Companion backup', () {
    expect(
      () => backup.decode(Uint8List.fromList(List.filled(500, 7))),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('Choose a complete Companion backup'),
        ),
      ),
    );
  });

  test(
    'a finished restore whose journal stayed is never rolled back',
    () async {
      final preview = await previewWithManga('Restored');
      await data.mangaLibrary.restoreCompanion([entry('old', 'Old')]);
      await backup.restore(preview);
      final journal = await storage.file('companion-restore-pending.json');
      await journal.writeAsString('{"pending":false}');

      await backup.recoverInterruptedRestore();

      expect(data.mangaLibrary.entries.single.title, 'Restored');
      expect(await journal.exists(), isFalse);
    },
  );

  test('import text accepts Latin-1 pages and skips spanning rows', () {
    final page =
        '<table><tr><th>Name</th><th>Status</th><th>Eps</th></tr>'
        '<tr><td>Caf\u00e9</td><td>Watched</td><td>12</td></tr>'
        '<tr><td colspan="3">Exported list</td></tr></table>';
    final decoded = jsonDecode(readImportText(latin1.encode(page))) as Map;
    expect((decoded['entries'] as List).single['name'], 'Caf\u00e9');
  });

  test('volume ranges stop at a bounded number of parts', () {
    expect(
      () => PhysicalCollection.parseVolumes(List.filled(1001, '1-2').join(',')),
      throwsFormatException,
    );
    expect(
      () => PhysicalCollection.parseVolumes('99999999999999999999'),
      throwsFormatException,
    );
  });

  test('backups skip a snapshot that is pruned after listing', () async {
    await data.mangaLibrary.restoreCompanion([entry('m', 'Manga')]);
    storage.vanish = true;
    final preview = backup.decode(await backup.createVerified());
    expect(preview.mangaEntries.single.title, 'Manga');
    expect(preview.bookSnapshots, isEmpty);
  });

  test(
    'native callers get a clean error when the file cannot be written',
    () async {
      final blocker = File('${directory.path}/not-a-folder');
      await blocker.writeAsString('file');
      await expectLater(
        AutomaticBackup.prepareForNative(
          data,
          '${blocker.path}/backup.companion',
        ),
        throwsA(
          isA<PlatformException>()
              .having((e) => e.code, 'code', 'backup_invalid')
              .having((e) => e.message, 'message', contains('storage')),
        ),
      );
    },
  );

  group('reading goal in a backup', () {
    Uint8List withSettings(Uint8List bytes, Map<String, dynamic> changes) {
      final files = <String, List<int>>{
        for (final file in ZipDecoder().decodeBytes(bytes).files)
          file.name: file.content as List<int>,
      };
      final settings = jsonDecode(
        utf8.decode(files['settings.json']!),
      ) as Map<String, dynamic>..addAll(changes);
      files['settings.json'] = utf8.encode(jsonEncode(settings));
      final manifest = jsonDecode(
        utf8.decode(files['manifest.json']!),
      ) as Map<String, dynamic>;
      (manifest['files'] as Map)['settings.json'] = sha256
          .convert(files['settings.json']!)
          .toString();
      files['manifest.json'] = utf8.encode(jsonEncode(manifest));
      final archive = Archive();
      for (final file in files.entries) {
        archive.addFile(ArchiveFile(file.key, file.value.length, file.value));
      }
      return Uint8List.fromList(ZipEncoder().encode(archive));
    }

    test(
      'out-of-range goals still restore; settings load falls back',
      () async {
        final bytes = await backup.createVerified();
        // Older builds could save these; refusing them would block the whole
        // four-library restore. ThemeNotifier.load replaces them with defaults.
        for (final odd in [
          {'goalTarget': 0},
          {'goalTarget': -3},
          {'goalYear': 1899},
          {'goalYear': 10000},
        ]) {
          expect(
            () => backup.decode(withSettings(bytes, odd)),
            returnsNormally,
            reason: '$odd',
          );
        }
        expect(
          () => backup.decode(withSettings(bytes, {'goalTarget': 'ten'})),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'Invalid shared settings.',
            ),
          ),
        );
        final valid = backup.decode(
          withSettings(bytes, {'goalTarget': 1, 'goalYear': 1900}),
        );
        expect(valid.settings['goalTarget'], 1);
        expect(
          backup
              .decode(withSettings(bytes, {'goalYear': 9999}))
              .settings['goalYear'],
          9999,
        );
      },
    );
  });
}
