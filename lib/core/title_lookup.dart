import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum TitleCatalog {
  film('film', 'Wikidata'),
  series('series', 'TVmaze'),
  manga('manga', 'Jikan / MyAnimeList'),
  anime('anime', 'Jikan / MyAnimeList');

  const TitleCatalog(this.label, this.source);
  final String label, source;
}

/// Catalog metadata only: personal progress, ratings and history are never fetched.
class TitleMetadata {
  const TitleMetadata({
    required this.catalog,
    required this.id,
    required this.title,
    required this.sourceUrl,
    this.creator = '',
    this.coverUrl = '',
    this.format = '',
    this.season = '',
    this.year,
    this.minutes,
    this.episodes,
    this.chapters,
    this.volumes,
  });
  final TitleCatalog catalog;
  final String id, title, sourceUrl, creator, coverUrl, format, season;
  final int? year, minutes, episodes, chapters, volumes;
  String get sourceName => id.startsWith('kitsu:') ? 'Kitsu' : catalog.source;
}

/// Remembers a Jikan outage, so every search does not have to wait for it.
class CatalogStatus {
  static final shared = CatalogStatus();
  static const retryAfter = Duration(minutes: 10);
  DateTime? _jikanFailedAt;
  bool get skipJikan =>
      _jikanFailedAt != null &&
      DateTime.now().difference(_jikanFailedAt!).abs() < retryAfter;
  void jikanFailed() => _jikanFailedAt = DateTime.now();
  void tryJikanAgain() => _jikanFailedAt = null;
}

class TitleLookup {
  TitleLookup({this.fetch, CatalogStatus? status})
    : _status =
          status ?? (fetch == null ? CatalogStatus.shared : CatalogStatus());
  final Future<Uint8List> Function(Uri)? fetch;
  final CatalogStatus _status;
  final _cache = <String, dynamic>{};

  /// Earliest time the next Jikan request may go out, on a monotonic clock
  /// so a change to the phone's time cannot stall a search. Shared by every
  /// lookup, since the limit is per device.
  static final _clock = Stopwatch()..start();
  static Duration _nextJikan = Duration.zero;
  static const maxBytes = 4 * 1024 * 1024;

  Future<dynamic> _json(
    Uri uri, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final key = uri.toString();
    if (_cache.containsKey(key)) return _cache[key];
    // Respect Jikan's burst limit, including an immediate result selection.
    if (uri.host == 'api.jikan.moe') {
      // Each call reserves its slot before waiting, so calls made close
      // together are spaced out instead of firing at once.
      final now = _clock.elapsed;
      final slot = _nextJikan > now ? _nextJikan : now;
      _nextJikan = slot + const Duration(milliseconds: 450);
      final wait = slot - now;
      if (wait > Duration.zero) await Future<void>.delayed(wait);
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..userAgent = 'Companion/1.2 (https://github.com/yuuge7/companion)';
    try {
      final bytes = await (() async {
        if (fetch != null) return fetch!(uri);
        final request = await client.getUrl(uri);
        // A redirect could lead off the catalog host: 3xx is an error below.
        request.followRedirects = false;
        final response = await request.close();
        if (response.statusCode == 429) {
          throw const FormatException(
            'The catalog is busy. Wait a moment before trying again.',
          );
        }
        if (response.statusCode != 200) {
          throw const FormatException(
            'The catalog could not answer. Try again.',
          );
        }
        final result = BytesBuilder();
        await for (final chunk in response) {
          if (result.length + chunk.length > maxBytes) {
            throw const FormatException('The catalog response was too large.');
          }
          result.add(chunk);
        }
        return result.takeBytes();
      })().timeout(timeout);
      if (bytes.length > maxBytes) {
        throw const FormatException('The catalog response was too large.');
      }
      final dynamic result;
      try {
        result = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        // A captive portal or proxy page is not a catalog answer.
        throw _unreadable;
      }
      if (result is Map &&
          (result['error'] != null || result['errors'] != null)) {
        throw const FormatException('The catalog could not answer. Try again.');
      }
      if (_cache.length >= 30) _cache.remove(_cache.keys.first);
      _cache[key] = result;
      return result;
    } on TimeoutException {
      throw const FormatException(
        'Search timed out. Try again or add manually.',
      );
    } on IOException {
      throw const FormatException(
        'Could not connect. Check your connection or add the title manually.',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<List<TitleMetadata>> search(TitleCatalog catalog, String query) async {
    final text = query.trim();
    if (text.isEmpty) return [];
    if (text.length > 200) {
      throw const FormatException('Use a title of 200 characters or fewer.');
    }
    switch (catalog) {
      case TitleCatalog.film:
        final response = await _json(
          _wiki({
            'action': 'query',
            'list': 'search',
            'srsearch': '$text haswbstatement:P31=Q11424',
            'srnamespace': '0',
            'srlimit': '12',
          }),
        );
        final rows = _at(_map(response), ['query', 'search']);
        final ids = _listOrEmpty(rows)
            .map((e) => _text(_at(e, ['title'])))
            .where(_entityId.hasMatch);
        final entities = await _entities(ids, claims: true);
        return ids
            .where((id) => entities[id] is Map)
            .map((id) => _film(id, entities[id]))
            .where((e) => e.title.isNotEmpty)
            .toList();
      case TitleCatalog.series:
        final rows = await _json(
          Uri.https('api.tvmaze.com', '/search/shows', {'q': text}),
        );
        return _list(rows)
            .take(12)
            .where((e) => e is Map && e['show'] is Map)
            .map((e) => _series(e['show']))
            .where((e) => e.title.isNotEmpty && e.id.isNotEmpty)
            .toList();
      case TitleCatalog.manga:
      case TitleCatalog.anime:
        if (_status.skipJikan) {
          try {
            return await _searchKitsu(catalog, text);
          } on FormatException {
            _status.tryJikanAgain();
            rethrow;
          }
        }
        try {
          // Kitsu can answer too, so do not wait long for a slow Jikan.
          final response = await _json(
            Uri.https('api.jikan.moe', '/v4/${catalog.name}', {
              'q': text,
              'limit': '12',
            }),
            timeout: const Duration(seconds: 5),
          );
          return _listOrEmpty(_map(response)['data'])
              .whereType<Map>()
              .map((e) => _jikan(catalog, e))
              .where((e) => e.title.isNotEmpty && e.id.isNotEmpty)
              .toList();
        } on FormatException {
          // If Kitsu fails too, the phone is probably offline: not an outage.
          final results = await _searchKitsu(catalog, text);
          _status.jikanFailed();
          return results;
        }
    }
  }

  Future<TitleMetadata> details(TitleMetadata item) async {
    switch (item.catalog) {
      case TitleCatalog.film:
        final entities = await _entities([item.id], claims: true);
        final entity = entities[item.id];
        if (entity is! Map) {
          throw const FormatException('This film is no longer available.');
        }
        final directorIds = _claims(
          entity,
          'P57',
        ).whereType<Map>().map((e) => _text(e['id'])).where(_entityId.hasMatch);
        final directors = await _entities(directorIds);
        return _film(
          item.id,
          entity,
          creator: directorIds
              .map((id) => _label(directors[id]))
              .where((name) => name.isNotEmpty)
              .join(', '),
        );
      case TitleCatalog.series:
        final show = _map(
          await _json(Uri.https('api.tvmaze.com', '/shows/${item.id}')),
        );
        // Counts for ongoing shows are deliberately unknown: aired episodes are
        // not a reliable total and must not imply completion in the editor.
        int? episodes;
        if (show['status'] == 'Ended') {
          final seasons = _list(
            await _json(
              Uri.https('api.tvmaze.com', '/shows/${item.id}/seasons'),
            ),
          );
          final counts = seasons
              .map((e) => _positive(_at(e, ['episodeOrder'])))
              .toList();
          if (counts.isNotEmpty && counts.every((e) => e != null)) {
            episodes = counts.fold<int>(0, (sum, n) => sum + n!);
          }
        }
        return _series(show, episodes: episodes);
      case TitleCatalog.manga:
      case TitleCatalog.anime:
        if (item.id.startsWith('kitsu:')) {
          final response = await _json(
            Uri.https(
              'kitsu.io',
              '/api/edge/${item.catalog.name}/${item.id.substring(6)}',
            ),
          );
          final data = _map(response)['data'];
          if (data is! Map) {
            throw const FormatException('This title is no longer available.');
          }
          return _kitsu(item.catalog, data);
        }
        final response = await _json(
          Uri.https('api.jikan.moe', '/v4/${item.catalog.name}/${item.id}'),
        );
        final data = _map(response)['data'];
        if (data is! Map) {
          throw const FormatException('This title is no longer available.');
        }
        return _jikan(item.catalog, data);
    }
  }

  Future<List<TitleMetadata>> _searchKitsu(
    TitleCatalog catalog,
    String text,
  ) async {
    final response = await _json(
      Uri.https('kitsu.io', '/api/edge/${catalog.name}', {
        'filter[text]': text,
        'page[limit]': '12',
      }),
    );
    return _listOrEmpty(_map(response)['data'])
        .whereType<Map>()
        .map((row) => _kitsu(catalog, row))
        .where((row) => row.title.isNotEmpty && row.id != 'kitsu:')
        .toList();
  }

  static TitleMetadata _kitsu(TitleCatalog catalog, Map row) {
    final attributes = row['attributes'];
    final a = attributes is Map ? attributes : const {};
    return TitleMetadata(
      catalog: catalog,
      id: 'kitsu:${row['id'] ?? ''}',
      title: _text(a['canonicalTitle']),
      sourceUrl: Uri.https(
        'kitsu.io',
        '/${catalog.name}/${_text(a['slug'])}',
      ).toString(),
      coverUrl: _url(_at(a, ['posterImage', 'medium'])),
      format: _text(a['subtype']),
      year: _year(a['startDate']),
      minutes: _positive(a['episodeLength']),
      episodes: _positive(a['episodeCount']),
      chapters: _positive(a['chapterCount']),
      volumes: _positive(a['volumeCount']),
    );
  }

  static const _unreadable = FormatException(
    'The catalog could not answer. Try again.',
  );
  // Unexpected shapes become the catalog error, never a raw TypeError.
  static Map _map(dynamic value) => value is Map ? value : throw _unreadable;
  static List _list(dynamic value) => value is List ? value : throw _unreadable;
  static List _listOrEmpty(dynamic value) =>
      value == null ? const [] : _list(value);

  /// Follows [path] through nested maps; null when any step is not a map.
  static dynamic _at(dynamic value, List<String> path) {
    for (final key in path) {
      if (value is! Map) return null;
      value = value[key];
    }
    return value;
  }

  static final _entityId = RegExp(r'^Q[1-9][0-9]*$');
  static String _text(dynamic value) => value is String ? value.trim() : '';
  static int? _positive(dynamic value) =>
      value is int && value > 0 ? value : null;
  static int? _year(dynamic value) {
    final match = RegExp(r'^\+?(\d{4})-').firstMatch(_text(value));
    return match == null ? null : int.tryParse(match[1]!);
  }

  static String _url(dynamic value) {
    final text = _text(value);
    final uri = Uri.tryParse(text);
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty
        ? text
        : '';
  }

  static Uri _wiki(Map<String, String> params) => Uri.https(
    'www.wikidata.org',
    '/w/api.php',
    {...params, 'format': 'json', 'maxlag': '5'},
  );
  Future<Map> _entities(Iterable<String> ids, {bool claims = false}) async {
    if (ids.isEmpty) return {};
    final response = await _json(
      _wiki({
        'action': 'wbgetentities',
        'ids': ids.take(50).join('|'),
        'props': claims ? 'labels|claims' : 'labels',
        'languages': 'en',
      }),
    );
    final entities = _map(response)['entities'];
    return entities == null ? {} : _map(entities);
  }

  static String _label(dynamic entity) =>
      _text(_at(entity, ['labels', 'en', 'value']));
  static List<dynamic> _claims(Map entity, String property) {
    final claims = _at(entity, ['claims', property]);
    return (claims is List ? claims : const [])
        .whereType<Map>()
        .where((e) => e['rank'] != 'deprecated')
        .map((e) => _at(e, ['mainsnak', 'datavalue', 'value']))
        .where((e) => e != null)
        .toList();
  }

  static TitleMetadata _film(String id, Map entity, {String creator = ''}) {
    final time = _claims(entity, 'P2047').whereType<Map>().firstOrNull;
    final parsed = num.tryParse(_text(time?['amount']));
    // "NaN" and "Infinity" parse too, and cannot be rounded.
    final amount = parsed != null && parsed.isFinite ? parsed : null;
    final unit = _text(time?['unit']);
    final minutes = amount == null
        ? null
        : unit.endsWith('/Q7727')
        ? amount.round()
        : unit.endsWith('/Q11574')
        ? (amount / 60).round()
        : unit.endsWith('/Q25235')
        ? (amount * 60).round()
        : null;
    final image = _claims(entity, 'P18').whereType<String>().firstOrNull;
    return TitleMetadata(
      catalog: TitleCatalog.film,
      id: id,
      title: _label(entity),
      creator: creator,
      sourceUrl: 'https://www.wikidata.org/wiki/$id',
      year: _year(
        _claims(entity, 'P577').whereType<Map>().firstOrNull?['time'],
      ),
      minutes: minutes != null && minutes > 0 ? minutes : null,
      coverUrl: image == null
          ? ''
          : Uri.https(
              'commons.wikimedia.org',
              '/wiki/Special:FilePath/$image',
              {'width': '400'},
            ).toString(),
    );
  }

  static TitleMetadata _series(Map show, {int? episodes}) => TitleMetadata(
    catalog: TitleCatalog.series,
    id: '${show['id'] ?? ''}',
    title: _text(show['name']),
    sourceUrl: _url(show['url']),
    coverUrl: _url(_at(show, ['image', 'medium'])),
    year: _year(show['premiered']),
    minutes: _positive(show['averageRuntime']) ?? _positive(show['runtime']),
    episodes: episodes,
  );
  static TitleMetadata _jikan(TitleCatalog catalog, Map row) {
    final people = row[catalog == TitleCatalog.anime ? 'studios' : 'authors'];
    final names = (people is List ? people : const []).whereType<Map>();
    final duration = _text(row['duration']);
    final hours =
        int.tryParse(RegExp(r'(\d+)\s*hr').firstMatch(duration)?[1] ?? '') ?? 0;
    final mins =
        int.tryParse(RegExp(r'(\d+)\s*min').firstMatch(duration)?[1] ?? '') ??
        0;
    return TitleMetadata(
      catalog: catalog,
      id: '${row['mal_id'] ?? ''}',
      title: _text(row['title']),
      sourceUrl: _url(row['url']),
      creator: names
          .map((e) => _text(e['name']))
          .where((e) => e.isNotEmpty)
          .join(', '),
      coverUrl: _url(_at(row, ['images', 'jpg', 'image_url'])),
      format: _text(row['type']),
      season: _text(row['season']),
      year:
          _positive(row['year']) ??
          _year(
            _at(row, [
              catalog == TitleCatalog.anime ? 'aired' : 'published',
              'from',
            ]),
          ),
      minutes: hours + mins > 0 ? hours * 60 + mins : null,
      episodes: _positive(row['episodes']),
      chapters: _positive(row['chapters']),
      volumes: _positive(row['volumes']),
    );
  }
}
