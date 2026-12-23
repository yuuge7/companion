import 'package:uuid/uuid.dart';

enum AnimeFormat {
  tv('TV'),
  movie('Movie'),
  ova('OVA'),
  ona('ONA'),
  special('Special'),
  unknown('Unspecified');

  const AnimeFormat(this.label);
  final String label;
}

enum AnimeStatus {
  watching('Watching'),
  planned('Plan to watch'),
  completed('Completed'),
  onHold('On hold'),
  dropped('Dropped'),
  wontWatch("Won't watch");

  const AnimeStatus(this.label);
  final String label;
}

class AnimeEntry {
  AnimeEntry({
    String? id,
    required this.title,
    this.animeFormat = AnimeFormat.tv,
    this.status = AnimeStatus.planned,
    this.currentEpisode = 0,
    this.totalEpisodes,
    this.episodeMinutes,
    this.watchedMinutes = 0,
    this.studio = '',
    this.year,
    this.season = '',
    this.rating = 0,
    this.note = '',
    List<String> tags = const [],
    this.posterUrl = '',
    this.watchUrl = '',
    this.startedDate = '',
    this.finishedDate = '',
    this.rewatches = 0,
    this.malId,
    this.fromAnimePlanetExport = false,
    this.fromMalExport = false,
    this.legacyDates,
    int? addedAt,
    int? updatedAt,
    List<Map<String, dynamic>> history = const [],
  }) : tags = List.unmodifiable(tags),
       history = List.unmodifiable(
         history.map((event) => Map<String, dynamic>.unmodifiable(event)),
       ),
       id = id ?? const Uuid().v4(),
       addedAt = addedAt ?? DateTime.now().millisecondsSinceEpoch,
       updatedAt = updatedAt ?? DateTime.now().millisecondsSinceEpoch;

  final String id,
      title,
      studio,
      season,
      note,
      posterUrl,
      watchUrl,
      startedDate,
      finishedDate;
  final AnimeFormat animeFormat;
  final AnimeStatus status;
  final double rating;
  final int currentEpisode, watchedMinutes, rewatches, addedAt, updatedAt;
  final int? totalEpisodes, episodeMinutes, year, malId;
  final List<String> tags;

  /// Transient import information; never included in a saved backup.
  final bool fromAnimePlanetExport;

  /// Read from a MyAnimeList export, which holds only list fields. Not saved.
  final bool fromMalExport;

  /// The dates older versions saved for this AP row. Also never saved.
  final ({String started, String finished})? legacyDates;

  /// Only explicit progress actions get a date. Imported progress has no invented history.
  final List<Map<String, dynamic>> history;

  bool get isMovie => animeFormat == AnimeFormat.movie;
  int get position => isMovie ? watchedMinutes : currentEpisode;
  int? get total => isMovie ? episodeMinutes : totalEpisodes;
  String get unit => isMovie ? 'min' : 'ep';

  /// Completed with no progress or length known, as MyAnimeList exports
  /// movies: "0 / ?" would read as unwatched.
  bool get completedWithoutLength =>
      status == AnimeStatus.completed && total == null && position == 0;
  String get progressLabel => completedWithoutLength
      ? 'Completed'
      : '$position / ${total ?? "?"} $unit';
  double? get progress =>
      total == null ? null : (position / total!).clamp(0, 1);
  int? get minutesSpent => isMovie
      ? watchedMinutes
      : episodeMinutes == null
      ? null
      : currentEpisode * episodeMinutes!;
  String get identity =>
      '${title.trim().toLowerCase()}|${animeFormat.name}|${year ?? ""}';

  /// For many rows, build one [AnimeImportIndex] instead.
  AnimeEntry? importMatch(List<AnimeEntry> existing) =>
      AnimeImportIndex(existing).match(this);

  /// Whether merging should apply this entry to its match, [previous].
  bool importUpdates(AnimeEntry previous) {
    if (updatedAt > previous.updatedAt) return true;
    // Older versions stamped AP imports with the import time instead of the
    // export date. A copy they saved from this same row, never edited since,
    // can still get its missing length and corrected dates.
    return _isUntouchedImport(previous) &&
        previous.status == status &&
        previous.currentEpisode == currentEpisode &&
        previous.rating == rating &&
        previous.rewatches == rewatches &&
        previous.startedDate == legacyDates?.started &&
        previous.finishedDate == legacyDates?.finished &&
        (previous.startedDate != startedDate ||
            previous.finishedDate != finishedDate ||
            (previous.totalEpisodes == null && totalEpisodes != null));
  }

  /// Older versions gave an AP import one time for both; any edit moves
  /// [updatedAt].
  bool _isUntouchedImport(AnimeEntry previous) =>
      fromAnimePlanetExport &&
      previous.id == id &&
      previous.addedAt == previous.updatedAt;

  AnimeEntry importOver(AnimeEntry previous) {
    if (fromMalExport) return _malOver(previous);
    if (!fromAnimePlanetExport) {
      return AnimeEntry.fromJson(toJson()..['id'] = previous.id);
    }
    // Update only fields AP actually exports. Keep manually supplied metadata,
    // movie minutes and dated progress events when importing the list again.
    final json = previous.toJson()
      ..['status'] = status.name
      ..['rating'] = rating
      ..['rewatches'] = rewatches
      ..['updatedAt'] = updatedAt > previous.updatedAt
          ? updatedAt
          : previous.updatedAt;
    // A missing date keeps the saved one, unless an older version took that
    // date from this same row and it is now known to be stale.
    final untouched = _isUntouchedImport(previous);
    if (startedDate.isNotEmpty ||
        (untouched && previous.startedDate == legacyDates?.started)) {
      json['startedDate'] = startedDate;
    }
    if (finishedDate.isNotEmpty ||
        (untouched && previous.finishedDate == legacyDates?.finished)) {
      json['finishedDate'] = finishedDate;
    }
    if (!previous.isMovie) {
      json['currentEpisode'] = currentEpisode;
      if (previous.totalEpisodes == null ||
          currentEpisode > previous.totalEpisodes!) {
        json['totalEpisodes'] = totalEpisodes;
      }
    }
    return AnimeEntry.fromJson(json);
  }

  /// A MyAnimeList export carries only list fields and no edit time, so it
  /// updates those and keeps history, links, metadata and progress beyond
  /// what the export says.
  AnimeEntry _malOver(AnimeEntry previous) {
    final json = previous.toJson()
      ..['status'] = status.name
      ..['rewatches'] = rewatches > previous.rewatches
          ? rewatches
          : previous.rewatches
      ..['updatedAt'] = updatedAt > previous.updatedAt
          ? updatedAt
          : previous.updatedAt;
    if (rating > 0) json['rating'] = rating;
    if (note.isNotEmpty) json['note'] = note;
    if (tags.isNotEmpty) json['tags'] = tags;
    if (startedDate.isNotEmpty) json['startedDate'] = startedDate;
    if (finishedDate.isNotEmpty) json['finishedDate'] = finishedDate;
    if (malId != null) json['malId'] = malId;
    var current = previous.currentEpisode;
    if (!previous.isMovie && currentEpisode > current) current = currentEpisode;
    // The export's total wins unless it is shorter than what was watched.
    final total = totalEpisodes != null && totalEpisodes! >= current
        ? totalEpisodes
        : previous.totalEpisodes != null && previous.totalEpisodes! >= current
        ? previous.totalEpisodes
        : null;
    json['currentEpisode'] = current;
    json['totalEpisodes'] = total;
    return AnimeEntry.fromJson(json);
  }

  AnimeEntry withProgress(int value, {bool log = true}) {
    final next = value.clamp(0, total ?? 100000);
    final json = toJson();
    json[isMovie ? 'watchedMinutes' : 'currentEpisode'] = next;
    json['status'] = total != null && next == total
        ? 'completed'
        : next > 0 || status == AnimeStatus.completed
        ? 'watching'
        : status.name;
    json['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    // As with [withStatus], completing adds today as the finish date if
    // there is none, so the diary and year filters include it. Finishing a
    // rewatch records when it ended, as Anime-Planet's completed date does.
    if (json['status'] == 'completed' &&
        status != AnimeStatus.completed &&
        (finishedDate.isEmpty || rewatches > 0)) {
      json['finishedDate'] = DateTime.now().toIso8601String().substring(0, 10);
    }
    if (log && next != position) {
      json['history'] = [
        ...history,
        {
          'at': json['updatedAt'],
          'unit': isMovie ? 'minutes' : 'episodes',
          'from': position,
          'to': next,
        },
      ];
    }
    return AnimeEntry.fromJson(json);
  }

  /// Moves to another shelf. Completing a title adds today as its finish date
  /// if it has none, so the diary includes it. Existing dates never change.
  /// Unless [fillProgress] is false, completing also logs the rest of a
  /// known length as watched.
  AnimeEntry withStatus(
    AnimeStatus next, {
    DateTime? now,
    bool fillProgress = true,
  }) {
    if (next == status) return this;
    final at = now ?? DateTime.now();
    final json = toJson()
      ..['status'] = next.name
      ..['updatedAt'] = at.millisecondsSinceEpoch;
    if (next == AnimeStatus.completed && finishedDate.isEmpty) {
      json['finishedDate'] = at.toLocal().toIso8601String().substring(0, 10);
    }
    // A completed title was watched to the end, when the end is known.
    final end = total;
    if (fillProgress &&
        next == AnimeStatus.completed &&
        end != null &&
        end > position) {
      json[isMovie ? 'watchedMinutes' : 'currentEpisode'] = end;
      json['history'] = [
        ...history,
        {
          'at': json['updatedAt'],
          'unit': isMovie ? 'minutes' : 'episodes',
          'from': position,
          'to': end,
        },
      ];
    }
    return AnimeEntry.fromJson(json);
  }

  AnimeEntry rewatch() {
    final json = toJson()
      ..['status'] = 'watching'
      ..['currentEpisode'] = 0
      ..['watchedMinutes'] = 0
      ..['rewatches'] = rewatches + 1
      ..['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    return AnimeEntry.fromJson(json);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'animeFormat': animeFormat.name,
    'status': status.name,
    'currentEpisode': currentEpisode,
    'totalEpisodes': totalEpisodes,
    'episodeMinutes': episodeMinutes,
    'watchedMinutes': watchedMinutes,
    'studio': studio,
    'year': year,
    'season': season,
    'rating': rating,
    'note': note,
    'tags': tags,
    'posterUrl': posterUrl,
    'watchUrl': watchUrl,
    'startedDate': startedDate,
    'finishedDate': finishedDate,
    'rewatches': rewatches,
    'malId': malId,
    'addedAt': addedAt,
    'updatedAt': updatedAt,
    'history': history,
  };

  static final _datePattern = RegExp(r'^\d{4}(-\d{2}(-\d{2})?)?$');

  /// Whether [value] is empty or a real YYYY, YYYY-MM or YYYY-MM-DD date.
  static bool isValidDate(String value) {
    if (value.isEmpty) return true;
    if (!_datePattern.hasMatch(value)) return false;
    final parts = value.split('-').map(int.parse).toList();
    return parts[0] >= 1 &&
        (parts.length < 2 || (parts[1] >= 1 && parts[1] <= 12)) &&
        (parts.length < 3 ||
            (parts[2] >= 1 &&
                parts[2] <= DateTime(parts[0], parts[1] + 1, 0).day));
  }

  factory AnimeEntry.fromJson(
    Map<String, dynamic> json, {
    bool fromAnimePlanetExport = false,
    bool fromMalExport = false,
    ({String started, String finished})? legacyDates,
  }) {
    int? number(String key, {int min = 0, int max = 100000}) {
      final raw = json[key];
      if (raw == null) return null;
      final n = raw is int ? raw : int.tryParse('$raw');
      if (n == null || n < min || n > max) {
        throw FormatException('Invalid $key.');
      }
      return n;
    }

    String text(String key, [int limit = 10000]) {
      final value = json[key] ?? '';
      if (value is! String || value.length > limit) {
        throw FormatException('Invalid $key.');
      }
      return value;
    }

    // Imported links are only ever opened or fetched over the web, as the
    // editor requires; anything else is dropped rather than failing the file.
    String webUrl(String key) {
      final value = text(key, 4000).trim();
      final scheme = Uri.tryParse(value)?.scheme.toLowerCase();
      return scheme == 'http' || scheme == 'https' ? value : '';
    }

    final title = text('title', 1000).trim();
    if (title.isEmpty) throw const FormatException('Anime title is required.');
    final format = AnimeFormat.values.byName(text('animeFormat'));
    final status = AnimeStatus.values.byName(text('status'));
    final current = number('currentEpisode') ?? 0;
    final total = number('totalEpisodes', min: 1);
    final minutes = number('episodeMinutes', min: 1);
    final watched = number('watchedMinutes') ?? 0;
    final rawRating = json['rating'] ?? 0;
    final rating = rawRating is num
        ? rawRating.toDouble()
        : double.tryParse('$rawRating');
    if (rating == null || !rating.isFinite || rating < 0 || rating > 5) {
      throw const FormatException('Invalid rating.');
    }
    if ((total != null && current > total) ||
        (format == AnimeFormat.movie && minutes != null && watched > minutes)) {
      throw const FormatException('Progress exceeds the total.');
    }
    List<String> tags() {
      final value = json['tags'] ?? <String>[];
      if (value is! List ||
          value.length > 100 ||
          value.any((e) => e is! String)) {
        throw const FormatException('Invalid tags.');
      }
      return List<String>.from(value);
    }

    final history = json['history'] ?? [];
    if (history is! List || history.length > 50000) {
      throw const FormatException('Invalid history.');
    }
    final events = history.map((e) {
      if (e is! Map ||
          e['at'] is! int ||
          e['at'] < 0 ||
          e['at'] > 8640000000000000 ||
          !['episodes', 'minutes'].contains(e['unit']) ||
          e['from'] is! int ||
          e['to'] is! int ||
          e['from'] < 0 ||
          e['to'] < 0 ||
          e['from'] > 100000 ||
          e['to'] > 100000) {
        throw const FormatException('Invalid progress event.');
      }
      return Map<String, dynamic>.from(e);
    }).toList();
    String date(String key) {
      final value = text(key, 10);
      if (value.isNotEmpty && !_datePattern.hasMatch(value)) {
        throw FormatException('Invalid $key. Use YYYY, YYYY-MM or YYYY-MM-DD.');
      }
      if (!isValidDate(value)) throw FormatException('Invalid $key.');
      return value;
    }

    return AnimeEntry(
      id: text('id', 200).isEmpty ? null : text('id', 200),
      title: title,
      animeFormat: format,
      status: status,
      currentEpisode: current,
      totalEpisodes: total,
      episodeMinutes: minutes,
      watchedMinutes: watched,
      studio: text('studio', 1000),
      year: number('year', min: 1, max: 9999),
      season: text('season', 100),
      rating: rating,
      note: text('note'),
      tags: tags(),
      posterUrl: webUrl('posterUrl'),
      watchUrl: webUrl('watchUrl'),
      startedDate: date('startedDate'),
      finishedDate: date('finishedDate'),
      rewatches: number('rewatches', max: 10000) ?? 0,
      malId: number('malId', min: 1, max: 2000000000),
      addedAt: number('addedAt', max: 8640000000000000),
      updatedAt: number('updatedAt', max: 8640000000000000),
      history: events,
      fromAnimePlanetExport: fromAnimePlanetExport,
      fromMalExport: fromMalExport,
      legacyDates: legacyDates,
    );
  }
}

/// Finds [AnimeEntry.importMatch] matches for many incoming rows without
/// scanning the whole library for each one. [entries] may change as rows are
/// merged: use [add] and [replace].
class AnimeImportIndex {
  AnimeImportIndex(Iterable<AnimeEntry> entries) {
    entries.forEach(add);
  }
  final entries = <AnimeEntry>[];
  // Positions in [entries], in order, so the first match is the same one.
  final _byId = <String, List<int>>{};
  final _byMalId = <String, List<int>>{};
  final _byIdentity = <String, List<int>>{};
  final _byTitle = <String, List<int>>{};

  static String _title(AnimeEntry entry) => entry.title.trim().toLowerCase();

  /// The position of [entry]'s match in [entries], or -1.
  int matchIndex(AnimeEntry entry) {
    final exact = _byId[entry.id];
    if (exact != null) return exact.first;
    // A title merged from an earlier MyAnimeList import keeps its own id.
    final sameMal = entry.malId == null ? null : _byMalId['${entry.malId}'];
    if (sameMal != null) return sameMal.first;
    final sameIdentity = _byIdentity[entry.identity];
    if (sameIdentity != null) return sameIdentity.first;
    final sameTitle = _byTitle[_title(entry)];
    if (sameTitle == null) return -1;
    if (entry.fromMalExport) {
      // MAL lacks the year. Only match an unambiguous title of this format
      // that is not a different MAL anime.
      final candidates = sameTitle.where((i) {
        final e = entries[i];
        return e.malId == null &&
            (e.animeFormat == entry.animeFormat ||
                e.animeFormat == AnimeFormat.unknown);
      }).toList();
      return candidates.length == 1 ? candidates.single : -1;
    }
    if (!entry.fromAnimePlanetExport) return -1;
    // AP lacks format/year. Only match an existing title when it is unambiguous.
    return sameTitle.length == 1 ? sameTitle.single : -1;
  }

  AnimeEntry? match(AnimeEntry entry) {
    final index = matchIndex(entry);
    return index < 0 ? null : entries[index];
  }

  void add(AnimeEntry entry) {
    entries.add(entry);
    _link(entries.length - 1, entry);
  }

  void replace(int index, AnimeEntry entry) {
    _unlink(index, entries[index]);
    entries[index] = entry;
    _link(index, entry);
  }

  Iterable<(Map<String, List<int>>, String)> _keys(AnimeEntry entry) => [
    (_byId, entry.id),
    if (entry.malId != null) (_byMalId, '${entry.malId}'),
    (_byIdentity, entry.identity),
    (_byTitle, _title(entry)),
  ];

  void _link(int index, AnimeEntry entry) {
    for (final (map, key) in _keys(entry)) {
      final positions = map.putIfAbsent(key, () => []);
      var at = positions.length;
      while (at > 0 && positions[at - 1] > index) {
        at--;
      }
      positions.insert(at, index);
    }
  }

  void _unlink(int index, AnimeEntry entry) {
    for (final (map, key) in _keys(entry)) {
      final positions = map[key]!..remove(index);
      if (positions.isEmpty) map.remove(key);
    }
  }
}
