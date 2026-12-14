import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:companion/core/library.dart';
import 'package:companion/manga/app_state.dart';
import 'package:companion/manga/importers.dart';
import 'package:companion/manga/library_controller.dart';
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/storage.dart';

/// Tiny protobuf writer, the mirror of the Mihon reader.
class Pb {
  final _b = BytesBuilder();

  void _varint(int v) {
    while ((v & ~0x7f) != 0) {
      _b.addByte((v & 0x7f) | 0x80);
      v = v >>> 7;
    }
    _b.addByte(v);
  }

  void _tag(int field, int wire) => _varint((field << 3) | wire);

  void int64(int field, int v) {
    _tag(field, 0);
    _varint(v);
  }

  void boolean(int field, bool v) => int64(field, v ? 1 : 0);

  void bytes(int field, List<int> v) {
    _tag(field, 2);
    _varint(v.length);
    _b.add(v);
  }

  void string(int field, String v) => bytes(field, utf8.encode(v));

  void message(int field, Pb m) => bytes(field, m.toBytes());

  void float32(int field, double v) {
    _tag(field, 5);
    _b.add((ByteData(4)..setFloat32(0, v, Endian.little)).buffer.asUint8List());
  }

  Uint8List toBytes() => _b.toBytes();
}

Pb chapter(double number, {required bool read}) => Pb()
  ..boolean(4, read)
  ..float32(9, number);

Uint8List bytesOf(String s) => Uint8List.fromList(utf8.encode(s));

String malXml(String fields) =>
    '<myanimelist><manga><manga_title>X</manga_title>$fields</manga></myanimelist>';

class _FailingSortStore extends MangaStore {
  _FailingSortStore(super.prefs);

  @override
  Future<void> saveSortMode(String name) =>
      Future.error(StateError('disk full'));
}

MangaEntry entry(
  String title, {
  int chapter = 0,
  int? total,
  ShelfStatus status = ShelfStatus.reading,
}) => MangaEntry(
  id: 'id-$title',
  title: title,
  currentChapter: chapter,
  totalChapters: total,
  status: status,
  addedAt: 1,
  lastUpdated: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M1 start reread', () {
    test('is offered only for finished titles and can be undone', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await MangaStore.open());
      await state.replaceAll([
        entry('Reading', chapter: 3, total: 10),
        entry('Done', chapter: 10, total: 10),
        entry('Shelved', chapter: 4, status: ShelfStatus.read),
      ]);
      final rows = MangaLibraryController(state).rows(LibraryDisplayQuery());
      bool offers(String title) => rows
          .singleWhere((row) => row.title == title)
          .actions
          .any((action) => action.id == 'reread');
      expect(offers('Reading'), isFalse);
      expect(offers('Done'), isTrue);
      expect(offers('Shelved'), isTrue);

      final before = (await state.startReread('id-Done'))!;
      expect(state.byId('id-Done')!.currentChapter, 0);
      await state.update(before);
      expect(state.byId('id-Done')!.currentChapter, 10);
      expect(state.byId('id-Done')!.rereads, 0);
    });
  });

  group('M5 imported progress never passes the total', () {
    test('MyAnimeList read chapters are clamped to the series length', () {
      final e = parseMalXml(
        malXml(
          '<manga_chapters>162</manga_chapters>'
          '<my_read_chapters>200</my_read_chapters>',
        ),
      )!.single;
      expect(e.currentChapter, 162);
      expect(e.totalChapters, 162);
    });

    test('an unknown MyAnimeList total leaves progress alone', () {
      final e = parseMalXml(
        malXml(
          '<manga_chapters>0</manga_chapters>'
          '<my_read_chapters>200</my_read_chapters>',
        ),
      )!.single;
      expect(e.currentChapter, 200);
    });

    test('Mihon progress is clamped to the tracked total', () {
      final manga = Pb()
        ..string(3, 'Tracked')
        ..message(
          18,
          Pb()
            ..float32(6, 15)
            ..int64(7, 10),
        );
      final e = parseMihonBackup((Pb()..message(1, manga)).toBytes())!.single;
      expect(e.currentChapter, 10);
      expect(e.totalChapters, 10);
      expect(e.status, ShelfStatus.read);
    });
  });

  group('M6 one bad row', () {
    const raw =
        '[{"id":"bad","title":5},'
        '{"id":"a","title":"Good","currentChapter":3}]';

    test('is skipped on import, keeping the good rows', () {
      expect(MangaStore.parseExport(raw)!.single.title, 'Good');
      final rows = MangaStore.parseExportRows(raw)!;
      expect(rows.entries.single.title, 'Good');
      expect(rows.skipped, 1);
      final parsed = parseBackupFile(bytesOf(raw))!;
      expect(parsed.source, BackupSource.mangaCompanion);
      expect(parsed.entries.single.title, 'Good');
      expect(parsed.skipped, 1);
    });

    test('does not lock the shelf, and survives the next save', () async {
      SharedPreferences.setMockInitialValues({'manga-entries-v1': raw});
      final prefs = await SharedPreferences.getInstance();
      final store = MangaStore(prefs);
      final state = AppState(store);
      expect(state.loadFailed, isFalse);
      expect(state.entries.single.title, 'Good');
      expect(store.skippedOnLoad, 1);

      await state.setRating('a', 4);
      final copies = prefs
          .getKeys()
          .where((k) => k.startsWith('manga-entries-v1-damaged-'))
          .toList();
      expect(copies, hasLength(1));
      expect(prefs.getString(copies.single), raw);
      expect(store.skippedOnLoad, 0);

      // Only the original damage is kept, not one copy per save.
      await state.setRating('a', 5);
      expect(
        prefs.getKeys().where((k) => k.startsWith('manga-entries-v1-damaged-')),
        hasLength(1),
      );
    });
  });

  group('M7 impossible dates', () {
    test('a day the month does not have is no date', () {
      final e = parseMalXml(
        malXml('<my_start_date>2021-02-30</my_start_date>'),
      )!.single;
      expect(e.startedAt, isNull);
    });

    test('real and partly known dates still read', () {
      final e = parseMalXml(
        malXml('<my_start_date>2020-02-29</my_start_date>'),
      )!.single;
      expect(e.startedAt, DateTime(2020, 2, 29).millisecondsSinceEpoch);
      final partial = parseMalXml(
        malXml('<my_start_date>2019-03-00</my_start_date>'),
      )!.single;
      expect(partial.startedAt, DateTime(2019, 3).millisecondsSinceEpoch);
    });
  });

  test('M8 a gzip that unpacks past 100 MB is refused', () {
    final out = BytesBuilder(copy: false);
    final sink = ByteConversionSink.withCallback(out.add);
    final encoder = gzip.encoder.startChunkedConversion(sink);
    final chunk = Uint8List(1024 * 1024);
    for (var i = 0; i < 101; i++) {
      encoder.add(chunk);
    }
    encoder.close();
    expect(() => parseBackupFile(out.takeBytes()), throwsFormatException);
  });

  test('M8 a small gzip still unpacks', () {
    const own = '[{"id":"a","title":"Berserk","currentChapter":3}]';
    final zipped = Uint8List.fromList(gzip.encode(utf8.encode(own)));
    expect(parseBackupFile(zipped)!.entries.single.currentChapter, 3);
  });

  test('M9 infinite and NaN chapter numbers do not lose the backup', () {
    final manga = Pb()
      ..string(3, 'Odd numbers')
      ..message(16, chapter(double.infinity, read: true))
      ..message(16, chapter(double.nan, read: true))
      ..message(16, chapter(2, read: true))
      ..message(18, Pb()..float32(6, double.infinity));
    final other = Pb()..string(3, 'Plain');
    final parsed = parseMihonBackup(
      (Pb()
            ..message(1, manga)
            ..message(1, other))
          .toBytes(),
    )!;
    expect(parsed.map((e) => e.title), ['Odd numbers', 'Plain']);
    expect(parsed.first.currentChapter, 2);
  });

  test('M12 a failed sort save is recorded, not thrown', () async {
    SharedPreferences.setMockInitialValues({});
    final state = AppState(
      _FailingSortStore(await SharedPreferences.getInstance()),
    );
    final errors = <Object>[];
    await runZonedGuarded(() async {
      state.setSort(SortMode.title);
      await pumpEventQueue();
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
    expect(state.sortMode, SortMode.title);
  });

  group('MyAnimeList rows are only as new as their own dates', () {
    test('without a date or edit time, a row is older than any edit', () {
      final e = parseMalXml(
        malXml(
          '<my_status>Reading</my_status><my_read_chapters>3</my_read_chapters>',
        ),
      )!.single;
      expect(e.lastUpdated, 0);
      final started = parseMalXml(
        malXml('<my_start_date>2020-02-29</my_start_date>'),
      )!.single;
      expect(started.lastUpdated, DateTime(2020, 2, 29).millisecondsSinceEpoch);
      final edited = parseMalXml(
        malXml('<my_last_updated>1600000000</my_last_updated>'),
      )!.single;
      expect(edited.lastUpdated, 1600000000000);
    });

    test('importing an old export again keeps newer local changes', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await MangaStore.open());
      final first = parseMalXml(
        malXml(
          '<my_status>Reading</my_status><my_read_chapters>3</my_read_chapters>'
          '<my_start_date>2020-01-01</my_start_date>',
        ),
      )!;
      // A first import still adds the title.
      await state.applyMerge(
        state.planMerge(first, source: BackupSource.myAnimeList),
      );
      final mine = state.entries.single;
      await state.update(
        mine.copyWith(status: ShelfStatus.read, lastUpdated: 1 << 50),
      );
      final again = state.planMerge(
        parseMalXml(
          malXml(
            '<my_status>Reading</my_status><my_read_chapters>3</my_read_chapters>'
            '<my_start_date>2020-01-01</my_start_date>',
          ),
        )!,
        source: BackupSource.myAnimeList,
      );
      expect(again.changesAnything, isFalse);
    });
  });

  test('titles that differ only in punctuation are both merged', () async {
    SharedPreferences.setMockInitialValues({});
    final state = AppState(await MangaStore.open());
    final plan = state.planMerge([
      entry('Re:Zero').copyWith(id: 'a'),
      entry('Re Zero').copyWith(id: 'b'),
      entry('re zero ').copyWith(id: 'c', lastUpdated: 5),
    ]);
    expect(plan.added.map((e) => e.title), ['Re:Zero', 're zero ']);
    await state.applyMerge(plan);
    expect(state.entries, hasLength(2));
  });

  group('a merge planned before the shelf changed', () {
    test('keeps an edit made while the preview was open', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState(await MangaStore.open());
      await state.replaceAll([entry('Berserk', chapter: 1)]);
      final plan = state.planMerge([
        entry('Berserk', chapter: 5).copyWith(lastUpdated: 10),
      ]);
      expect(plan.updated, hasLength(1));
      await state.update(
        state.byId('id-Berserk')!.copyWith(currentChapter: 9, lastUpdated: 20),
      );
      final applied = await state.applyMerge(plan);
      expect(applied.updated, isEmpty);
      expect(state.byId('id-Berserk')!.currentChapter, 9);
    });

    test('keeps what a reload brought in', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final state = AppState(MangaStore(prefs));
      await state.replaceAll([entry('Berserk', chapter: 1)]);
      final plan = state.planMerge([
        entry('Berserk', chapter: 5).copyWith(lastUpdated: 10),
        entry('Monster').copyWith(lastUpdated: 10),
      ]);
      // The home screen widget saves a newer copy.
      await prefs.setString(
        'manga-entries-v1',
        MangaStore.toExportJson([
          entry('Berserk', chapter: 7).copyWith(lastUpdated: 30),
        ]),
      );
      await state.reloadFromDisk();
      expect(state.byId('id-Berserk')!.currentChapter, 7);
      final applied = await state.applyMerge(plan);
      expect(state.byId('id-Berserk')!.currentChapter, 7);
      expect(applied.added.single.title, 'Monster');
      expect(state.entries, hasLength(2));
    });
  });
}
