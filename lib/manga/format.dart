import 'package:intl/intl.dart';

// Short, mono-friendly formatting. Everything here ends up set in
// PlexMono with tabular figures, so widths stay stable while numbers change.

/// 4182 -> "4,182". Used wherever a tally is shown as prose.
String groupDigits(int n) {
  final s = n.abs().toString();
  final out = StringBuffer(n < 0 ? '-' : '');
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) out.write(',');
    out.write(s[i]);
  }
  return out.toString();
}

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// "9 Mar 2025", or an em dash for no date.
String shortDate(int? ms) {
  if (ms == null || ms <= 0) return '—';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${d.day} ${_months[d.month - 1]} ${d.year}';
}

/// "1 day" / "12 days".
String dayCount(int n) => '${groupDigits(n)} ${n == 1 ? 'day' : 'days'}';

/// "1 title" / "12 titles" — the app says "titles", never "entries" or
/// "items", because that is the word on the shelf.
String titleCount(int n) => '${groupDigits(n)} ${n == 1 ? 'title' : 'titles'}';

String editedLabel(int timestamp) => timestamp <= 0
    ? 'Not recorded'
    : DateFormat('d MMM y, HH:mm')
          .format(DateTime.fromMillisecondsSinceEpoch(timestamp));
