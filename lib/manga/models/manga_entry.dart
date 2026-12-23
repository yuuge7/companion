import '../../core/physical_collection.dart';

import 'dart:math';

import 'package:flutter/foundation.dart';

/// Which shelf a title sits on.
enum ShelfStatus {
  reading('reading', 'Reading', 'READING'),
  onHold('on-hold', 'On hold', 'ON HOLD'),
  planned('planned', 'Plan to read', 'PLANNED'),
  read('read', 'Read', 'READ'),
  dropped('dropped', 'Dropped', 'DROPPED');

  /// Value written to backups. Never change these: old files depend on them.
  final String json;

  /// Name in menus and prose.
  final String label;

  /// Name on the status rail.
  final String rail;

  const ShelfStatus(this.json, this.label, this.rail);

  /// Unknown values (from a newer or foreign file) land on reading.
  static ShelfStatus fromJson(Object? value) {
    for (final s in values) {
      if (s.json == value) return s;
    }
    return reading;
  }

  /// Statuses where the chapter stepper means "I read another one".
  bool get tracksProgress => this != read;
}

/// One change to the chapter you are on: from [from] to [to] at [at].
/// Signed, so stepping back cancels a step forward in the totals.
@immutable
class ReadEvent {
  final int at; // epoch ms
  final int from;
  final int to;

  const ReadEvent({required this.at, required this.from, required this.to});

  int get delta => to - from;

  List<int> toJson() => [at, from, to];

  static ReadEvent? fromJson(Object? v) {
    if (v is! List || v.length < 3) return null;
    final [at, from, to, ...] = v;
    if (at is! num || from is! num || to is! num) return null;
    if (!at.isFinite || !from.isFinite || !to.isFinite) return null;
    // Outside DateTime's range, an event would crash every date view.
    if (at.abs() > MangaEntry.maxTime) return null;
    return ReadEvent(
      at: at.toInt(),
      from: from.clamp(0, MangaEntry.maxCount).toInt(),
      to: to.clamp(0, MangaEntry.maxCount).toInt(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ReadEvent &&
      other.at == at &&
      other.from == from &&
      other.to == to;

  @override
  int get hashCode => Object.hash(at, from, to);
}

/// Sentinel so [MangaEntry.copyWith] can tell "leave alone" from "set null".
const Object _keep = Object();

/// One tracked manga. Immutable: every change makes a new copy.
@immutable
class MangaEntry {
  final String id;
  final String title;
  final String coverUrl;
  final String readUrl;
  final int currentChapter;
  final int? totalChapters;

  /// Volumes read, for titles followed by volume. Separate from the volumes
  /// owned in [collection].
  final int currentVolume;
  final int? totalVolumes;

  /// Whether progress is followed in volumes. Saved rather than worked out
  /// from the numbers, so stepping back to 0 never switches the unit.
  final bool countsVolumes;
  final ShelfStatus status;
  final num rating; // 0..5 in half stars
  /// Times the title was started over after finishing it.
  final int rereads;
  final int addedAt; // epoch ms
  final int lastUpdated; // epoch ms
  final int? startedAt; // epoch ms
  final int? finishedAt; // epoch ms
  final List<ReadEvent> history;
  final PhysicalCollection collection;

  MangaEntry({
    required this.id,
    required this.title,
    this.coverUrl = '',
    this.collection = const PhysicalCollection(),
    this.readUrl = '',
    this.currentChapter = 0,
    this.totalChapters,
    this.currentVolume = 0,
    this.totalVolumes,
    this.countsVolumes = false,
    this.status = ShelfStatus.reading,
    this.rating = 0,
    this.rereads = 0,
    required this.addedAt,
    required this.lastUpdated,
    this.startedAt,
    this.finishedAt,
    List<ReadEvent> history = const [],
  }) : history = List.unmodifiable(history);

  int get position => countsVolumes ? currentVolume : currentChapter;
  int? get total => countsVolumes ? totalVolumes : totalChapters;
  String get unit => countsVolumes ? 'volumes' : 'chapters';
  String get shortUnit => countsVolumes ? 'vol' : 'ch';

  bool get isDone => total != null && total! > 0 && position >= total!;

  double get progress =>
      (total == null || total! <= 0) ? 0 : (position / total!).clamp(0.0, 1.0);

  MangaEntry copyWith({
    String? id,
    String? title,
    String? coverUrl,
    PhysicalCollection? collection,
    String? readUrl,
    int? currentChapter,
    Object? totalChapters = _keep,
    int? currentVolume,
    Object? totalVolumes = _keep,
    bool? countsVolumes,
    ShelfStatus? status,
    num? rating,
    int? rereads,
    int? addedAt,
    int? lastUpdated,
    Object? startedAt = _keep,
    Object? finishedAt = _keep,
    List<ReadEvent>? history,
  }) {
    return MangaEntry(
      id: id ?? this.id,
      title: title ?? this.title,
      coverUrl: coverUrl ?? this.coverUrl,
      collection: collection ?? this.collection,
      readUrl: readUrl ?? this.readUrl,
      currentChapter: currentChapter ?? this.currentChapter,
      totalChapters: identical(totalChapters, _keep)
          ? this.totalChapters
          : totalChapters as int?,
      currentVolume: currentVolume ?? this.currentVolume,
      totalVolumes: identical(totalVolumes, _keep)
          ? this.totalVolumes
          : totalVolumes as int?,
      countsVolumes: countsVolumes ?? this.countsVolumes,
      status: status ?? this.status,
      rating: rating ?? this.rating,
      rereads: rereads ?? this.rereads,
      addedAt: addedAt ?? this.addedAt,
      lastUpdated: lastUpdated ?? this.lastUpdated,
      startedAt: identical(startedAt, _keep)
          ? this.startedAt
          : startedAt as int?,
      finishedAt: identical(finishedAt, _keep)
          ? this.finishedAt
          : finishedAt as int?,
      history: history ?? this.history,
    );
  }

  /// Moves to chapter [to] and logs it. Steps close together on the same
  /// day fold into one event, so a binge of twenty chapters is one entry.
  MangaEntry recordProgress(int to, {required int now}) {
    if (to == currentChapter) return this;
    return copyWith(
      currentChapter: to,
      lastUpdated: now,
      startedAt: startedAt ?? (to > currentChapter ? now : null),
      history: appendEvent(
        history,
        ReadEvent(at: now, from: currentChapter, to: to),
      ),
    );
  }

  /// Moves to volume [to]. History counts chapters, so this is not logged.
  MangaEntry recordVolume(int to, {required int now}) => to == currentVolume
      ? this
      : copyWith(
          currentVolume: to,
          lastUpdated: now,
          startedAt: startedAt ?? (to > currentVolume ? now : null),
        );

  /// Puts the title on another shelf, stamping start and finish dates.
  MangaEntry moveTo(ShelfStatus next, {required int now}) {
    if (next == status) return this;
    return copyWith(
      status: next,
      lastUpdated: now,
      startedAt: startedAt ?? (next == ShelfStatus.reading ? now : null),
      finishedAt: next == ShelfStatus.read ? now : finishedAt,
    );
  }

  /// Starts a finished title over from the beginning.
  MangaEntry startReread({required int now}) => copyWith(
    status: ShelfStatus.reading,
    currentChapter: 0,
    currentVolume: 0,
    rereads: rereads + 1,
    lastUpdated: now,
  );

  static const _foldWindow = 30 * 60 * 1000;

  /// Appends [e], folding it into the last event when it continues it
  /// within half an hour on the same day. Drops the result if the two
  /// cancel out.
  static List<ReadEvent> appendEvent(List<ReadEvent> history, ReadEvent e) {
    if (history.isNotEmpty) {
      final last = history.last;
      if (last.to == e.from &&
          e.at - last.at < _foldWindow &&
          _sameDay(last.at, e.at)) {
        final merged = ReadEvent(at: e.at, from: last.from, to: e.to);
        return [
          ...history.take(history.length - 1),
          if (merged.from != merged.to) merged,
        ];
      }
    }
    return [...history, e];
  }

  static bool _sameDay(int a, int b) {
    final x = DateTime.fromMillisecondsSinceEpoch(a);
    final y = DateTime.fromMillisecondsSinceEpoch(b);
    return x.year == y.year && x.month == y.month && x.day == y.day;
  }

  /// Loose key for spotting the same title written two ways:
  /// "Kaguya-sama: Love Is War" and "kaguya sama love is war" match.
  static String titleKey(String title) {
    final lower = title.trim().toLowerCase();
    final key = lower.replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
    // A title made only of punctuation would otherwise match every other.
    return key.isEmpty ? lower : key;
  }

  /// Same scheme the site uses: base36 timestamp + random tail.
  static String newId() {
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    const chars = '0123456789abcdefghijklmnopqrstuvwxyz';
    final rnd = Random();
    final tail = List.generate(
      10,
      (_) => chars[rnd.nextInt(chars.length)],
    ).join();
    return '$ts$tail';
  }

  factory MangaEntry.blank() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return MangaEntry(id: newId(), title: '', addedAt: now, lastUpdated: now);
  }

  /// Gives later entries that reuse an id one of their own. The same list
  /// always gets the same ids, so reloading it changes nothing.
  static List<MangaEntry> withUniqueIds(List<MangaEntry> entries) {
    final taken = entries.map((e) => e.id).toSet();
    if (taken.length == entries.length) return entries;
    String free(String id) {
      var n = 2;
      while (!taken.add('$id-$n')) {
        n++;
      }
      return '$id-$n';
    }

    final seen = <String>{};
    return [
      for (final e in entries) seen.add(e.id) ? e : e.copyWith(id: free(e.id)),
    ];
  }

  static int? _asIntOrNull(Object? v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is double) return v.isFinite ? v.round() : null;
    if (v is String) return int.tryParse(v);
    return null;
  }

  /// The furthest epoch milliseconds a [DateTime] can hold.
  static const maxTime = 8640000000000000;

  /// The editor's own limit for chapter and volume counts.
  static const maxCount = 100000;

  static int? _timeOrNull(Object? v) => switch (_asIntOrNull(v)) {
    final t? when t.abs() <= maxTime => t,
    _ => null,
  };

  static int? _countOrNull(Object? v) =>
      _asIntOrNull(v)?.clamp(0, maxCount).toInt();

  /// Nearest half star. Whole stars stay integers, as in older backups.
  static num halfStars(Object? v) {
    final value = v is num ? v : num.tryParse('$v');
    if (value == null || !value.isFinite) return 0;
    // Clamped first: doubling a huge finite rating overflows to infinity.
    final halves = (value.clamp(0, 5) * 2).round();
    return halves.isEven ? halves ~/ 2 : halves / 2;
  }

  /// Tolerant parse: site data may carry chapter counts as strings and
  /// omit rating/timestamps on old entries.
  factory MangaEntry.fromJson(Map<String, dynamic> json) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = json['id'];
    final rawHistory = json['history'];
    return MangaEntry(
      collection: PhysicalCollection.fromJson(json['collection']),
      id: id is String && id.isNotEmpty ? id : newId(),
      title: json['title'] as String? ?? '',
      coverUrl: json['coverUrl'] as String? ?? '',
      readUrl: json['readUrl'] as String? ?? '',
      currentChapter: _countOrNull(json['currentChapter']) ?? 0,
      totalChapters: _countOrNull(json['totalChapters']),
      currentVolume: _countOrNull(json['currentVolume']) ?? 0,
      totalVolumes: switch (_countOrNull(json['totalVolumes'])) {
        final total? when total > 0 => total,
        _ => null,
      },
      countsVolumes: json['countsVolumes'] == true,
      status: ShelfStatus.fromJson(json['status']),
      rating: halfStars(json['rating']),
      rereads: _countOrNull(json['rereads']) ?? 0,
      addedAt: _timeOrNull(json['addedAt']) ?? now,
      lastUpdated: _timeOrNull(json['lastUpdated']) ?? now,
      startedAt: _timeOrNull(json['startedAt']),
      finishedAt: _timeOrNull(json['finishedAt']),
      history: rawHistory is List
          ? rawHistory.map(ReadEvent.fromJson).nonNulls.toList()
          : const [],
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'coverUrl': coverUrl,
    'collection': collection.toJson(),
    'readUrl': readUrl,
    'currentChapter': currentChapter,
    'totalChapters': totalChapters,
    if (currentVolume > 0) 'currentVolume': currentVolume,
    if (totalVolumes != null) 'totalVolumes': totalVolumes,
    if (countsVolumes) 'countsVolumes': true,
    'status': status.json,
    'rating': rating,
    'rereads': rereads,
    'addedAt': addedAt,
    'lastUpdated': lastUpdated,
    'startedAt': startedAt,
    'finishedAt': finishedAt,
    if (history.isNotEmpty) 'history': [for (final e in history) e.toJson()],
  };
}
