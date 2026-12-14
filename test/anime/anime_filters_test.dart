import 'dart:io';

import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_filters.dart';
import 'package:companion/anime/anime_library.dart';
import 'package:companion/anime/library_controller.dart';
import 'package:companion/core/library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final frieren = AnimeEntry(
    id: 'frieren',
    title: 'Frieren',
    studio: 'Madhouse',
    year: 2023,
    season: 'Fall',
    tags: ['fantasy'],
    rating: 4.5,
    finishedDate: '2024-03-22',
    addedAt: 1,
  );
  final akira = AnimeEntry(
    id: 'akira',
    title: 'Akira',
    animeFormat: AnimeFormat.movie,
    studio: 'TMS',
    year: 1988,
    rating: 4,
    startedDate: '2020',
    addedAt: 3,
  );
  final unseen = AnimeEntry(id: 'unseen', title: 'Unseen', addedAt: 2);

  test('anime filter combines every field and treats 0 stars as unrated', () {
    final filter = AnimeFilter();
    expect(filter.active, isFalse);
    expect([frieren, akira, unseen].where(filter.matches), hasLength(3));
    filter
      ..studio = 'Madhouse'
      ..tag = 'fantasy'
      ..season = 'Fall'
      ..year = 2023
      ..finishedYear = 2024
      ..rating = 5
      ..format = AnimeFormat.tv;
    expect(filter.active, isTrue);
    expect([frieren, akira, unseen].where(filter.matches), [frieren]);
    expect(filter.copy().matches(akira), isFalse);
    filter.clear();
    expect(filter.active, isFalse);
    filter.rating = 0;
    expect([frieren, akira, unseen].where(filter.matches), [unseen]);
  });

  test(
    'anime sorts by studio, date added and last watched, unknowns last',
    () async {
      final directory = await Directory.systemTemp.createTemp('anime-sort');
      addTearDown(() => directory.delete(recursive: true));
      final library = AnimeLibrary(directory);
      await library.load();
      await library.saveAll([frieren, akira, unseen]);
      final controller = AnimeLibraryController(library);
      addTearDown(controller.dispose);
      List<String> ids(String sort, {bool reversed = false}) => controller
          .rows(
            LibraryDisplayQuery()
              ..sort = sort
              ..descending = reversed,
          )
          .map((row) => row.id)
          .toList();
      expect(ids('creator'), ['frieren', 'akira', 'unseen']);
      expect(ids('creator', reversed: true), ['akira', 'frieren', 'unseen']);
      expect(ids('added'), ['akira', 'unseen', 'frieren']);
      expect(ids('last'), ['frieren', 'akira', 'unseen']);
      expect(ids('last', reversed: true), ['akira', 'frieren', 'unseen']);
      expect(ids('year'), ['frieren', 'akira', 'unseen']);
      expect(ids('rating', reversed: true), ['akira', 'frieren', 'unseen']);
    },
  );
}
