import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:companion/core/library.dart';
import 'package:companion/film/app_state.dart';
import 'package:companion/film/library_controller.dart';
import 'package:companion/film/models/shelf_entry.dart';
import 'package:companion/film/models/viewing.dart';
import 'package:companion/film/storage.dart';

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
}
