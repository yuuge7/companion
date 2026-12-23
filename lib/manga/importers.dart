import '../core/import_text.dart';

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math' show max, min;
import 'dart:typed_data';

import '../core/backup_type.dart';

import 'models/manga_entry.dart';
import 'storage.dart';

/// Which app a backup file came from.
enum BackupSource {
  mangaCompanion('Manga Companion'),
  myAnimeList('MyAnimeList'),
  animePlanet('Anime-Planet'),
  mihon('Mihon');

  final String label;
  const BackupSource(this.label);
}

class ParsedBackup {
  final BackupSource source;
  final List<MangaEntry> entries;

  /// Rows of the file that could not be read and were left out.
  final int skipped;
  const ParsedBackup(this.source, this.entries, {this.skipped = 0});
}

/// Reads any file the app understands: its own JSON backup, a MyAnimeList
/// XML export, an Anime-Planet JSON export, or a Mihon/Tachiyomi backup.
/// Any of them may be gzipped.
///
/// Returns null when the file is none of these. Throws a [FormatException]
/// when a gzipped file unpacks to more than 100 MB. Top-level so it can run
/// in a background isolate via `compute`.
ParsedBackup? parseBackupFile(Uint8List bytes) {
  var data = bytes;
  if (data.length > 2 && data[0] == 0x1f && data[1] == 0x8b) {
    // Streamed through a capped sink, so a small gzip bomb never gets to
    // allocate its whole output.
    final out = BytesBuilder();
    try {
      final decoder = gzip.decoder.startChunkedConversion(
        _LimitedSink(out, _maxUnpackedBytes),
      );
      decoder.add(data);
      decoder.close();
    } on _TooLarge {
      throw const FormatException(
        'Unpacked, that file is larger than the 100 MB manga import limit.',
      );
    } catch (_) {
      return null;
    }
    data = out.takeBytes();
  }

  // Sniffing by first character can misfire on binary data, so a text
  // parser that fails falls through to the next format instead of ending
  // the attempt.
  final text = _tryUtf8(data);
  if (text != null) {
    final head = text.replaceFirst('﻿', '').trimLeft();
    if (head.startsWith('[') || head.startsWith('{')) {
      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        return null;
      }
      // Says which section a recognised file from another library belongs
      // in, rather than that it cannot be read at all.
      requireBackupType(decoded, CompanionMode.manga);
      try {
        if (decoded is Map && decoded['app'] != null) return null;
        final rows = decoded is Map ? decoded['entries'] : null;
        if (rows is List && rows.any((e) => e is Map && e.containsKey('eps'))) {
          return null;
        }
      } catch (_) {
        return null;
      }
      final own = MangaStore.parseExportRows(text);
      if (own != null) {
        return ParsedBackup(
          BackupSource.mangaCompanion,
          own.entries,
          skipped: own.skipped,
        );
      }
      final ap = parseAnimePlanetJson(text);
      if (ap != null) return ParsedBackup(BackupSource.animePlanet, ap);
    }
    if (head.startsWith('<')) {
      if (RegExp(r'<anime(?:\s|>)').hasMatch(text) &&
          !text.contains('<manga>')) {
        return null;
      }
      final mal = parseMalXml(text);
      if (mal != null) return ParsedBackup(BackupSource.myAnimeList, mal);
    }
  }

  final mihon = _parseMihon(data);
  if (mihon != null) {
    return ParsedBackup(
      BackupSource.mihon,
      mihon.entries,
      skipped: mihon.skipped,
    );
  }
  return null;
}

/// Same limit as the file picker puts on what goes in.
const _maxUnpackedBytes = 100 * 1024 * 1024;

class _TooLarge implements Exception {
  const _TooLarge();
}

/// Collects decompressed bytes, giving up once there are more than [limit].
class _LimitedSink implements Sink<List<int>> {
  _LimitedSink(this.output, this.limit);
  final BytesBuilder output;
  final int limit;

  @override
  void add(List<int> data) {
    if (output.length + data.length > limit) throw const _TooLarge();
    output.add(data);
  }

  @override
  void close() {}
}

String? _tryUtf8(Uint8List data) {
  try {
    return readImportText(data);
  } catch (_) {
    return null;
  }
}

int _now() => DateTime.now().millisecondsSinceEpoch;

/// "2021-04-09" or "2021-04-09 13:00:00" to epoch ms. Unknown parts may be
/// written as zeros ("2021-00-00"), an unknown date as all zeros.
int? _parseDate(Object? raw) {
  if (raw is! String) return null;
  final zoned = readZonedTimestamp(raw);
  if (zoned != null) return zoned.millisecondsSinceEpoch;
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(raw.trim());
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  if (y == 0) return null;
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  final month = mo == 0 ? 1 : mo;
  final day = d == 0 ? 1 : d;
  final date = DateTime(y, month, day);
  // DateTime rolls 2021-02-30 over into March; a date that does not exist
  // is no date at all.
  if (date.year != y || date.month != month || date.day != day) return null;
  return date.millisecondsSinceEpoch;
}

int _toInt(Object? v) {
  final n = switch (v) {
    int() => v,
    // 1e400 reads as infinity, which cannot be rounded.
    double() => v.isFinite ? v.round() : 0,
    String() => int.tryParse(v.trim()) ?? 0,
    _ => 0,
  };
  return min(n, MangaEntry.maxCount);
}

// ------------------------------------------------------------ MyAnimeList

/// Parses MyAnimeList's list export (other sites export the same format).
/// Returns null if the text is not one; an empty list if it is one with no
/// manga in it, such as an anime export.
List<MangaEntry>? parseMalXml(String xml) {
  if (!xml.contains('<myanimelist')) return null;
  final now = _now();
  final out = <MangaEntry>[];
  final blocks = RegExp(r'<manga>(.*?)</manga>', dotAll: true).allMatches(xml);
  for (final m in blocks) {
    final block = m.group(1)!;
    final title = _xmlField(block, 'manga_title').trim();
    if (title.isEmpty) continue;

    final malId = _toInt(_xmlField(block, 'manga_mangadb_id'));
    final total = _toInt(_xmlField(block, 'manga_chapters'));
    final read = _toInt(_xmlField(block, 'my_read_chapters'));
    final score = _toInt(_xmlField(block, 'my_score'));
    final rereads = _toInt(_xmlField(block, 'my_times_read'));
    final status = _malStatus(_xmlField(block, 'my_status'));
    final started = _parseDate(_xmlField(block, 'my_start_date'));
    final finished = _parseDate(_xmlField(block, 'my_finish_date'));

    out.add(
      MangaEntry(
        id: MangaEntry.newId(),
        title: title,
        readUrl: malId > 0 ? 'https://myanimelist.net/manga/$malId' : '',
        // Never further than the series goes, when its length is known.
        currentChapter: read < 0
            ? 0
            : total > 0 && read > total
            ? total
            : read,
        totalChapters: total > 0 ? total : null,
        status: status,
        rating: (score / 2).round().clamp(0, 5),
        rereads: rereads < 0 ? 0 : rereads,
        addedAt: started ?? now,
        startedAt: started,
        finishedAt: status == ShelfStatus.read ? finished : null,
        // The export has no "last changed" or export time (some exporters
        // add my_last_updated). Otherwise a row is only as new as its own
        // dates, so importing an old export again never undoes newer edits.
        lastUpdated:
            _malUpdated(block, now) ??
            (_isClosed(status) && finished != null
                ? finished
                : [started, finished].whereType<int>().fold(0, max)),
      ),
    );
  }
  return out;
}

/// `my_last_updated` in seconds, as some exporters write it; never later
/// than [now].
int? _malUpdated(String block, int now) {
  final seconds = int.tryParse(_xmlField(block, 'my_last_updated').trim());
  if (seconds == null || seconds <= 0) return null;
  // Checked before multiplying, which could overflow.
  return seconds > now ~/ 1000 ? now : seconds * 1000;
}

/// MAL writes statuses as words, some third-party exports as numbers.
ShelfStatus _malStatus(String raw) {
  return switch (raw.trim().toLowerCase()) {
    'completed' || '2' => ShelfStatus.read,
    'on-hold' || 'on hold' || '3' => ShelfStatus.onHold,
    'dropped' || '4' => ShelfStatus.dropped,
    'plan to read' || '6' => ShelfStatus.planned,
    _ => ShelfStatus.reading,
  };
}

/// Finished or given up: the finish date is the last time it changed.
bool _isClosed(ShelfStatus s) =>
    s == ShelfStatus.read || s == ShelfStatus.dropped;

/// Text of `<name>…</name>` inside [block], with CDATA unwrapped and
/// entities decoded. Empty when missing.
String _xmlField(String block, String name) {
  final m = RegExp('<$name>(.*?)</$name>', dotAll: true).firstMatch(block);
  if (m == null) return '';
  final raw = m.group(1)!.trim();
  final cdata = RegExp(r'^<!\[CDATA\[(.*)\]\]>$', dotAll: true).firstMatch(raw);
  if (cdata != null) return cdata.group(1)!;
  return _decodeEntities(raw);
}

String _decodeEntities(String s) {
  return s.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#\d+|amp|lt|gt|quot|apos);'),
    (m) {
      final e = m.group(1)!;
      switch (e) {
        case 'amp':
          return '&';
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
      }
      final code = e.startsWith('#x')
          ? int.tryParse(e.substring(2), radix: 16)
          : int.tryParse(e.substring(1));
      if (code == null || code > 0x10FFFF) return m.group(0)!;
      return String.fromCharCode(code);
    },
  );
}

// ----------------------------------------------------------- Anime-Planet

/// Parses Anime-Planet's list export:
/// `{"user": {...}, "entries": [{"name", "status", "ch", "rating", ...}]}`.
/// Returns null if the text is not one; an empty list for an anime export.
List<MangaEntry>? parseAnimePlanetJson(String raw) {
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map<String, dynamic>) return null;
  final list = decoded['entries'];
  if (list is! List) return null;

  final now = _now();
  final exportedAt = animePlanetExportedAt(decoded);
  final out = <MangaEntry>[];
  for (final e in list.whereType<Map<String, dynamic>>()) {
    // Anime exports count episodes ("eps") instead of chapters.
    if (!e.containsKey('ch')) continue;
    final title = (e['name'] as Object?)?.toString().trim() ?? '';
    if (title.isEmpty) continue;

    final apStatus = ((e['status'] as Object?)?.toString() ?? '')
        .trim()
        .toLowerCase()
        .replaceAll('’', "'");
    // "Won't read" is a list of things the user chose to never start.
    if (apStatus == "won't read") continue;
    final status = switch (apStatus) {
      'read' => ShelfStatus.read,
      'dropped' => ShelfStatus.dropped,
      'stalled' => ShelfStatus.onHold,
      'want to read' => ShelfStatus.planned,
      _ => ShelfStatus.reading,
    };

    final ch = _toInt(e['ch']);
    final vol = _toInt(e['vol']);
    // "times" counts every read-through, so the first is not a re-read.
    final times = _toInt(e['times']);
    final started = _parseDate(e['started']);
    final completed = _parseDate(e['completed']);
    out.add(
      MangaEntry(
        id: MangaEntry.newId(),
        title: title,
        currentChapter: ch < 0 ? 0 : ch,
        // No series length in the export; for a finished title the chapters
        // or volumes read are the best guess. Most finished titles only
        // have volumes.
        totalChapters: status == ShelfStatus.read && ch > 0 ? ch : null,
        currentVolume: vol < 0 ? 0 : vol,
        totalVolumes: status == ShelfStatus.read && vol > 0 ? vol : null,
        countsVolumes: ch <= 0 && vol > 0,
        status: status,
        // Anime-Planet rates 0–5 in half stars.
        rating: MangaEntry.halfStars(e['rating']),
        rereads: times > 1 ? times - 1 : 0,
        addedAt: started ?? now,
        // Moving a title back to "want to read" leaves its old dates behind.
        startedAt: status == ShelfStatus.planned ? null : started,
        finishedAt: status == ShelfStatus.read ? completed : null,
        lastUpdated: _isClosed(status) && completed != null
            ? completed
            : exportedAt,
      ),
    );
  }
  return out;
}

// ------------------------------------------------------------------ Mihon

/// Parses a Mihon (or Tachiyomi fork) backup: protobuf, already un-gzipped.
/// Only titles in the library are taken. Returns null if [data] does not
/// look like a backup at all.
///
/// Field numbers follow Mihon's `Backup`, `BackupManga`, `BackupChapter`,
/// `BackupTracking` and `BackupHistory` models.
List<MangaEntry>? parseMihonBackup(Uint8List data) =>
    _parseMihon(data)?.entries;

({List<MangaEntry> entries, int skipped})? _parseMihon(Uint8List data) {
  try {
    final r = _Proto(data);
    final out = <MangaEntry>[];
    var sawManga = false;
    var skipped = 0;
    while (!r.done) {
      final (field, wire) = r.tag();
      if (field == 1 && wire == 2) {
        sawManga = true;
        final message = r.message();
        try {
          final entry = _mihonManga(message);
          if (entry != null) out.add(entry);
        } catch (_) {
          // One damaged title must not cost the rest of the library.
          skipped++;
        }
      } else {
        r.skip(wire);
      }
    }
    return sawManga ? (entries: out, skipped: skipped) : null;
  } catch (_) {
    return null;
  }
}

MangaEntry? _mihonManga(_Proto r) {
  var url = '';
  var title = '';
  var thumbnail = '';
  var publishStatus = 0;
  var dateAdded = 0;
  var modified = 0;
  var favorite = true;
  var lastRead = 0;
  // Highest chapter number marked read, highest seen at all, and a plain
  // count for sources that leave chapter numbers unset (-1).
  var maxRead = -1.0;
  var maxSeen = -1.0;
  var readCount = 0;
  var trackedRead = 0.0;
  var trackedTotal = 0;
  var trackingUrl = '';
  var started = 0;
  var finished = 0;

  while (!r.done) {
    final (field, wire) = r.tag();
    switch ((field, wire)) {
      case (2, 2):
        url = r.string();
      case (3, 2):
        title = r.string();
      case (8, 0):
        publishStatus = r.varint();
      case (9, 2):
        thumbnail = r.string();
      case (13, 0):
        dateAdded = r.varint();
      case (16, 2):
        final ch = _mihonChapter(r.message());
        if (ch.number > maxSeen) maxSeen = ch.number;
        if (ch.read) {
          readCount++;
          if (ch.number > maxRead) maxRead = ch.number;
        }
      case (18, 2):
        final t = _mihonTracking(r.message());
        if (t.lastRead > trackedRead) trackedRead = t.lastRead;
        if (t.total > trackedTotal) trackedTotal = t.total;
        if (trackingUrl.isEmpty && t.url.startsWith('http')) {
          trackingUrl = t.url;
        }
        if (t.started > 0 && (started == 0 || t.started < started)) {
          started = t.started;
        }
        if (t.finished > finished) finished = t.finished;
      case (100, 0):
        favorite = r.varint() != 0;
      case (104, 2):
        final at = _mihonHistory(r.message());
        if (at > lastRead) lastRead = at;
      // 106 is lastModifiedAt in older backups, 107 favoriteModifiedAt.
      case (106, 0) || (107, 0):
        final v = r.varint();
        if (v > modified) modified = v;
      default:
        r.skip(wire);
    }
  }

  title = title.trim();
  if (!favorite || title.isEmpty) return null;

  int whole(double v) =>
      v.isFinite ? v.floor().clamp(0, MangaEntry.maxCount).toInt() : 0;
  var current = min(
    maxRead >= 0 ? whole(maxRead) : readCount,
    MangaEntry.maxCount,
  );
  if (whole(trackedRead) > current) current = whole(trackedRead);

  // 2 = completed, 4 = publishing finished. Only then is the last chapter
  // the source lists also the last one there is.
  int? total;
  if (trackedTotal > 0) {
    total = min(trackedTotal, MangaEntry.maxCount);
  } else if ((publishStatus == 2 || publishStatus == 4) && maxSeen >= 1) {
    total = whole(maxSeen);
  }
  // Never further than the series goes, when its length is known.
  if (total != null && current > total) current = total;

  final added = _asMs(dateAdded) ?? _now();
  final done = total != null && current >= total;
  return MangaEntry(
    id: MangaEntry.newId(),
    title: title,
    coverUrl: thumbnail.startsWith('http') ? thumbnail : '',
    // Source links are usually relative to an extension's site, which the
    // backup does not name. A tracker page is the next best link.
    readUrl: url.startsWith('http') ? url : trackingUrl,
    currentChapter: current,
    totalChapters: total,
    status: done ? ShelfStatus.read : ShelfStatus.reading,
    addedAt: added,
    startedAt: _asMs(started),
    finishedAt: done ? _asMs(finished) : null,
    lastUpdated: lastRead > 0 && lastRead <= MangaEntry.maxTime
        ? lastRead
        : (_asMs(modified) ?? added),
  );
}

/// Mihon stores some times in seconds and some in ms; normalise to ms.
int? _asMs(int v) {
  if (v <= 0) return null;
  final ms = v < 100000000000 ? v * 1000 : v;
  return ms > MangaEntry.maxTime ? null : ms;
}

({double number, bool read}) _mihonChapter(_Proto r) {
  var number = -1.0;
  var read = false;
  while (!r.done) {
    final (field, wire) = r.tag();
    switch ((field, wire)) {
      case (4, 0):
        read = r.varint() != 0;
      case (9, 5):
        // Infinity or NaN would throw on floor() and lose the whole backup;
        // treat it as no number, like -1.
        final v = r.float32();
        if (v.isFinite) number = v;
      default:
        r.skip(wire);
    }
  }
  return (number: number, read: read);
}

({double lastRead, int total, String url, int started, int finished})
_mihonTracking(_Proto r) {
  var lastRead = 0.0;
  var total = 0;
  var url = '';
  var started = 0;
  var finished = 0;
  while (!r.done) {
    final (field, wire) = r.tag();
    switch ((field, wire)) {
      case (4, 2):
        url = r.string();
      case (6, 5):
        final v = r.float32();
        if (v.isFinite) lastRead = v;
      case (7, 0):
        total = r.varint();
      case (10, 0):
        started = r.varint();
      case (11, 0):
        finished = r.varint();
      default:
        r.skip(wire);
    }
  }
  return (
    lastRead: lastRead,
    total: total,
    url: url,
    started: started,
    finished: finished,
  );
}

int _mihonHistory(_Proto r) {
  var lastRead = 0;
  while (!r.done) {
    final (field, wire) = r.tag();
    if (field == 2 && wire == 0) {
      lastRead = r.varint();
    } else {
      r.skip(wire);
    }
  }
  return lastRead;
}

/// Minimal protobuf wire-format reader: just enough to walk a message and
/// pull out the fields above. Throws [FormatException] on malformed input.
class _Proto {
  final Uint8List _b;
  int _pos = 0;

  _Proto(this._b);

  bool get done => _pos >= _b.length;

  void _need(int n) {
    if (n < 0 || _pos + n > _b.length) {
      throw const FormatException('Truncated protobuf');
    }
  }

  int varint() {
    var result = 0;
    var shift = 0;
    while (true) {
      _need(1);
      final byte = _b[_pos++];
      result |= (byte & 0x7f) << shift;
      if (byte & 0x80 == 0) return result;
      shift += 7;
      if (shift > 63) throw const FormatException('Varint too long');
    }
  }

  /// Field number and wire type of the next field.
  (int, int) tag() {
    final t = varint();
    final field = t >> 3;
    if (field <= 0) throw const FormatException('Bad field number');
    return (field, t & 7);
  }

  Uint8List bytes() {
    final len = varint();
    _need(len);
    final out = Uint8List.sublistView(_b, _pos, _pos + len);
    _pos += len;
    return out;
  }

  _Proto message() => _Proto(bytes());

  String string() => utf8.decode(bytes(), allowMalformed: true);

  double float32() {
    _need(4);
    final v = ByteData.sublistView(
      _b,
      _pos,
      _pos + 4,
    ).getFloat32(0, Endian.little);
    _pos += 4;
    return v;
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        varint();
      case 1:
        _need(8);
        _pos += 8;
      case 2:
        final len = varint();
        _need(len);
        _pos += len;
      case 5:
        _need(4);
        _pos += 4;
      default:
        throw FormatException('Unsupported wire type $wire');
    }
  }
}
