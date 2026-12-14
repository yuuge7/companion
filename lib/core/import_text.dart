import 'dart:convert';
import 'dart:typed_data';

import 'package:html/parser.dart' as html;

/// A timestamp with an explicit offset ("2023-11-03 04:01:07+00") in local
/// time. Returns null for dates without an offset and partial or invalid
/// dates. With [midnightIsDay], an exact midnight stands for a calendar day
/// rather than a moment, so it is null too.
DateTime? readZonedTimestamp(Object? raw, {bool midnightIsDay = true}) {
  if (raw is! String) return null;
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}:\d{2})(?::(\d{2})(?:\.\d+)?)?(?:Z|[+-]\d{2}(?::?\d{2})?)$',
  ).firstMatch(raw.trim());
  if (match == null) return null;
  final [year, month, day] = [
    for (var i = 1; i <= 3; i++) int.parse(match[i]!),
  ];
  final calendar = DateTime.utc(year, month, day);
  if (year == 0 || calendar.month != month || calendar.day != day) return null;
  if (midnightIsDay && match[4] == '00:00' && (match[5] ?? '00') == '00') {
    return null;
  }
  return DateTime.tryParse(raw.trim())?.toLocal();
}

/// When an Anime-Planet export was made, or now if it does not say. Progress
/// changed in the app after this moment is newer than the file.
int animePlanetExportedAt(Map document) {
  final now = DateTime.now().millisecondsSinceEpoch;
  final export = document['export'];
  final at = export is Map
      ? readZonedTimestamp(
          export['date'],
          midnightIsDay: false,
        )?.millisecondsSinceEpoch
      : null;
  return at == null || at > now ? now : at;
}

bool _isXml(String text) => RegExp(
  r'^<(?:\?xml|myanimelist\b)',
  caseSensitive: false,
).hasMatch(text.replaceFirst(RegExp(r'^(?:\s|<!--[\s\S]*?-->)*'), ''));

/// UTF-8 text, or Latin-1 for older exports and pages saved on Windows,
/// without a byte order mark.
String decodeImportBytes(List<int> bytes) {
  String decoded;
  try {
    decoded = utf8.decode(bytes);
  } on FormatException {
    decoded = latin1.decode(bytes);
  }
  return decoded.replaceFirst('\uFEFF', '');
}

/// Reads data only. HTML exports are never executed or loaded in a web view.
String readImportText(Uint8List bytes) {
  final text = decodeImportBytes(bytes).trim();
  // MyAnimeList exports are XML. Any other markup is an HTML export or page,
  // which may start with any element (<div>, <table>, <meta>) or a comment.
  if (!text.startsWith('<') || _isXml(text)) return text;
  final document = html.parse(text);
  for (final candidate in [
    ...document
        .querySelectorAll(
          'script[type="application/json"], pre, code, textarea',
        )
        .map((e) => e.text),
    document.body?.text ?? '',
  ]) {
    try {
      final decoded = jsonDecode(candidate.trim());
      if (decoded is Map &&
          decoded['entries'] is List &&
          decoded['app'] == null) {
        return jsonEncode(decoded);
      }
    } on FormatException {
      /* Try another data container. */
    }
  }
  const columns = {
    'name': 'name',
    'title': 'name',
    'anime': 'name',
    'manga': 'name',
    'status': 'status',
    'rating': 'rating',
    'score': 'rating',
    'started': 'started',
    'start date': 'started',
    'completed': 'completed',
    'finished': 'completed',
    'finish date': 'completed',
    'episodes': 'eps',
    'eps': 'eps',
    'episodes watched': 'eps',
    'chapters': 'ch',
    'ch': 'ch',
    'chapters read': 'ch',
    'volumes': 'vol',
    'vol': 'vol',
    'volumes read': 'vol',
    'times': 'times',
    'times watched': 'times',
    'times read': 'times',
  };
  var incomplete = false;
  for (final table in document.querySelectorAll('table')) {
    List<String?>? headers;
    final entries = <Map<String, dynamic>>[];
    for (final row in table.querySelectorAll('tr')) {
      final cells = row.children
          .where((e) => e.localName == 'th' || e.localName == 'td')
          .toList();
      if (headers == null) {
        final names = cells
            .map(
              (e) =>
                  columns[e.text.trim().toLowerCase().replaceAll(
                    RegExp(r'\s+'),
                    ' ',
                  )],
            )
            .toList();
        if (names.contains('name') &&
            names.contains('status') &&
            (names.contains('eps') || names.contains('ch'))) {
          headers = names;
        }
        continue;
      }
      if (cells.isEmpty || cells.every((e) => e.text.trim().isEmpty)) continue;
      if (cells.length != headers.length) {
        // Notes, footers and summary rows span columns; they are not titles.
        incomplete = true;
        continue;
      }
      entries.add({
        for (var i = 0; i < headers.length; i++)
          if (headers[i] != null) headers[i]!: cells[i].text.trim(),
      });
    }
    if (headers != null && entries.isNotEmpty) {
      return jsonEncode({'entries': entries});
    }
  }
  if (incomplete) {
    throw const FormatException(
      'An export table has incomplete rows. Choose the JSON export instead.',
    );
  }
  throw const FormatException(
    'No Anime-Planet list data found in this HTML file. Choose your exported JSON file instead.',
  );
}
