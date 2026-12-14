import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:companion/core/library.dart';
import 'package:companion/film/app_state.dart';
import 'package:companion/film/import_plan.dart';
import 'package:companion/film/library_controller.dart';
import 'package:companion/film/models/shelf_entry.dart';
import 'package:companion/film/models/viewing.dart';
import 'package:companion/film/screens/edit_sheet.dart';
import 'package:companion/film/screens/settings_sheet.dart';
import 'package:companion/film/storage.dart';
import 'package:companion/film/theme.dart';

ShelfEntry title(
  String name, {
  String status = 'watchlist',
  String kind = 'film',
  int? episodes,
  int watched = 0,
  List<Viewing>? viewings,
}) => ShelfEntry(
  id: 'id-$name',
  title: name,
  kind: kind,
  status: status,
  episodes: episodes,
  watched: watched,
  viewings: viewings,
  addedAt: 1,
  lastUpdated: 1,
);

Future<AppState> stateWith(List<ShelfEntry> entries) async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState(await ShelfStore.open(memoryOnly: true));
  for (final e in entries) {
    await state.add(e);
  }
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('F2 watch again', () {
    test('is not offered for, and does nothing to, an unseen title', () async {
      final state = await stateWith([
        title('Unseen'),
        title('Seen', status: 'seen', viewings: [Viewing.now()]),
      ]);
      final rows = FilmLibraryController(state).rows(LibraryDisplayQuery());
      bool offers(String name) => rows
          .singleWhere((row) => row.title == name)
          .actions
          .any((action) => action.id == 'again');
      expect(offers('Unseen'), isFalse);
      expect(offers('Seen'), isTrue);

      final unseen = state.entries.firstWhere((e) => e.title == 'Unseen');
      await state.watchAgain(unseen);
      expect(unseen.viewings, isEmpty);
      expect(unseen.status, 'watchlist');

      final seen = state.entries.firstWhere((e) => e.title == 'Seen');
      await state.watchAgain(seen);
      expect(seen.plays, 2);
    });
  });

  group('F3 precision on an undated viewing', () {
    test('does not invent a date', () {
      for (final precision in ['day', 'month', 'year']) {
        final v = Viewing.undated()..setPrecision(precision);
        expect(v.at, isNull, reason: precision);
        expect(v.isDated, isFalse, reason: precision);
        expect(v.precision, 'unknown', reason: precision);
      }
    });

    test('still re-snaps a dated viewing', () {
      final v = Viewing()..setDate(DateTime(2019, 3, 6), 'day');
      v.setPrecision('year');
      expect(v.at, DateTime(2019).millisecondsSinceEpoch);
    });
  });

  test('F4 a backup with a byte order mark is read', () {
    const raw = '[{"id":"a","title":"Heat","kind":"film"}]';
    final document = ShelfStore.parseDocument('﻿$raw');
    expect(document.valid, isTrue);
    expect(document.entries.single.title, 'Heat');
  });

  test(
    'F10 stepping a seen series back puts it back on the watchlist',
    () async {
      final state = await stateWith([
        title(
          'Show',
          kind: 'series',
          status: 'seen',
          episodes: 3,
          watched: 3,
          viewings: [Viewing.now()],
        ),
      ]);
      final show = state.entries.single;
      await state.advanceEpisode(show, -1);
      expect(show.watched, 2);
      expect(show.status, 'watchlist');
      await state.advanceEpisode(show, 1);
      expect(show.status, 'seen');
      // Finishing it again does not log a second time through.
      expect(show.plays, 1);
    },
  );

  group('F13 another section\'s backup', () {
    test('says which section it belongs to', () {
      final envelope = ShelfStore.parseDocument(
        '{"app":"Manga Companion","entries":[]}',
      );
      expect(envelope.valid, isFalse);
      expect(envelope.error, contains('Manga backup'));

      final rows = ShelfStore.parseDocument(
        '[{"id":"a","title":"Berserk","currentChapter":3}]',
      );
      expect(rows.valid, isFalse);
      expect(rows.error, contains('Manga entries'));
    });

    test('damaged JSON is still called damaged', () {
      expect(
        ShelfStore.parseDocument('{broken').error,
        'The JSON is damaged, truncated or unreadable.',
      );
    });
  });

  group('audit 2026-12', () {
    const device = MethodChannel('dev.ionel.movie_companion/device');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // Widget tests run on fake time, so an unanswered platform call would
    // never return.
    setUp(
      () => messenger.setMockMethodCallHandler(
        device,
        (call) async =>
            call.method == 'backupStatus' ? {'enabled': false} : null,
      ),
    );
    tearDown(() => messenger.setMockMethodCallHandler(device, null));

    test(
      '1 a merge that changes nothing keeps the pre-import snapshot',
      () async {
        final state = await stateWith([title('Heat')]);
        final incoming = title('Heat')
          ..note = 'changed'
          ..lastUpdated = 5;
        await state.importEntries([incoming.copy()], replace: false);
        expect(state.entries.single.note, 'changed');
        final firstSnapshotAt = state.snapshotAt;

        // The same file again: every row unchanged.
        await state.importEntries([incoming.copy()], replace: false);
        expect(state.snapshotAt, firstSnapshotAt);

        await state.restoreSnapshot();
        expect(state.entries.single.note, '');
      },
    );

    test('1 replace with no rows is still a real change', () async {
      final state = await stateWith([title('Heat')]);
      await state.importEntries([], replace: true);
      expect(state.entries, isEmpty);
      expect(state.hasSnapshot, isTrue);
    });

    test('2 one local title is claimed by one incoming row only', () async {
      final state = await stateWith([title('Heat')]);
      final first = title('Heat')
        ..id = 'first'
        ..note = 'first'
        ..lastUpdated = 5;
      final second = title('Heat')
        ..id = 'second'
        ..note = 'second'
        ..lastUpdated = 6;
      final plan = ImportPlan(state.entries, [first, second]);
      expect(plan.rows.map((r) => r.change), [
        ImportChange.updated,
        ImportChange.conflict,
      ]);
      expect(plan.rows.last.useIncoming, isFalse);
      expect(plan.count(ImportChange.updated), 1);

      await state.applyImport(plan, replace: false);
      expect(state.entries.single.note, 'first');
      expect(state.entries.single.id, 'id-Heat');
    });

    test('3 exports are compact and a full shelf fits the import limit', () {
      final entries = List.generate(
        ShelfStore.maxEntries,
        (i) => title('Film $i', status: 'seen', viewings: [Viewing.now()])
          ..id = 'film-$i'
          ..director = 'Some Director'
          ..runtime = 100
          ..year = 1999
          ..note = 'A one-line verdict, the way people actually write them.'
          ..tags = ['cinema', 'with family']
          ..posterUrl = 'https://example.com/posters/$i.jpg',
      );
      final raw = ShelfStore.toExportJson(entries);
      expect(raw, isNot(contains('\n')));
      expect(utf8.encode(raw).length, lessThan(ShelfStore.maxImportBytes));
      final document = ShelfStore.parseDocument(raw);
      expect(document.valid, isTrue);
      expect(document.entries, hasLength(ShelfStore.maxEntries));
    });

    test('4 companion restore applies the file-import row bounds', () async {
      final state = await stateWith([title('Show', kind: 'series')]);
      Map<String, dynamic> withRow(Map<String, dynamic> patch) {
        final companion = state.companionState();
        (companion['entries'] as List)[0] = {
          ...(companion['entries'] as List)[0] as Map<String, dynamic>,
          ...patch,
        };
        return companion;
      }

      expect(
        () => AppState.validateCompanionState(withRow({'episodes': 0})),
        throwsFormatException,
      );
      expect(
        () => AppState.validateCompanionState(
          withRow({'episodes': 3, 'watched': 5}),
        ),
        throwsFormatException,
      );
      expect(
        () => AppState.validateCompanionState(
          withRow({'episodes': 3, 'watched': 2}),
        ),
        returnsNormally,
      );
    });

    test(
      '4 progress never exceeds the episode count or divides by zero',
      () async {
        final parsed = ShelfEntry.fromJson({
          'id': 'a',
          'title': 'Show',
          'kind': 'series',
          'episodes': 3,
          'watched': 9,
        });
        expect(parsed.watched, 3);

        final state = await stateWith([
          title('Empty', kind: 'series', episodes: 0),
        ]);
        final row = FilmLibraryController(state)
            .rows(LibraryDisplayQuery()..sort = 'progress')
            .single;
        expect(row.fraction, isNull);
      },
    );

    testWidgets('5 saving twice pops only the editor', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final state = await stateWith([title('Heat')]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Text('Library page')),
        ),
      );
      final context = tester.element(find.text('Library page'));
      ShelfEntry? saved;
      showEditSheet(
        context,
        initial: state.entries.single,
        state: state,
        fullPage: true,
      ).then((entry) => saved = entry);
      await tester.pumpAndSettle();
      // The navigator absorbs pointers after a pop, but keyboard and
      // accessibility activation do not go through it.
      final save = tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Save'))
          .onPressed!;
      save();
      save();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Library page'), findsOneWidget);
      expect(saved?.title, 'Heat');
    });

    test('6 an imported year outside the form range is dropped', () {
      final document = ShelfStore.parseDocument(
        jsonEncode([
          {'id': 'a', 'title': 'Typo', 'year': 19999},
          {'id': 'b', 'title': 'Zero', 'year': 0},
          {'id': 'c', 'title': 'Heat', 'year': 1995},
        ]),
      );
      expect(document.issues, isEmpty);
      expect(document.entries.map((e) => e.year), [null, null, 1995]);
    });

    testWidgets('7 undo after the title is back on the shelf explains why', (
      tester,
    ) async {
      final state = await stateWith([title('Heat')]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Text('Library page')),
        ),
      );
      final context = tester.element(find.text('Library page'));
      final row = FilmLibraryController(state)
          .rows(LibraryDisplayQuery())
          .single;
      await tester.runAsync(
        () => row.actions.singleWhere((a) => a.id == 'delete').run(context),
      );
      await tester.pumpAndSettle();
      // The same title comes back another way before Undo is pressed.
      await tester.runAsync(() => state.add(title('Heat')));
      await tester.tap(find.text('Undo'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('This title is already on your shelf.'), findsOneWidget);
    });

    test('8 moving a finished series to the watchlist keeps it seen', () async {
      final state = await stateWith([
        title(
          'Show',
          kind: 'series',
          status: 'seen',
          episodes: 3,
          watched: 3,
          viewings: [Viewing.now()],
        ),
        title(
          'Other',
          kind: 'series',
          status: 'seen',
          episodes: 2,
          watched: 2,
          viewings: [Viewing.now()],
        ),
      ]);
      final show = state.entries.firstWhere((e) => e.title == 'Show');
      await state.setStatus(show, 'watchlist');
      expect(show.status, 'seen');
      expect(show.watched, 3);

      await state.bulk({'id-Other'}, status: 'watchlist');
      expect(
        state.entries.firstWhere((e) => e.title == 'Other').status,
        'seen',
      );

      final unfinished = title('Run', kind: 'series', episodes: 3, watched: 1)
        ..status = 'bailed';
      await state.add(unfinished);
      await state.setStatus(unfinished, 'watchlist');
      expect(unfinished.status, 'watchlist');
    });

    test('9 only web poster addresses survive an import', () {
      final document = ShelfStore.parseDocument(
        jsonEncode([
          {'id': 'a', 'title': 'A', 'posterUrl': 'file:///etc/passwd'},
          {'id': 'b', 'title': 'B', 'posterUrl': 'javascript:alert(1)'},
          {'id': 'c', 'title': 'C', 'posterUrl': 'https:///no-host'},
          {'id': 'd', 'title': 'D', 'posterUrl': 'https://example.com/d.jpg'},
        ]),
      );
      expect(document.issues, isEmpty);
      expect(document.entries.map((e) => e.posterUrl), [
        '',
        '',
        '',
        'https://example.com/d.jpg',
      ]);
      expect(ShelfEntry.isWebUrl('http://example.com/a.png'), isTrue);
      expect(ShelfEntry.isWebUrl('content://media/1'), isFalse);
    });

    testWidgets('9 the editor refuses a poster that is not a web address', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final state = await stateWith([
        title('Heat')..posterUrl = 'https://example.com/heat.jpg',
      ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Text('Library page')),
        ),
      );
      final context = tester.element(find.text('Library page'));
      showEditSheet(
        context,
        initial: state.entries.single,
        state: state,
        fullPage: true,
      );
      await tester.pumpAndSettle();
      final poster = find.widgetWithText(
        TextField,
        'https://example.com/heat.jpg',
      );
      await tester.ensureVisible(poster);
      await tester.enterText(poster, 'file:///etc/passwd');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Library page'), findsNothing);
      expect(
        find.text('Poster URL must start with http or https.'),
        findsOneWidget,
      );
    });

    test('10 CSV still neutralises formula cells', () {
      final csv = ShelfStore.toCsv([title('=cmd'), title('Plain')]);
      expect(csv, contains('"\'=cmd"'));
      expect(csv, contains('"Plain"'));
    });

    testWidgets('11 a failed diagnostics copy says so', (tester) async {
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'denied');
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final state = await stateWith([]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Text('Library page')),
        ),
      );
      showSettingsSheet(tester.element(find.text('Library page')), state);
      await tester.pumpAndSettle();
      final copy = find.text('Copy diagnostics');
      await tester.scrollUntilVisible(
        copy,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(copy);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Could not copy diagnostics. Try again.'), findsWidgets);
    });
  });
}
