import '../core/import_text.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';

import '../core/backup_type.dart';
import 'anime_entry.dart';

class AnimeBackup {
  static const maxBytes = 100 * 1024 * 1024;
  static const maxEntries = 100000;

  static String encode(List<AnimeEntry> entries) =>
      const JsonEncoder.withIndent('  ').convert({
        'app': 'Anime Companion',
        'schemaVersion': 1,
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'count': entries.length,
        'entries': entries.map((e) => e.toJson()).toList(),
      });

  static List<AnimeEntry> parse(Uint8List bytes) {
    if (bytes.length > maxBytes) {
      throw const FormatException('Anime imports are limited to 100 MB.');
    }
    if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      // Check decompressed size while streaming to avoid allocating a gzip bomb.
      final chunks = BytesBuilder(copy: false);
      final limited = _LimitedSink(chunks, maxBytes);
      final decoder = gzip.decoder.startChunkedConversion(limited);
      decoder.add(bytes);
      decoder.close();
      bytes = chunks.takeBytes();
    }
    final text = readImportText(bytes);
    if (text.startsWith('<')) return _mal(text);
    final decoded = jsonDecode(text);
    // Storage decoding remains strict: only the file-import path accepts AP.
    if (decoded is Map && decoded['app'] == null) {
      requireBackupType(decoded, CompanionMode.anime);
      return _animePlanet(decoded);
    }
    return decodeDocument(decoded);
  }

  /// File-import limits do not make a larger, already-saved library unreadable.
  static List<AnimeEntry> decodeDocument(
    Object? decoded, {
    bool enforceLimits = true,
  }) {
    requireBackupType(decoded, CompanionMode.anime);
    if (decoded is! Map ||
        decoded['app'] != 'Anime Companion' ||
        decoded['schemaVersion'] != 1 ||
        decoded['entries'] is! List) {
      throw const FormatException(
        'Choose Anime Companion JSON, Anime-Planet anime JSON or MyAnimeList anime XML.',
      );
    }
    final rows = decoded['entries'] as List;
    if (decoded['count'] != rows.length ||
        (enforceLimits && rows.length > maxEntries)) {
      throw const FormatException('Invalid anime backup count.');
    }
    final entries = <AnimeEntry>[];
    final ids = <String>{};
    for (var i = 0; i < rows.length; i++) {
      try {
        final entry = AnimeEntry.fromJson(
          Map<String, dynamic>.from(rows[i] as Map),
        );
        if (!ids.add(entry.id)) {
          throw const FormatException('Duplicate anime id.');
        }
        entries.add(entry);
      } catch (e) {
        throw FormatException(
          'Anime row ${i + 1}: ${e is FormatException ? e.message : "Invalid field."}',
        );
      }
    }
    return entries;
  }

  /// AP exports progress, status, rating, watch count and dates, but no series
  /// format or runtime. Keep those unknown instead of guessing TV/minutes.
  /// A watched title's episode count is its length; others stay unknown.
  static List<AnimeEntry> _animePlanet(Map document) {
    final rows = document['entries'];
    if (rows is! List || rows.isEmpty) {
      // An empty, untyped external list cannot prove that it is anime.
      throw const FormatException(
        'Choose a non-empty Anime-Planet anime JSON export.',
      );
    }
    if (rows.length > maxEntries) {
      throw const FormatException('Too many anime titles.');
    }
    final result = <AnimeEntry>[];
    final ids = <String>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    final exportedAt = animePlanetExportedAt(document);
    for (var i = 0; i < rows.length; i++) {
      try {
        final row = rows[i];
        if (row is! Map ||
            !row.containsKey('eps') ||
            row.containsKey('ch') ||
            row.containsKey('vol')) {
          throw const FormatException(
            'Choose the anime export, not manga or a mixed list.',
          );
        }
        final rawTitle = row['name'];
        if (rawTitle is! String || rawTitle.trim().isEmpty) {
          throw const FormatException('Anime title is required.');
        }
        final title = rawTitle.trim();
        final id = 'ap-${sha256.convert(utf8.encode(title.toLowerCase()))}';
        if (!ids.add(id)) throw const FormatException('Duplicate anime title.');
        final status = switch (row['status']
            ?.toString()
            .trim()
            .toLowerCase()
            .replaceAll('’', "'")) {
          'watched' => AnimeStatus.completed,
          'watching' => AnimeStatus.watching,
          'want to watch' => AnimeStatus.planned,
          'stalled' => AnimeStatus.onHold,
          'dropped' => AnimeStatus.dropped,
          "won't watch" => AnimeStatus.wontWatch,
          _ => throw const FormatException('Unrecognized Anime-Planet status.'),
        };
        int count(String key) {
          final raw = row[key];
          if (raw == null || raw == '') return 0;
          final value = raw is num ? raw : num.tryParse('$raw');
          if (value == null ||
              !value.isFinite ||
              value < 0 ||
              value > 100000 ||
              value != value.roundToDouble()) {
            throw FormatException('Invalid $key.');
          }
          return value.toInt();
        }

        // Older versions always used the [written] date, ignoring the offset.
        String date(String key, {bool written = false}) {
          final raw = row[key];
          if (raw == null || raw == '') return '';
          if (raw is! String) throw FormatException('Invalid $key.');
          final zoned = written ? null : readZonedTimestamp(raw);
          if (zoned != null) return zoned.toIso8601String().substring(0, 10);
          final match = RegExp(
            r'^(\d{4})(?:-(\d{2})(?:-(\d{2}))?)?(?:[ T].*)?$',
          ).firstMatch(raw.trim());
          if (match == null) throw FormatException('Invalid $key.');
          final year = match[1]!;
          final month = match[2];
          final day = match[3];
          if (year == '0000') return '';
          if (month == null || month == '00') return year;
          if (day == null || day == '00') return '$year-$month';
          return '$year-$month-$day';
        }

        final rawRating = row['rating'];
        final rating = rawRating == null || rawRating == ''
            ? 0.0
            : double.tryParse('$rawRating');
        if (rating == null ||
            !rating.isFinite ||
            rating < 0 ||
            rating > 5 ||
            rating * 2 != (rating * 2).roundToDouble()) {
          throw const FormatException('Invalid Anime-Planet rating.');
        }
        final times = count('times');
        final episodes = count('eps');
        final started = date('started');
        final completed = date('completed');
        // Moving a title back to "want to watch" leaves its old dates behind,
        // and for dropped or stalled titles "completed" is when they stopped,
        // even during a rewatch.
        final unstarted =
            status == AnimeStatus.planned || status == AnimeStatus.wontWatch;
        final finished =
            status == AnimeStatus.completed ||
            (status == AnimeStatus.watching && times > 0);
        final entry = AnimeEntry(
          id: id,
          title: title,
          animeFormat: AnimeFormat.unknown,
          status: status,
          currentEpisode: episodes,
          totalEpisodes: status == AnimeStatus.completed && episodes > 0
              ? episodes
              : null,
          rating: rating,
          rewatches: times > 1 ? times - 1 : 0,
          startedDate: unstarted ? '' : started,
          finishedDate: finished ? completed : '',
          addedAt: now,
          updatedAt: exportedAt,
        );
        result.add(
          AnimeEntry.fromJson(
            entry.toJson(),
            fromAnimePlanetExport: true,
            legacyDates: (
              started: date('started', written: true),
              finished: date('completed', written: true),
            ),
          ),
        );
      } catch (error) {
        throw FormatException(
          'Anime-Planet row ${i + 1}: ${error is FormatException ? error.message : "Invalid field."}',
        );
      }
    }
    return result;
  }

  static List<AnimeEntry> _mal(String text) {
    final XmlDocument document;
    try {
      document = XmlDocument.parse(text);
    } on XmlException {
      throw const FormatException(
        'This MyAnimeList export is damaged. Export it again and retry.',
      );
    }
    if (document.rootElement.name.local != 'myanimelist' ||
        document.findAllElements('manga').isNotEmpty) {
      throw const FormatException(
        'Choose a MyAnimeList anime export, not a manga list.',
      );
    }
    final rows = document.findAllElements('anime').toList();
    if (rows.length > maxEntries) {
      throw const FormatException('Too many anime titles.');
    }
    // Saved libraries refuse repeated ids, so a repeated title is refused
    // here, as for the other formats, rather than saved and then unreadable.
    final malIds = <int>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    var index = 0;
    return rows.map((row) {
      index++;
      try {
        return _malRow(row, malIds, now);
      } catch (error) {
        throw FormatException(
          'MyAnimeList row $index: ${error is FormatException ? error.message : "Invalid field."}',
        );
      }
    }).toList();
  }

  static AnimeEntry _malRow(XmlElement row, Set<int> malIds, int now) {
    String field(String name) => row.getElement(name)?.innerText.trim() ?? '';
    int? integer(String name) {
      final raw = field(name);
      if (raw.isEmpty || raw == '0') return null;
      final value = int.tryParse(raw);
      if (value == null || value < 0) throw FormatException('Invalid $name.');
      return value;
    }

    String date(String name) {
      final raw = field(name);
      if (raw.isEmpty || raw.startsWith('0000')) return '';
      return raw.endsWith('-00-00')
          ? raw.substring(0, 4)
          : raw.endsWith('-00')
          ? raw.substring(0, 7)
          : raw;
    }

    final format = switch (field('series_type').toLowerCase()) {
      'movie' || '3' => AnimeFormat.movie,
      'ova' || '2' => AnimeFormat.ova,
      'ona' || '5' => AnimeFormat.ona,
      'special' || '4' => AnimeFormat.special,
      _ => AnimeFormat.tv,
    };
    final status = switch (field('my_status').toLowerCase()) {
      'watching' || '1' => AnimeStatus.watching,
      'completed' || '2' => AnimeStatus.completed,
      'on-hold' || '3' => AnimeStatus.onHold,
      'dropped' || '4' => AnimeStatus.dropped,
      _ => AnimeStatus.planned,
    };
    final malId = integer('series_animedb_id');
    if (malId != null && !malIds.add(malId)) {
      throw FormatException(
        'This MyAnimeList export lists anime $malId more than once. Remove the extra copy and import again.',
      );
    }
    final total = integer('series_episodes');
    final watched = integer('my_watched_episodes') ?? 0;
    // MAL's export has no edit or export time, so a row is only as new as
    // its own dates (or my_last_updated, which some exporters add). Then
    // importing an old export again never undoes newer local changes.
    int? at(String date) {
      final parts = date.split('-').map(int.tryParse).toList();
      if (date.isEmpty || parts.contains(null)) return null;
      return DateTime(
        parts[0]!,
        parts.length > 1 ? parts[1]! : 1,
        parts.length > 2 ? parts[2]! : 1,
      ).millisecondsSinceEpoch;
    }

    final edited = (int.tryParse(field('my_last_updated')) ?? 0) * 1000;
    final dated = [
      at(date('my_start_date')),
      at(date('my_finish_date')),
    ].whereType<int>().fold(0, (a, b) => a > b ? a : b);
    final stamp = edited > 0 ? edited : dated;
    return AnimeEntry.fromJson(
      AnimeEntry(
        id: malId == null ? null : 'mal-$malId',
        malId: malId,
        title: field('series_title'),
        animeFormat: format,
        status: status,
        // Never past the series length, as for manga.
        currentEpisode: format == AnimeFormat.movie
            ? 0
            : total != null && watched > total
            ? total
            : watched,
        totalEpisodes: total,
        updatedAt: stamp > now ? now : stamp,
        rating: ((integer('my_score') ?? 0) / 2).clamp(0, 5).toDouble(),
        note: field('my_comments'),
        tags: field('my_tags')
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
        startedDate: date('my_start_date'),
        finishedDate: date('my_finish_date'),
        rewatches: integer('my_times_watched') ?? 0,
      ).toJson(),
      fromMalExport: true,
    );
  }

  static String csv(List<AnimeEntry> entries) {
    String cell(Object? raw) {
      var value = raw?.toString() ?? '';
      // Leading blanks too: some spreadsheets trim them, then run a formula.
      if (RegExp(r'^\s*[=+\-@\t\r]').hasMatch(value)) value = "'$value";
      return '"${value.replaceAll('"', '""')}"';
    }

    final rows = [
      [
        'title',
        'animeFormat',
        'status',
        'currentEpisode',
        'totalEpisodes',
        'watchedMinutes',
        'episodeMinutes',
        'studio',
        'year',
        'season',
        'rating',
        'rewatches',
        'tags',
        'note',
      ],
      ...entries.map(
        (e) => [
          e.title,
          e.animeFormat.name,
          e.status.name,
          e.currentEpisode,
          e.totalEpisodes,
          e.watchedMinutes,
          e.episodeMinutes,
          e.studio,
          e.year,
          e.season,
          e.rating,
          e.rewatches,
          e.tags.join(', '),
          e.note,
        ],
      ),
    ].map((row) => row.map(cell).join(',')).join('\r\n');
    // A byte-order mark so Excel reads non-Latin titles correctly.
    return '\uFEFF$rows';
  }
}

class _LimitedSink implements Sink<List<int>> {
  _LimitedSink(this.output, this.limit);
  final BytesBuilder output;
  final int limit;
  @override
  void add(List<int> data) {
    if (output.length + data.length > limit) {
      throw const FormatException('Decompressed anime backup exceeds 100 MB.');
    }
    output.add(data);
  }

  @override
  void close() {}
}
