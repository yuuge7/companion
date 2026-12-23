import 'package:flutter/material.dart';

import '../core/backup_type.dart';
import '../core/library.dart';
import '../core/file_export.dart';
import 'app_state.dart';
import 'csv_export.dart';
import 'format.dart';
import 'import_flow.dart';
import 'models/manga_entry.dart';
import 'screens/edit_sheet.dart';
import 'screens/stats_sheet.dart';

class MangaLibraryController extends LibraryController {
  MangaLibraryController(this.state) : super(state);
  final AppState state;
  int _minimumRating = 0;
  @override
  CompanionMode get mode => CompanionMode.manga;
  @override
  String get singular => 'manga';
  @override
  IconData get icon => Icons.auto_stories_outlined;
  @override
  int get totalCount => state.entries.length;
  @override
  bool get locked => state.loadFailed;
  @override
  String? get error => state.loadFailed
      ? 'Your manga library could not be read. Import a backup to recover it.'
      : null;
  @override
  bool get hasFilters => _minimumRating > 0;
  @override
  List<LibraryChoice> get shelves => [
    for (final status in ShelfStatus.values)
      LibraryChoice(status.json, status.label),
  ];
  @override
  List<LibraryChoice> get sorts => const [
    LibraryChoice('recent', 'Recent'),
    LibraryChoice('title', 'Title'),
    LibraryChoice('progress', 'Progress'),
    LibraryChoice('rating', 'Rating'),
    LibraryChoice('added', 'Date added'),
    LibraryChoice('last', 'Last read'),
  ];
  @override
  int count(String shelf) =>
      shelf == 'all' ? totalCount : state.countFor(ShelfStatus.fromJson(shelf));
  Future<void> _edit(BuildContext context, [MangaEntry? entry]) async {
    final updated = await showEditSheet(
      context,
      state: state,
      initial: entry,
      fullPage: true,
    );
    if (updated != null) {
      if (entry == null) {
        await state.add(updated);
      } else {
        try {
          await state.update(updated);
        } on StateError catch (error) {
          throw LibraryActionError(error.message);
        }
      }
    }
  }

  @override
  Future<void> add(BuildContext context) => _edit(context);
  @override
  Future<void> importExport(BuildContext context) => openLibraryPage(
    context,
    LibraryDataPage(
      controller: this,
      description: 'Manga JSON, MyAnimeList manga XML, Anime-Planet manga JSON/HTML and Mihon backups. JSON is the complete manga backup.',
      actions: [
        LibraryAction('import', 'Import backup', Icons.file_upload_outlined, (
          context,
        ) async {
          final outcome = await pickAndImport(context, state);
          if (outcome != null && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(outcome.message),
                action: SnackBarAction(
                  label: 'Undo',
                  onPressed: () => _undo(
                    context,
                    () => outcome.ids == null
                        ? state.replaceAll(outcome.before)
                        : state.restoreSome(outcome.before, outcome.ids!),
                  ),
                ),
              ),
            );
          }
        }),
        LibraryAction(
          'export',
          'Export backup',
          Icons.file_download_outlined,
          (context) => _export(context, false),
        ),
        LibraryAction(
          'csv',
          'Export CSV',
          Icons.table_view_outlined,
          (context) => _export(context, true),
        ),
      ],
    ),
  );
  Future<void> _export(BuildContext context, bool csv) async {
    final date = DateTime.now().toIso8601String().substring(0, 10);
    final saved = await saveTextFile(
      fileName: 'manga-companion-$date.${csv ? "csv" : "json"}',
      content: csv ? toCsv(state.entries) : state.exportJson(),
      mimeType: csv ? 'text/csv' : 'application/json',
    );
    if (saved != null && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Saved $saved')));
    }
  }

  @override
  Future<void> detailedStats(BuildContext context) =>
      showStatsSheet(context, state);
  @override
  List<LibraryMetric> get metrics => [
    LibraryMetric('Titles', '$totalCount'),
    LibraryMetric('Chapters read', '${state.totalChaptersRead}'),
    if (state.totalVolumesRead > 0)
      LibraryMetric('Volumes read', '${state.totalVolumesRead}'),
    LibraryMetric(
      'Average rating',
      state.averageRating == 0
          ? 'Unrated'
          : state.averageRating.toStringAsFixed(1),
    ),
    ...shelves.map((shelf) => LibraryMetric(shelf.label, '${count(shelf.id)}')),
  ];
  @override
  Future<void> filters(BuildContext context, LibraryDisplayQuery query) async {
    final value = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Minimum rating'),
        children: [
          for (var rating = 0; rating <= 5; rating++)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, rating),
              child: Text(rating == 0 ? 'Any rating' : '$rating stars or more'),
            ),
        ],
      ),
    );
    if (value != null) {
      _minimumRating = value;
      notifyListeners();
    }
  }

  @override
  void clearFilters() {
    _minimumRating = 0;
    notifyListeners();
  }

  @override
  Future<void> bulk(
    BuildContext context,
    Set<String> ids,
    String action,
  ) async {
    final before = state.snapshot();
    if (action == 'delete') {
      await state.removeMany(ids);
    } else {
      await state.setStatusMany(ids, ShelfStatus.fromJson(action));
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${ids.length} manga updated.'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () =>
                _undo(context, () => state.restoreSome(before, ids)),
          ),
        ),
      );
    }
  }

  /// Undo runs from a snack bar, where nothing else would see it fail.
  void _undo(BuildContext context, Future<void> Function() restore) {
    restore().catchError((Object _) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not undo. Free some space and try again.'),
          ),
        );
      }
    });
  }

  @override
  List<LibraryRowData> rows(LibraryDisplayQuery query) {
    final entries = state.entries
        .where(
          (entry) =>
              (query.shelf == 'all' || entry.status.json == query.shelf) &&
              (query.ignoreFilters || entry.rating >= _minimumRating) &&
              entry.title.toLowerCase().contains(
                query.search.trim().toLowerCase(),
              ),
        )
        .toList();
    int? lastRead(MangaEntry e) {
      final dates = [
        ...e.history.map((event) => event.at),
        e.finishedAt,
        e.startedAt,
      ].whereType<int>();
      return dates.isEmpty ? null : dates.reduce((a, b) => a > b ? a : b);
    }

    final ordered = orderLibrary<MangaEntry>(
      entries,
      (a, b) {
        final order = switch (query.sort) {
          'title' => 0,
          'progress' => b.progress.compareTo(a.progress),
          'rating' => b.rating.compareTo(a.rating),
          'added' => b.addedAt.compareTo(a.addedAt),
          'last' => (lastRead(b) ?? 0).compareTo(lastRead(a) ?? 0),
          _ => b.lastUpdated.compareTo(a.lastUpdated),
        };
        if (order != 0) return order;
        final title = a.title.toLowerCase().compareTo(b.title.toLowerCase());
        return title != 0 ? title : a.id.compareTo(b.id);
      },
      reversed: query.descending,
      missing: (entry) => switch (query.sort) {
        'progress' => entry.total == null || entry.total! <= 0,
        'rating' => entry.rating == 0,
        'last' => lastRead(entry) == null,
        _ => false,
      },
    );
    return ordered
        .map(
          (entry) => LibraryRowData(
            id: entry.id,
            title: entry.title,
            subtitle: entry.status.label,
            updatedLabel: 'Last edited: ${editedLabel(entry.lastUpdated)}',
            coverUrl: entry.coverUrl,
            progress: '${entry.position} / ${entry.total ?? "?"} ${entry.unit}',
            fraction: entry.total == null ? null : entry.progress,
            rating: entry.rating.toDouble(),
            edit: (context) => _edit(context, entry),
            details: (context) => showLibraryDetails(
              context,
              title: entry.title,
              values: [
                LibraryMetric('Shelf', entry.status.label),
                LibraryMetric('Last edited', editedLabel(entry.lastUpdated)),
                LibraryMetric(
                  'Chapters',
                  '${entry.currentChapter} / ${entry.totalChapters ?? "?"}',
                ),
                if (entry.currentVolume > 0 || entry.totalVolumes != null)
                  LibraryMetric(
                    'Volumes',
                    '${entry.currentVolume} / ${entry.totalVolumes ?? "?"}',
                  ),
                LibraryMetric('Rereads', '${entry.rereads}'),
                LibraryMetric('Started', shortDate(entry.startedAt)),
                LibraryMetric('Finished', shortDate(entry.finishedAt)),
              ],
              history: entry.history.reversed
                  .map(
                    (event) => LibraryMetric(
                      '${event.from} → ${event.to} chapters',
                      shortDate(event.at),
                    ),
                  )
                  .toList(),
            ),
            stepUnit: entry.shortUnit,
            stepName: entry.unit,
            decrease: entry.position > 0
                ? (_) async {
                    await state.bumpChapter(entry.id, -1);
                  }
                : null,
            increase: !entry.isDone
                ? (_) async {
                    await state.bumpChapter(entry.id, 1);
                  }
                : null,
            actions: [
              LibraryAction(
                'rating',
                'Rate title',
                Icons.star_border,
                (context) => showLibraryRating(
                  context,
                  entry.rating,
                  (rating) => state.setRating(entry.id, rating),
                  halfStars: true,
                ),
              ),
              // Starting over resets progress, so it is only offered for a
              // finished title, and can be taken back.
              if (entry.status == ShelfStatus.read || entry.isDone)
                LibraryAction('reread', 'Start reread', Icons.replay, (
                  context,
                ) async {
                  final before = await state.startReread(entry.id);
                  if (before != null && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Started rereading ${entry.title}.'),
                        action: SnackBarAction(
                          label: 'Undo',
                          onPressed: () =>
                              _undo(context, () => state.update(before)),
                        ),
                      ),
                    );
                  }
                }),
              if (entry.readUrl.isNotEmpty)
                LibraryAction('link', 'Open reading link', Icons.open_in_new, (
                  _,
                ) async {
                  if (!await openWebLink(entry.readUrl)) {
                    throw const LibraryActionError(
                      'Could not open this reading link. Check it in Edit title.',
                    );
                  }
                }),
              ...shelves.map(
                (shelf) => LibraryAction(
                  shelf.id,
                  'Move to ${shelf.label}',
                  Icons.drive_file_move_outline,
                  (_) async {
                    await state.setStatus(
                      entry.id,
                      ShelfStatus.fromJson(shelf.id),
                    );
                  },
                ),
              ),
              LibraryAction('delete', 'Delete title', Icons.delete_outline, (
                context,
              ) async {
                final removed = await state.remove(entry.id);
                if (removed != null && context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('${entry.title} deleted.'),
                      action: SnackBarAction(
                        label: 'Undo',
                        onPressed: () =>
                            _undo(context, () => state.restoreRemoved(removed)),
                      ),
                    ),
                  );
                }
              }),
            ],
          ),
        )
        .toList();
  }
}
