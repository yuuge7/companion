import '../core/import_picker.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_state.dart';
import 'format.dart';
import 'importers.dart';
import 'models/manga_entry.dart';
import 'screens/import_preview.dart';

/// What an import changed, and how to take it back.
class ImportOutcome {
  final String message;
  final List<MangaEntry> before;

  /// Titles the import touched, or null when it replaced the whole shelf.
  final Set<String>? ids;
  const ImportOutcome(this.message, this.before, {this.ids});
}

/// Picks a file, shows the preview, and applies the user's choice.
///
/// Returns null when nothing changed (cancelled, or the file was unusable;
/// problems are reported with a snackbar here).
Future<ImportOutcome?> pickAndImport(
  BuildContext context,
  AppState state,
) async {
  void snack(String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  final picked = await pickLibraryImport();
  if (picked == null) return null;

  ParsedBackup? backup;
  try {
    if (await picked.length() > 100 * 1024 * 1024) {
      snack('Manga imports are limited to 100 MB.');
      return null;
    }
    // Mihon backups run to megabytes; parse off the UI thread.
    backup = await compute(parseBackupFile, await picked.readAsBytes());
  } on FormatException catch (e) {
    // The parser only throws to say why a file is refused.
    snack(e.message);
    return null;
  } catch (_) {
    snack('Could not read that file. Try picking it again.');
    return null;
  }
  if (backup == null) {
    snack(
      'That is not a file this app can read. Use a backup from '
      'Manga Companion or Mihon, or a MyAnimeList or Anime-Planet export.',
    );
    return null;
  }
  // Unreadable rows are left out rather than failing the whole file.
  final skipped = backup.skipped == 0
      ? ''
      : ', ${backup.skipped} unreadable '
            '${backup.skipped == 1 ? "row" : "rows"} skipped';
  if (backup.entries.isEmpty) {
    snack('No manga found in that file$skipped.');
    return null;
  }
  if (!context.mounted) return null;

  final plan = state.planMerge(backup.entries, source: backup.source);
  final mode = await showImportPreview(
    context,
    state: state,
    backup: backup,
    plan: plan,
  );
  if (mode == null) return null;

  final before = state.snapshot();
  if (mode == ImportMode.replace) {
    await state.replaceAll(backup.entries);
    return ImportOutcome(
      'Replaced your shelf with ${titleCount(backup.entries.length)}$skipped',
      before,
    );
  }
  // Worked out again if the shelf changed while the preview was open.
  final applied = await state.applyMerge(plan);
  return ImportOutcome(
    'Merged: ${applied.added.length} added, ${applied.updated.length} updated'
    '$skipped',
    before,
    ids: {
      for (final e in [...applied.added, ...applied.updated]) e.id,
    },
  );
}
