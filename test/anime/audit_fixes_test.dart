import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion/anime/anime_backup.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_library.dart';
import 'package:companion/anime/anime_screen.dart';
import 'package:companion/anime/library_controller.dart';
import 'package:companion/core/import_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// Has a pre-import snapshot that cannot be written back.
class _FailingLibrary extends AnimeLibrary {
  _FailingLibrary() : super(Directory.systemTemp);
  @override
  bool get hasSnapshot => true;
  @override
  Future<void> restoreSnapshot() async =>
      throw const FileSystemException('Disk full');
}

void main() {
  test('MyAnimeList exports that repeat an anime are refused', () {
    const xml = '''<?xml version="1.0"?><myanimelist>
<anime><series_animedb_id>1</series_animedb_id><series_title>First</series_title></anime>
<anime><series_animedb_id>1</series_animedb_id><series_title>First again</series_title></anime>
</myanimelist>''';
    expect(
      () => AnimeBackup.parse(bytes(xml)),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('more than once'),
        ),
      ),
    );
    // Rows without an id never collide.
    final unnumbered = AnimeBackup.parse(
      bytes(
        '<myanimelist><anime><series_title>A</series_title></anime>'
        '<anime><series_title>B</series_title></anime></myanimelist>',
      ),
    );
    expect(unnumbered.map((e) => e.title), ['A', 'B']);
  });

  group('markup is routed by its document root', () {
    const table =
        '<table><tr><th>Title</th><th>Status</th><th>Episodes</th></tr>'
        '<tr><td>Example</td><td>watching</td><td>3</td></tr></table>';

    test('HTML exports may start with any element or a comment', () {
      for (final html in [
        table,
        '<div>$table</div>',
        '<meta charset="utf-8">$table',
        '<!-- Anime-Planet export -->\n<div>$table</div>',
      ]) {
        final entry = AnimeBackup.parse(bytes(html)).single;
        expect(entry.title, 'Example', reason: html);
        expect(entry.currentEpisode, 3);
        expect(jsonDecode(readImportText(bytes(html))), isA<Map>());
      }
    });

    test('MyAnimeList XML stays XML, also after a comment', () {
      for (final xml in [
        '<?xml version="1.0"?><myanimelist><anime><series_title>X</series_title></anime></myanimelist>',
        '<myanimelist><anime><series_title>X</series_title></anime></myanimelist>',
        '  <!-- exported -->\n<myanimelist><anime><series_title>X</series_title></anime></myanimelist>',
      ]) {
        expect(readImportText(bytes(xml)), xml.trim());
        expect(AnimeBackup.parse(bytes(xml)).single.title, 'X');
      }
    });
  });

  test('gzip imports still decompress and keep their size limit', () {
    final entry = AnimeEntry(id: 'z', title: 'Zipped');
    final zipped = Uint8List.fromList(
      gzip.encode(utf8.encode(AnimeBackup.encode([entry]))),
    );
    expect(AnimeBackup.parse(zipped).single.title, 'Zipped');
    final bomb = Uint8List.fromList(
      gzip.encode(Uint8List(AnimeBackup.maxBytes + 1)),
    );
    expect(
      () => AnimeBackup.parse(bomb),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('exceeds 100 MB'),
        ),
      ),
    );
  });

  group('import index', () {
    test('finds the same match as importMatch', () {
      final existing = [
        AnimeEntry(id: '1', title: 'Same', year: 2020),
        AnimeEntry(id: '2', title: 'Same', year: 2020),
        AnimeEntry(id: '3', title: 'Unique', animeFormat: AnimeFormat.movie),
        AnimeEntry(id: '4', title: 'Twice'),
        AnimeEntry(id: '5', title: 'twice ', animeFormat: AnimeFormat.ova),
      ];
      final index = AnimeImportIndex(existing);
      final incoming = [
        AnimeEntry(id: '2', title: 'Other'),
        AnimeEntry(title: 'Same', year: 2020),
        AnimeEntry(title: 'unique', fromAnimePlanetExport: true),
        AnimeEntry(title: 'unique'),
        AnimeEntry(title: 'Twice', fromAnimePlanetExport: true),
        AnimeEntry(title: 'Missing', fromAnimePlanetExport: true),
      ];
      expect(
        [for (final e in incoming) index.match(e)?.id],
        ['2', '1', '3', null, '4', null],
      );
      // Ambiguous titles are left alone for Anime-Planet imports.
      expect(
        AnimeImportIndex([
          ...existing,
          AnimeEntry(id: '6', title: 'Twice', year: 1999),
        ]).match(
          AnimeEntry(
            title: 'twice',
            animeFormat: AnimeFormat.unknown,
            fromAnimePlanetExport: true,
          ),
        ),
        isNull,
      );
      for (final e in incoming) {
        expect(e.importMatch(existing)?.id, index.match(e)?.id);
      }
    });

    test('follows entries that are added and replaced', () {
      final index = AnimeImportIndex([
        AnimeEntry(id: 'a', title: 'Old name'),
        AnimeEntry(id: 'b', title: 'Second'),
      ]);
      index.replace(0, AnimeEntry(id: 'a', title: 'Second'));
      // The first entry with this identity is now the replaced one.
      expect(index.match(AnimeEntry(title: 'Second'))?.id, 'a');
      expect(index.match(AnimeEntry(title: 'Old name')), isNull);
      index.add(AnimeEntry(id: 'c', title: 'Third'));
      expect(index.matchIndex(AnimeEntry(title: 'Third')), 2);
      expect(index.entries.map((e) => e.id), ['a', 'b', 'c']);
    });

    test('merging many rows keeps one entry per match', () async {
      final directory = await Directory.systemTemp.createTemp('anime-audit-');
      addTearDown(() => directory.delete(recursive: true));
      final library = AnimeLibrary(directory);
      addTearDown(library.dispose);
      await library.saveAll([
        for (var i = 0; i < 300; i++)
          AnimeEntry(id: 'local-$i', title: 'Title $i', updatedAt: 1),
      ]);
      await library.importEntries([
        for (var i = 0; i < 600; i++)
          AnimeEntry(
            title: 'Title ${i % 400}',
            currentEpisode: i,
            updatedAt: 2 + i,
          ),
      ], replace: false);
      expect(library.entries, hasLength(400));
      expect(library.entries.first.id, 'local-0');
      // The later, newer row with the same title wins.
      expect(library.entries.first.currentEpisode, 400);
      expect(library.entries.last.title, 'Title 399');
    });
  });

  testWidgets('a pre-import restore that cannot be saved shows why', (
    tester,
  ) async {
    final library = _FailingLibrary();
    final controller = AnimeLibraryController(library);
    addTearDown(() {
      controller.dispose();
      library.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => controller.tools
                  .singleWhere((action) => action.id == 'trash')
                  .run(context),
              child: const Text('Open trash'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open trash'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Restore pre-import library'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.text(
        'Could not restore the pre-import library. Free some space and try again.',
      ),
      findsOneWidget,
    );
  });

  group('the anime editor refuses what the model would', () {
    Future<void> save(
      WidgetTester tester,
      Map<String, String> fields, {
      AnimeEntry? initial,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: AnimeEditor(key: UniqueKey(), initial: initial),
        ),
      );
      for (final MapEntry(:key, :value) in fields.entries) {
        final field = find.widgetWithText(TextFormField, key);
        await tester.ensureVisible(field);
        await tester.enterText(field, value);
      }
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
    }

    testWidgets('a length out of range names the range, not a key', (
      tester,
    ) async {
      await save(tester, {
        'Anime title': 'Long',
        'Total episodes (blank if unknown)': '12699999',
      });
      expect(
        find.text('Use a whole number from 1 to 100,000.'),
        findsOneWidget,
      );
      expect(find.textContaining('totalEpisodes'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('years and rewatches use their own ranges', (tester) async {
      await save(tester, {
        'Anime title': 'Old',
        'Release year': '0',
        'Rewatches': '10001',
      });
      expect(find.text('Use a whole number from 1 to 9,999.'), findsOneWidget);
      expect(find.text('Use a whole number from 0 to 10,000.'), findsOneWidget);
    });

    testWidgets('dates are checked in the form', (tester) async {
      await save(tester, {
        'Anime title': 'Dated',
        'Started (YYYY, YYYY-MM or YYYY-MM-DD)': 'June',
        'Finished (YYYY, YYYY-MM or YYYY-MM-DD)': '2021-02-30',
      });
      expect(
        find.text('Enter a real date as YYYY, YYYY-MM or YYYY-MM-DD.'),
        findsNWidgets(2),
      );
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('progress cannot pass the length', (tester) async {
      await save(tester, {
        'Anime title': 'Short',
        'Episodes watched': '13',
        'Total episodes (blank if unknown)': '12',
      });
      expect(
        find.text('Episodes watched cannot exceed total episodes.'),
        findsOneWidget,
      );
      await save(tester, {
        'Movie runtime (minutes)': '90',
        'Minutes watched': '120',
      }, initial: AnimeEntry(title: 'Film', animeFormat: AnimeFormat.movie));
      expect(
        find.text('Minutes watched cannot exceed the runtime.'),
        findsOneWidget,
      );
    });
  });

  group('MyAnimeList imports', () {
    String mal(String fields) =>
        '<myanimelist><anime><series_animedb_id>7</series_animedb_id>'
        '<series_title>Seven</series_title>$fields</anime></myanimelist>';

    test('match a merged title by its MyAnimeList id', () {
      final mine = AnimeEntry(
        id: 'local',
        title: 'Seven (TV)',
        year: 2020,
        malId: 7,
      );
      final row = AnimeBackup.parse(bytes(mal(''))).single;
      expect(AnimeImportIndex([mine]).match(row)?.id, 'local');
    });

    test('match an unambiguous title with a year they do not export', () {
      final row = AnimeBackup.parse(bytes(mal('<series_type>TV</series_type>')))
          .single;
      final mine = AnimeEntry(id: 'local', title: 'seven', year: 2020);
      expect(AnimeImportIndex([mine]).match(row)?.id, 'local');
      // Not another format, another MAL anime or one of two.
      for (final other in [
        [AnimeEntry(title: 'Seven', animeFormat: AnimeFormat.movie)],
        [AnimeEntry(title: 'Seven', year: 2020, malId: 8)],
        [
          AnimeEntry(title: 'Seven', year: 2020),
          AnimeEntry(title: 'Seven', year: 2021),
        ],
      ]) {
        expect(AnimeImportIndex(other).match(row), isNull);
      }
    });

    test('are only as new as their own dates', () {
      expect(AnimeBackup.parse(bytes(mal(''))).single.updatedAt, 0);
      expect(
        AnimeBackup.parse(
          bytes(
            mal(
              '<my_start_date>2020-01-05</my_start_date>'
              '<my_finish_date>2021-05-00</my_finish_date>',
            ),
          ),
        ).single.updatedAt,
        DateTime(2021, 5).millisecondsSinceEpoch,
      );
      expect(
        AnimeBackup.parse(
          bytes(mal('<my_last_updated>1600000000</my_last_updated>')),
        ).single.updatedAt,
        1600000000000,
      );
    });

    test('importing an old export again keeps newer local changes', () async {
      final directory = await Directory.systemTemp.createTemp('anime-mal-');
      addTearDown(() => directory.delete(recursive: true));
      final library = AnimeLibrary(directory);
      addTearDown(library.dispose);
      final xml = mal(
        '<series_episodes>12</series_episodes>'
        '<my_watched_episodes>3</my_watched_episodes>'
        '<my_status>Watching</my_status><my_comments>old</my_comments>'
        '<my_start_date>2020-01-05</my_start_date>',
      );
      await library.importEntries(
        AnimeBackup.parse(bytes(xml)),
        replace: false,
      );
      expect(library.entries.single.status, AnimeStatus.watching);
      final edited = AnimeEntry.fromJson(
        library.entries.single.toJson()
          ..['status'] = 'onHold'
          ..['note'] = 'mine'
          ..['updatedAt'] = DateTime.now().millisecondsSinceEpoch,
      );
      await library.saveAll([edited]);
      await library.importEntries(
        AnimeBackup.parse(bytes(xml)),
        replace: false,
      );
      expect(library.entries.single.status, AnimeStatus.onHold);
      expect(library.entries.single.note, 'mine');
    });

    test('a row watched past its length is clamped, not refused', () {
      final rows = AnimeBackup.parse(
        bytes(
          '<myanimelist>'
          '<anime><series_title>Over</series_title>'
          '<series_episodes>24</series_episodes>'
          '<my_watched_episodes>30</my_watched_episodes></anime>'
          '<anime><series_title>Fine</series_title></anime>'
          '</myanimelist>',
        ),
      );
      expect(rows.first.currentEpisode, 24);
      expect(rows.map((e) => e.title), ['Over', 'Fine']);
    });

    test('a completed movie of unknown runtime reads as completed', () {
      final movie = AnimeBackup.parse(
        bytes(
          mal(
            '<series_type>Movie</series_type>'
            '<series_episodes>1</series_episodes>'
            '<my_status>Completed</my_status>',
          ),
        ),
      ).single;
      expect(movie.progressLabel, 'Completed');
      expect(
        AnimeEntry(
          title: 'Unstarted',
          animeFormat: AnimeFormat.movie,
        ).progressLabel,
        '0 / ? min',
      );
    });
  });

  test('the CSV export starts with a byte-order mark', () {
    final csv = AnimeBackup.csv([AnimeEntry(title: 'Frieren')]);
    expect(csv, startsWith('\uFEFF"title",'));
  });

  test('finishing a rewatch records when it ended', () {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final again = AnimeEntry(
      title: 'Again',
      totalEpisodes: 2,
      status: AnimeStatus.completed,
      currentEpisode: 2,
      finishedDate: '2020-01-01',
    ).rewatch();
    expect(again.finishedDate, '2020-01-01');
    expect(again.withProgress(2).finishedDate, today);
    // A first watch keeps a finish date that was entered.
    expect(
      AnimeEntry(
        title: 'Once',
        totalEpisodes: 2,
        status: AnimeStatus.watching,
        finishedDate: '2020-01-01',
      ).withProgress(2).finishedDate,
      '2020-01-01',
    );
  });
}
