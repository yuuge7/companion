import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion/anime/anime_backup.dart';
import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_library.dart';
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
}
