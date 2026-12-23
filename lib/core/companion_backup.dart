import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../anime/anime_library.dart';
import '../books/services/storage_service.dart';
import '../film/app_state.dart' as film;
import '../manga/app_state.dart' as manga;
import '../manga/models/manga_entry.dart';
import 'atomic_file.dart';
import 'companion_data.dart';
import 'zip_limits.dart';

class CompanionBackupPreview {
  const CompanionBackupPreview({
    required this.books,
    required this.mangaEntries,
    required this.filmState,
    required this.animeState,
    required this.settings,
    required this.preferences,
    required this.createdAt,
    required this.bookSnapshots,
    this.covers = const {},
  });
  final ImportData books;
  final List<MangaEntry> mangaEntries;
  final Map<String, dynamic> filmState, animeState, settings, preferences;
  final DateTime createdAt;
  final Map<String, Uint8List> bookSnapshots;

  /// Covers by checksum, shared by the book library and its snapshots. Empty
  /// for schema 1, where each archive has its own copies.
  final Map<String, Uint8List> covers;
  Map<String, int> get counts => {
    'Books': books.books.length,
    'Manga': mangaEntries.length,
    'Film': (filmState['entries'] as List).length,
    'Anime': ((animeState['library'] as Map)['entries'] as List).length,
  };
}

class CompanionBackup {
  CompanionBackup(this.data);
  final CompanionData data;
  static const maxBytes = 150 * 1024 * 1024;

  /// Rollback copies never leave the device, so a library past [maxBytes]
  /// can still be restored over.
  static const maxRecoveryBytes = 512 * 1024 * 1024;
  static const _maxFiles = 20000;
  static const _tooLarge = FormatException(
    'Complete backup exceeds 150 MB. Export individual libraries instead.',
  );
  static const _names = {
    'books.bcbackup',
    'manga.json',
    'film.json',
    'anime.json',
    'settings.json',
    'preferences.json',
  };
  static final _snapshotName = RegExp(r'^book-snapshots/[0-9-]+\.bcbackup$');
  static final _coverName = RegExp(r'^book-covers/([a-f0-9]{64})\.jpg$');
  Future<File> get _recovery =>
      data.books.storage.file('companion-before-restore.companion');
  Future<File> get _journal =>
      data.books.storage.file('companion-restore-pending.json');
  // Written when a finished restore could not delete its journal.
  static const _finishedJournal = '{"pending":false}';
  // The libraries as an interrupted restore left them, while recovering.
  Future<File> get _beforeRecovery =>
      data.books.storage.file('companion-before-recovery.companion');
  Future<bool> hasRecovery() async => (await _recovery).exists();
  Future<Uint8List> recoveryBytes() async => (await _recovery).readAsBytes();

  /// Backups and restores of the same libraries never overlap: a backup made
  /// mid-restore would mix old and new libraries yet still pass validation.
  /// [CompanionData] is made as needed around the same libraries, so the lock
  /// belongs to the book library they all share.
  static final _locks = Expando<Future<void>>();
  Future<T> _exclusive<T>(Future<T> Function() action) {
    final result = (_locks[data.books] ?? Future<void>.value()).then(
      (_) => action(),
    );
    _locks[data.books] = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Creates a backup and checks that it can be restored. Use this for every
  /// backup that leaves the app.
  Future<Uint8List> createVerified() async {
    final bytes = await create();
    decode(bytes);
    return bytes;
  }

  Future<Uint8List> create({bool recoveryCopy = false}) =>
      _exclusive(() => _create(recoveryCopy: recoveryCopy));

  /// [create] for callers that already hold the lock.
  Future<Uint8List> _create({bool recoveryCopy = false}) async {
    await Future.wait([
      data.books.settle(),
      data.anime.settle(),
      data.mangaLibrary.settle(),
      data.filmLibrary.settle(),
      data.settings.settle(),
    ]);
    if (!recoveryCopy &&
        (data.hasLoadFailure ||
            data.books.saveError != null ||
            data.filmLibrary.saveError != null)) {
      throw const FormatException(
        'Recover the unreadable library or resolve its save error before creating a complete backup.',
      );
    }
    final books = data.books.allBooks;
    final files = <String, List<int>>{
      'manga.json': utf8.encode(
        jsonEncode(data.mangaLibrary.entries.map((e) => e.toJson()).toList()),
      ),
      'film.json': utf8.encode(jsonEncode(data.filmLibrary.companionState())),
      'anime.json': utf8.encode(jsonEncode(data.anime.companionState())),
      'settings.json': utf8.encode(jsonEncode(data.settings.toJson())),
      'preferences.json': utf8.encode(
        jsonEncode({
          'mode': data.preferences.getString('companion-mode-v1') ?? 'books',
          'mangaSort': data.mangaLibrary.sortMode.name,
          'filmSort': data.filmLibrary.sortMode.name,
        }),
      ),
    };
    // Snapshots mostly repeat the library's covers, so each cover is stored once.
    final storage = data.books.storage;
    final covers = <String, Uint8List>{};
    void checkSize() {
      final size = [
        ...files.values,
        ...covers.values,
      ].fold<int>(0, (sum, bytes) => sum + bytes.length);
      if (size > (recoveryCopy ? maxRecoveryBytes : maxBytes)) throw _tooLarge;
    }

    files['books.bcbackup'] = storage.detachCovers(
      await storage.backupBytes(books),
      covers,
    );
    checkSize();
    for (final snapshot in (await data.books.storage.snapshots()).take(10)) {
      final name = 'book-snapshots/${p.basename(snapshot.path)}';
      if (!_snapshotName.hasMatch(name)) {
        throw const FormatException(
          'An unreadable snapshot name prevents a complete backup.',
        );
      }
      final bytes = await _readSnapshot(snapshot);
      if (bytes == null) continue;
      try {
        // Its covers only count once the whole snapshot is known to be good.
        final candidate = {...covers};
        final detached = storage.detachCovers(bytes, candidate);
        storage.decodeBackup(detached, sharedCovers: candidate);
        files[name] = detached;
        covers.addAll(candidate);
      } catch (_) {
        // A damaged snapshot cannot be restored. Leave it on the device rather
        // than letting it block a backup of all four libraries.
        continue;
      }
      checkSize();
      // Keep the screen responsive between large snapshots.
      await Future<void>.delayed(Duration.zero);
    }
    for (final cover in covers.entries) {
      files['book-covers/${cover.key}.jpg'] = cover.value;
    }
    final archive = Archive();
    for (final file in files.entries) {
      archive.addFile(
        _coverName.hasMatch(file.key)
            ? ArchiveFile.noCompress(file.key, file.value.length, file.value)
            : ArchiveFile(file.key, file.value.length, file.value),
      );
    }
    final manifest = utf8.encode(
      jsonEncode({
        'app': 'Companion',
        'schemaVersion': 2,
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'files': {
          for (final file in files.entries)
            file.key: sha256.convert(file.value).toString(),
        },
      }),
    );
    archive.addFile(ArchiveFile('manifest.json', manifest.length, manifest));
    return Uint8List.fromList(ZipEncoder().encode(archive));
  }

  /// Null when [snapshot] is too large, or was pruned after it was listed.
  static Future<Uint8List?> _readSnapshot(File snapshot) async {
    try {
      if (await snapshot.length() > StorageService.maxImportBytes) return null;
      return await snapshot.readAsBytes();
    } on FileSystemException {
      if (!await snapshot.exists()) return null;
      rethrow;
    }
  }

  /// [recoveryCopy] allows the larger size of an on-device rollback copy.
  CompanionBackupPreview decode(Uint8List bytes, {bool recoveryCopy = false}) {
    final maxBytes = recoveryCopy ? maxRecoveryBytes : CompanionBackup.maxBytes;
    try {
      if (bytes.length > maxBytes) {
        throw const FormatException('Backup exceeds 150 MB.');
      }
      checkZipHeaders(
        bytes,
        maxBytes,
        () => const FormatException('Unsafe or oversized backup.'),
      );
      final decoder = ZipDecoder();
      final archive = decoder.decodeBytes(bytes);
      final headers = decoder.directory.fileHeaders;
      if (headers.isEmpty) {
        throw const FormatException(
          'Choose a complete Companion backup (.companion).',
        );
      }
      if (headers.length < _names.length + 1 ||
          headers.length > _maxFiles ||
          headers.map((e) => e.filename).toSet().length != headers.length) {
        throw const FormatException('Incomplete backup or duplicate files.');
      }
      final files = <String, Uint8List>{};
      var size = 0;
      for (final file in archive.files) {
        if (!file.isFile ||
            file.isSymbolicLink ||
            size + file.size > maxBytes ||
            (!_names.contains(file.name) &&
                file.name != 'manifest.json' &&
                !_coverName.hasMatch(file.name) &&
                !_snapshotName.hasMatch(file.name))) {
          throw const FormatException('Unsafe or oversized backup.');
        }
        // Headers can lie about sizes; count what actually inflates.
        final content = readZipEntry(
          file,
          maxBytes - size,
          () => const FormatException('Unsafe or oversized backup.'),
        );
        size += content.length;
        files[file.name] = content;
      }
      final manifest = jsonDecode(utf8.decode(files['manifest.json']!)) as Map;
      final schema = manifest['schemaVersion'];
      if (manifest['app'] != 'Companion' || (schema != 1 && schema != 2)) {
        throw const FormatException(
          'Choose a complete Companion backup (.companion).',
        );
      }
      if (files.keys.where(_snapshotName.hasMatch).length > 10 ||
          (schema == 1 && files.keys.any(_coverName.hasMatch))) {
        throw const FormatException('Unexpected files in this backup.');
      }
      final hashes = manifest['files'] as Map;
      if (hashes.length != files.length - 1 ||
          !hashes.keys.toSet().containsAll(_names)) {
        throw const FormatException('Incomplete backup manifest.');
      }
      for (final name in hashes.keys) {
        if (files[name] == null ||
            sha256.convert(files[name]!).toString() != hashes[name]) {
          throw const FormatException(
            'A backup checksum failed. Choose an undamaged copy.',
          );
        }
      }
      final covers = <String, Uint8List>{};
      for (final file in files.entries) {
        final hash = _coverName.firstMatch(file.key)?[1];
        if (hash == null) continue;
        // The content was checked above; its name must match it too.
        if (hashes[file.key] != hash) {
          throw const FormatException('A backup cover has the wrong name.');
        }
        covers[hash] = file.value;
      }
      dynamic json(String name) => jsonDecode(utf8.decode(files[name]!));
      final books = data.books.storage.decodeBackup(
        files['books.bcbackup']!,
        sharedCovers: covers,
      );
      final snapshots = <String, Uint8List>{};
      for (final file in files.entries.where(
        (e) => _snapshotName.hasMatch(e.key),
      )) {
        data.books.storage.decodeBackup(file.value, sharedCovers: covers);
        snapshots[p.basename(file.key)] = file.value;
      }
      final rows = json('manga.json') as List;
      // Older versions could save manga that shared an id. Keep every title.
      final entries = MangaEntry.withUniqueIds(
        rows
            .map((e) => MangaEntry.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
      );
      if (entries.any((e) => e.title.trim().isEmpty)) {
        throw const FormatException('Invalid manga entries.');
      }
      final filmState = json('film.json') as Map<String, dynamic>;
      final animeState = json('anime.json') as Map<String, dynamic>;
      film.AppState.validateCompanionState(filmState);
      AnimeLibrary.validateCompanionState(animeState);
      final settings = json('settings.json') as Map<String, dynamic>;
      _validateSettings(settings);
      final preferences = json('preferences.json') as Map<String, dynamic>;
      if (!{'books', 'manga', 'film', 'anime'}.contains(preferences['mode']) ||
          !manga.SortMode.values.asNameMap().containsKey(
            preferences['mangaSort'],
          ) ||
          !film.SortMode.values.asNameMap().containsKey(
            preferences['filmSort'],
          )) {
        throw const FormatException('Invalid backup preferences.');
      }
      return CompanionBackupPreview(
        books: books,
        mangaEntries: entries,
        filmState: filmState,
        animeState: animeState,
        settings: settings,
        preferences: preferences,
        bookSnapshots: snapshots,
        covers: covers,
        createdAt: DateTime.parse(manifest['createdAt'] as String),
      );
    } on FormatException {
      rethrow;
    } on LibraryFormatException catch (e) {
      throw FormatException(e.message);
    } catch (_) {
      throw const FormatException(
        'Damaged or incomplete Companion backup. Nothing was restored.',
      );
    }
  }

  static void _validateSettings(Map<String, dynamic> settings) {
    if (!{'system', 'light', 'dark'}.contains(settings['theme']) ||
        !{
          'exact',
          'approximate',
          'unknown',
        }.contains(settings['defaultPrecision']) ||
        !{0, 1}.contains(settings['firstDayOfWeek']) ||
        // Out-of-range goals fall back to defaults when settings load, so
        // older backups that hold them still restore.
        settings['goalYear'] is! int ||
        settings['goalTarget'] is! int ||
        settings['goalUnit'] is! String ||
        [
          'securePreview',
          'appLock',
          'dynamicColor',
          'autoSnapshots',
        ].any((k) => settings[k] is! bool)) {
      throw const FormatException('Invalid shared settings.');
    }
  }

  /// Whether [create] would include this snapshot.
  /// Null when [snapshot] was pruned after it was listed: there is nothing
  /// left to keep or delete.
  Future<bool?> _canBackUp(File snapshot) async {
    if (!_snapshotName.hasMatch(
      'book-snapshots/${p.basename(snapshot.path)}',
    )) {
      return false;
    }
    final Uint8List? bytes;
    try {
      bytes = await _readSnapshot(snapshot);
    } on FileSystemException {
      return false;
    }
    if (bytes == null) return await snapshot.exists() ? false : null;
    try {
      data.books.storage.decodeBackup(bytes);
      return true;
    } catch (_) {
      return false;
    }
  }

  List<Future<void> Function()> _steps(CompanionBackupPreview preview) => [
    () => data.books.restoreCompanion(preview.books),
    () async {
      final folder = Directory(
        p.join((await data.books.storage.directory).path, 'snapshots'),
      );
      final storage = data.books.storage;
      for (final existing in await storage.snapshots()) {
        final canBackUp = await _canBackUp(existing);
        if (canBackUp == null) continue;
        if (canBackUp) {
          if (!preview.bookSnapshots.containsKey(p.basename(existing.path))) {
            await existing.delete();
          }
        } else {
          // The recovery copy cannot include this one, so never delete it.
          await existing.rename(
            '${existing.path}.kept-${DateTime.now().microsecondsSinceEpoch}',
          );
        }
      }
      // Archives list snapshots newest first. Retention uses file times.
      var age = 0;
      for (final file in preview.bookSnapshots.entries) {
        final target = File(p.join(folder.path, file.key));
        await atomicWrite(
          target,
          storage.attachCovers(file.value, preview.covers),
        );
        await target.setLastModified(
          preview.createdAt.subtract(Duration(minutes: age++)),
        );
      }
    },
    () => data.mangaLibrary.restoreCompanion(preview.mangaEntries),
    () => data.filmLibrary.restoreCompanion(preview.filmState),
    () => data.anime.restoreCompanion(preview.animeState),
    () async {
      if (!await data.preferences.setString(
        'companion-mode-v1',
        preview.preferences['mode'] as String,
      )) {
        throw const FileSystemException('Could not save library preference.');
      }
      await data.mangaLibrary.restoreSort(
        manga.SortMode.values.byName(preview.preferences['mangaSort']),
      );
      data.filmLibrary.setSort(
        film.SortMode.values.byName(preview.preferences['filmSort']),
      );
      // App lock depends on this phone's screen lock, so a backup must neither
      // turn it on (you could be locked out) nor off (without authentication).
      if (!await data.settings.update({
        ...preview.settings,
        'appLock': data.settings.appLock,
      })) {
        throw const FileSystemException('Could not restore shared settings.');
      }
    },
  ];

  Future<void> restore(CompanionBackupPreview preview) =>
      _exclusive(() => _restore(preview));

  Future<void> _restore(CompanionBackupPreview preview) async {
    // A durable rollback copy and journal also cover process termination mid-restore.
    // A library that could not be read is empty in this copy. Restoring
    // keeps its damaged file next to it, so nothing is lost.
    final beforeBytes = await _create(recoveryCopy: true);
    final before = decode(beforeBytes, recoveryCopy: true);
    await _setAsideOldCopy();
    // The copy from an earlier restore may be all that is left of the
    // libraries before it, so it is set aside rather than replaced.
    final recovery = await _recovery;
    if (await recovery.exists()) {
      await recovery.rename(
        '${recovery.path}.kept-${DateTime.now().microsecondsSinceEpoch}',
      );
    }
    await atomicWrite(recovery, beforeBytes);
    await atomicWrite(await _journal, utf8.encode('{"pending":true}'));
    try {
      for (final step in _steps(preview)) {
        await step();
      }
    } catch (_) {
      var rollbackFailed = false;
      for (final step in _steps(before)) {
        try {
          await step();
        } catch (_) {
          rollbackFailed = true;
        }
      }
      // The previous libraries are back. A journal left pending would
      // restore them again at the next start, over any change made since.
      if (!rollbackFailed && !await _closeJournal()) {
        throw const FormatException(
          'Restore could not finish. Your previous libraries have been restored. Free some space and restart Companion before making changes.',
        );
      }
      throw FormatException(
        rollbackFailed
            ? 'Restore stopped. Restart Companion to recover your previous libraries. The recovery backup has been kept.'
            : 'Restore could not finish. Your previous libraries have been restored.',
      );
    }
    // Every step succeeded: a journal that cannot be deleted must not roll
    // back the finished restore, now or when the app next starts.
    if (!await _closeJournal()) {
      throw const FormatException(
        'Your backup was restored, but Companion could not record that it finished. Free some space and restore it again, or the next start may return your previous libraries.',
      );
    }
    await _pruneKept();
  }

  /// Marks the restore journal as no longer pending. False if it is still
  /// pending, so the next start would restore the recovery copy.
  Future<bool> _closeJournal() async {
    final journal = await _journal;
    try {
      await journal.delete();
      return true;
    } on FileSystemException {
      try {
        await atomicWrite(journal, utf8.encode(_finishedJournal));
        return true;
      } on FileSystemException {
        // A rename needs no free space.
        try {
          await journal.rename(
            '${journal.path}.kept-${DateTime.now().microsecondsSinceEpoch}',
          );
          return true;
        } on FileSystemException {
          return false;
        }
      }
    }
  }

  static Future<bool> _isFinished(File journal) async {
    try {
      return await journal.readAsString() == _finishedJournal;
    } on FileSystemException {
      return false;
    }
  }

  /// Copies set aside by earlier restores are kept, but only the newest
  /// [_keptCopies] of each kind: each can be as large as a whole backup.
  static const _keptCopies = 2;
  Future<void> _pruneKept() async {
    try {
      final folder = (await _recovery).parent;
      for (final base in [
        p.basename((await _recovery).path),
        p.basename((await _beforeRecovery).path),
      ]) {
        final kept = <(File, DateTime)>[];
        await for (final entry in folder.list(followLinks: false)) {
          if (entry is File &&
              p.basename(entry.path).startsWith('$base.kept-')) {
            kept.add((entry, await entry.lastModified()));
          }
        }
        kept.sort((a, b) => b.$2.compareTo(a.$2));
        for (final (file, _) in kept.skip(_keptCopies)) {
          await file.delete();
        }
      }
      // Unreadable snapshots set aside by restores are never listed as
      // snapshots, so only the newest few are kept here.
      final snapshots = Directory(p.join(folder.path, 'snapshots'));
      if (await snapshots.exists()) {
        final kept = <(File, DateTime)>[];
        await for (final entry in snapshots.list(followLinks: false)) {
          if (entry is File && entry.path.contains('.bcbackup.kept-')) {
            kept.add((entry, await entry.lastModified()));
          }
        }
        kept.sort((a, b) => b.$2.compareTo(a.$2));
        for (final (file, _) in kept.skip(_keptCopies)) {
          await file.delete();
        }
      }
    } on FileSystemException {
      // Tidying up never fails a restore that has already succeeded.
    }
  }

  Future<void> recoverInterruptedRestore() =>
      _exclusive(_recoverInterruptedRestore);

  Future<void> _recoverInterruptedRestore() async {
    final journal = await _journal;
    if (!await journal.exists()) {
      // Finishes a recovery that was closed right after it succeeded.
      final before = await _beforeRecovery;
      if (await before.exists() && !await hasRecovery()) {
        await before.rename((await _recovery).path);
      }
      await _setAsideOldCopy();
      return;
    }
    if (await _isFinished(journal)) {
      await journal.delete();
      return;
    }
    final previous = decode(await recoveryBytes(), recoveryCopy: true);
    for (final step in _steps(previous)) {
      await step();
    }
    await _setAsideOldCopy();
    await journal.delete();
  }

  /// [_beforeRecovery] is reused by retries of one failed recovery only. Once
  /// that is over, it must never stand in for a new copy.
  Future<void> _setAsideOldCopy() async {
    final before = await _beforeRecovery;
    if (await before.exists()) {
      await before.rename(
        '${before.path}.kept-${DateTime.now().microsecondsSinceEpoch}',
      );
    }
  }

  /// Restores [preview] when the automatic recovery copy cannot be used.
  ///
  /// The libraries may already be a mix, so there is nothing good to roll back
  /// to. The old recovery files stay in place until every step has succeeded.
  /// If one fails, the next start still shows the recovery choices.
  ///
  /// Some libraries may not have been reached by the restore, so they are all
  /// copied first. Retries keep that first copy and need no more space. It
  /// becomes the recovery copy that can be reviewed in the app.
  Future<void> restoreAfterFailedRecovery(CompanionBackupPreview preview) =>
      _exclusive(() => _restoreAfterFailedRecovery(preview));

  Future<void> _restoreAfterFailedRecovery(
    CompanionBackupPreview preview,
  ) async {
    final before = await _beforeRecovery;
    if (!await before.exists()) {
      await atomicWrite(before, await _create(recoveryCopy: true));
    }
    try {
      for (final step in _steps(preview)) {
        await step();
      }
    } catch (_) {
      throw const FormatException(
        'The backup could not be fully restored. Free some space, then choose it again.',
      );
    }
    await skipFailedRecovery();
    await before.rename((await _recovery).path);
  }

  /// Keeps the libraries as they are now. After an interrupted restore, only
  /// call this once the user knows they may be incomplete.
  ///
  /// The recovery files are renamed, which needs no free space. The journal
  /// goes last: until then, the next start still asks what to do.
  Future<void> skipFailedRecovery() async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (final file in [await _recovery, await _journal]) {
      if (await file.exists()) await file.rename('${file.path}.kept-$stamp');
    }
  }
}
