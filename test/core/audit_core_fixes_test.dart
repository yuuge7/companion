import 'dart:convert';
import 'dart:typed_data';

import 'package:companion/core/physical_collection.dart';
import 'package:companion/core/title_lookup.dart';
import 'package:companion/core/title_lookup_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List bytes(Object value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));
final portal = Uint8List.fromList(
  utf8.encode('<html><body>Sign in to Wi-Fi</body></html>'),
);
const unreadable = 'The catalog could not answer. Try again.';
Matcher formatError(String message) => throwsA(
  isA<FormatException>().having((e) => e.message, 'message', message),
);

void main() {
  group('physical collection volume bounds', () {
    test('a huge total never materialises more than 10,000 numbers', () {
      const huge = PhysicalCollection(totalVolumes: 999999999);
      expect(huge.hasMissingVolumes, isTrue);
      expect(huge.missingVolumes, hasLength(PhysicalCollection.maxVolumes));
      expect(huge.missingPreview(3), '1, 2, 3…');
    });

    test('hasMissingVolumes matches missingVolumes without building it', () {
      for (final (total, volumes) in [
        (null, <int>[]),
        (3, [1, 2, 3]),
        (3, [1, 2, 3, 7]),
        (3, [1, 3]),
        (5, <int>[]),
        (2, [2, 2, 1]),
      ]) {
        final c = PhysicalCollection(totalVolumes: total, volumes: volumes);
        expect(
          c.hasMissingVolumes,
          c.missingVolumes.isNotEmpty,
          reason: '$total $volumes',
        );
      }
    });

    test('missingPreview lists at most the limit', () {
      const c = PhysicalCollection(totalVolumes: 5, volumes: [1]);
      expect(c.missingPreview(2), '2, 3…');
      expect(c.missingPreview(4), '2, 3, 4, 5');
    });

    test('copyWith ignores out-of-range totals and keeps the last valid', () {
      const c = PhysicalCollection(totalVolumes: 5);
      expect(c.copyWith(totalVolumes: 999999999).totalVolumes, 5);
      expect(c.copyWith(totalVolumes: 0).totalVolumes, 5);
      expect(c.copyWith(totalVolumes: -3).totalVolumes, 5);
      expect(c.copyWith(totalVolumes: 10001).totalVolumes, 5);
      expect(c.copyWith(totalVolumes: 10000).totalVolumes, 10000);
      expect(c.copyWith(totalVolumes: 1).totalVolumes, 1);
      expect(c.copyWith(clearTotal: true).totalVolumes, isNull);
      expect(c.copyWith(shelf: 'Hall').totalVolumes, 5);
    });
  });

  group('title lookup malformed answers', () {
    test('a captive portal page becomes the catalog message', () async {
      final service = TitleLookup(fetch: (_) async => portal);
      await expectLater(
        service.search(TitleCatalog.series, 'Dark'),
        formatError(unreadable),
      );
      await expectLater(
        service.search(TitleCatalog.film, 'Arrival'),
        formatError(unreadable),
      );
    });

    test('unexpected JSON shapes become the catalog message', () async {
      for (final (catalog, body) in [
        (TitleCatalog.series, bytes({'show': 'not a list'})),
        (TitleCatalog.film, bytes(['not', 'a', 'map'])),
        (TitleCatalog.film, bytes('text')),
      ]) {
        final service = TitleLookup(fetch: (_) async => body);
        await expectLater(
          service.search(catalog, 'Dark'),
          formatError(unreadable),
        );
      }
    });

    test('odd nested shapes are skipped, not thrown', () async {
      final service = TitleLookup(
        fetch: (_) async => bytes({
          'data': [
            {
              'mal_id': 1,
              'title': 'Odd',
              'images': 'not a map',
              'studios': 'not a list',
              'aired': ['not', 'a', 'map'],
            },
          ],
        }),
      );
      final row = (await service.search(TitleCatalog.anime, 'Odd')).single;
      expect(row.title, 'Odd');
      expect(row.coverUrl, isEmpty);
      expect(row.creator, isEmpty);
    });

    test('a malformed Jikan answer falls back to Kitsu', () async {
      final service = TitleLookup(
        fetch: (uri) async => uri.host == 'api.jikan.moe'
            ? portal
            : bytes({
                'data': [
                  {
                    'id': '7',
                    'attributes': {'canonicalTitle': 'Frieren'},
                  },
                ],
              }),
      );
      final rows = await service.search(TitleCatalog.anime, 'Frieren');
      expect(rows.single.sourceName, 'Kitsu');
    });

    test('a wrongly shaped Jikan answer falls back to Kitsu too', () async {
      final service = TitleLookup(
        fetch: (uri) async => uri.host == 'api.jikan.moe'
            ? bytes(['unexpected'])
            : bytes({
                'data': [
                  {'id': '7', 'attributes': 'odd'},
                  {
                    'id': '8',
                    'attributes': {'canonicalTitle': 'Monster'},
                  },
                ],
              }),
      );
      final rows = await service.search(TitleCatalog.manga, 'Monster');
      expect(rows.single.title, 'Monster');
    });

    test('Kitsu details without data say the title is gone', () async {
      final service = TitleLookup(fetch: (_) async => bytes({'data': null}));
      await expectLater(
        service.details(
          const TitleMetadata(
            catalog: TitleCatalog.anime,
            id: 'kitsu:7',
            title: 'Gone',
            sourceUrl: '',
          ),
        ),
        formatError('This title is no longer available.'),
      );
    });
  });

  testWidgets('a blank lookup asks for a title instead of "No titles found"', (
    tester,
  ) async {
    final service = TitleLookup(
      fetch: (_) async => throw StateError('Unexpected network'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: TitleLookupScreen(catalog: TitleCatalog.film, lookup: service),
      ),
    );
    await tester.enterText(
      find.byKey(const ValueKey('title-lookup-query')),
      '   ',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Search'));
    await tester.pumpAndSettle();
    expect(find.text('Type a title to search.'), findsOneWidget);
    expect(find.textContaining('No titles found'), findsNothing);
  });
}
