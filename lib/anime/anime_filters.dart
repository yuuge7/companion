import 'package:flutter/material.dart';

import '../core/library.dart';
import 'anime_entry.dart';

class AnimeFilter {
  AnimeFormat? format;
  String? tag, studio, season;
  int? year, finishedYear, rating;

  AnimeFilter copy() => AnimeFilter()
    ..format = format
    ..tag = tag
    ..studio = studio
    ..season = season
    ..year = year
    ..finishedYear = finishedYear
    ..rating = rating;

  void clear() {
    format = null;
    tag = null;
    studio = null;
    season = null;
    year = null;
    finishedYear = null;
    rating = null;
  }

  bool get active =>
      format != null ||
      tag != null ||
      studio != null ||
      season != null ||
      year != null ||
      finishedYear != null ||
      rating != null;

  /// [rating] 0 means unrated; otherwise the rounded rating in stars.
  bool matches(AnimeEntry e) =>
      (format == null || e.animeFormat == format) &&
      (tag == null || e.tags.contains(tag)) &&
      (studio == null || e.studio == studio) &&
      (season == null || e.season == season) &&
      (year == null || e.year == year) &&
      (finishedYear == null ||
          (e.finishedDate.isNotEmpty &&
              int.parse(e.finishedDate.substring(0, 4)) == finishedYear)) &&
      (rating == null || e.rating.round() == rating);
}

/// Returns the new filter, or null when cancelled.
Future<AnimeFilter?> showAnimeFilters(
  BuildContext context,
  AnimeFilter current,
  List<AnimeEntry> entries,
) => showModalBottomSheet<AnimeFilter>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _AnimeFilters(current: current, entries: entries),
);

class _AnimeFilters extends StatefulWidget {
  const _AnimeFilters({required this.current, required this.entries});
  final AnimeFilter current;
  final List<AnimeEntry> entries;
  @override
  State<_AnimeFilters> createState() => _AnimeFiltersState();
}

class _AnimeFiltersState extends State<_AnimeFilters> {
  late final AnimeFilter _draft = widget.current.copy();

  List<String> _distinct(Iterable<String> values) =>
      values.where((v) => v.isNotEmpty).toSet().toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));

  List<int> _years(Iterable<int?> values) =>
      values.whereType<int>().toSet().toList()..sort((a, b) => b - a);

  Widget _filter<T>(
    String label,
    T? value,
    List<T> values,
    String Function(T) name,
    ValueChanged<T?> change,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: DropdownButtonFormField<T>(
      key: ValueKey('anime-$label-$value'),
      isExpanded: true,
      initialValue: value,
      decoration: InputDecoration(labelText: label),
      items: [
        DropdownMenuItem<T>(value: null, child: const Text('All')),
        ...{...values, ?value}.map(
          (v) => DropdownMenuItem(
            value: v,
            child: Text(name(v), overflow: TextOverflow.ellipsis),
          ),
        ),
      ],
      onChanged: (v) => setState(() => change(v)),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    final count = entries.where(_draft.matches).length;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .9,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Filter anime',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cancel filters',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
                children: [
                  _filter<AnimeFormat>(
                    'Format',
                    _draft.format,
                    AnimeFormat.values,
                    (f) => f.label,
                    (f) => _draft.format = f,
                  ),
                  _filter<String>(
                    'Tag / genre',
                    _draft.tag,
                    _distinct(entries.expand((e) => e.tags)),
                    (s) => s,
                    (s) => _draft.tag = s,
                  ),
                  _filter<String>(
                    'Studio',
                    _draft.studio,
                    _distinct(entries.map((e) => e.studio)),
                    (s) => s,
                    (s) => _draft.studio = s,
                  ),
                  _filter<int>(
                    'Release year',
                    _draft.year,
                    _years(entries.map((e) => e.year)),
                    (y) => '$y',
                    (y) => _draft.year = y,
                  ),
                  _filter<String>(
                    'Release season',
                    _draft.season,
                    _distinct(entries.map((e) => e.season)),
                    (s) => s,
                    (s) => _draft.season = s,
                  ),
                  _filter<int>(
                    'Year finished',
                    _draft.finishedYear,
                    _years(
                      entries.map(
                        (e) => e.finishedDate.isEmpty
                            ? null
                            : int.parse(e.finishedDate.substring(0, 4)),
                      ),
                    ),
                    (y) => '$y',
                    (y) => _draft.finishedYear = y,
                  ),
                  _filter<int>(
                    'Rating (rounded)',
                    _draft.rating,
                    [0, 1, 2, 3, 4, 5],
                    (r) => r == 0 ? 'Unrated' : '$r stars',
                    (r) => _draft.rating = r,
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  TextButton(
                    onPressed: () => setState(_draft.clear),
                    child: const Text('Clear filters'),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('apply-anime-filters'),
                      onPressed: () => Navigator.pop(context, _draft),
                      child: Text('Show $count anime'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Epoch ms of the latest dated viewing, or null when none is known.
int? lastWatchedMs(AnimeEntry e) {
  final dates = [
    if (e.history.isNotEmpty) e.history.last['at'] as int,
    libraryDateMs(e.finishedDate),
    libraryDateMs(e.startedDate),
  ].whereType<int>();
  return dates.isEmpty ? null : dates.reduce((a, b) => a > b ? a : b);
}
