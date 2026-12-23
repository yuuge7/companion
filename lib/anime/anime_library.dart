import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../core/atomic_file.dart';
import 'anime_backup.dart';
import 'anime_entry.dart';

/// One deletion. The same anime can be in the trash more than once, so each
/// item has its own [id].
class AnimeTrashItem {
  const AnimeTrashItem(this.id, this.entry);
  final String id;
  final AnimeEntry entry;
}

class AnimeLibrary extends ChangeNotifier {
  AnimeLibrary(this.directory);
  final Directory directory;
  List<AnimeEntry> _entries = [];
  List<Map<String, dynamic>> _trash = [];
  List<AnimeEntry>? _snapshot;
  bool loadFailed = false, recovered = false, busy = false;
  String? error;
  Future<void> _writes = Future.value();
  List<AnimeEntry> get entries => List.unmodifiable(_entries);
  List<AnimeTrashItem> get trash => [
    for (final row in _trash)
      AnimeTrashItem(
        row['trashId'] as String,
        AnimeEntry.fromJson(row['entry']),
      ),
  ];
  static Map<String, dynamic> _trashRow(AnimeEntry entry) => {
    'trashId': const Uuid().v4(),
    'entry': entry.toJson(),
    'deletedAt': DateTime.now().millisecondsSinceEpoch,
  };
  bool get hasSnapshot => _snapshot != null;
  File get _file => File('${directory.path}/anime-v1.json');
  File get _previous => File('${directory.path}/anime-v1.previous.json');

  Future<void> settle() => _writes;
  Map<String, dynamic> companionState() => {
    'library': jsonDecode(AnimeBackup.encode(_entries)),
    'trash': _trash,
    'snapshot': _snapshot == null
        ? null
        : jsonDecode(AnimeBackup.encode(_snapshot!)),
  };

  static void validateCompanionState(Map<String, dynamic> state) {
    final temporary = AnimeLibrary(Directory.systemTemp);
    temporary._decode(jsonEncode(state));
    temporary.dispose();
  }

  Future<void> restoreCompanion(Map<String, dynamic> state) => _change(() {
    _decode(jsonEncode(state));
  });

  Future<void> load() async {
    try {
      if (!await _file.exists()) return;
      _decode(await _file.readAsString());
    } catch (_) {
      try {
        _decode(await _previous.readAsString());
        recovered = true;
        error = 'Recovered the previous anime library. Export a backup.';
      } catch (_) {
        loadFailed = true;
        error = 'The anime library could not be read. Import an anime backup to recover it. Saved files have been kept.';
      }
    }
    notifyListeners();
  }

  void _decode(String raw) {
    final state = jsonDecode(raw) as Map<String, dynamic>;
    final entries = AnimeBackup.decodeDocument(
      state['library'],
      enforceLimits: false,
    );
    final threshold = DateTime.now()
        .subtract(const Duration(days: 30))
        .millisecondsSinceEpoch;
    final trash = (state['trash'] as List)
        .map((row) {
          final entry = AnimeEntry.fromJson(
            Map<String, dynamic>.from(row['entry']),
          );
          if (row['deletedAt'] is! int) {
            throw const FormatException('Invalid trash date.');
          }
          final id = row['trashId'];
          return <String, dynamic>{
            // Trash saved by older versions has no id of its own.
            'trashId': id is String && id.isNotEmpty ? id : const Uuid().v4(),
            'entry': entry.toJson(),
            'deletedAt': row['deletedAt'],
          };
        })
        .where((row) => row['deletedAt'] >= threshold)
        .toList();
    final snapshot = state['snapshot'] == null
        ? null
        : AnimeBackup.decodeDocument(state['snapshot'], enforceLimits: false);
    _entries = entries;
    _trash = trash;
    _snapshot = snapshot;
  }

  Future<void> _change(void Function() change) {
    final operation = _writes.then((_) async {
      final before = _entries.toList();
      final oldTrash = _trash.toList();
      final oldSnapshot = _snapshot;
      busy = true;
      notifyListeners();
      try {
        change();
        final raw = jsonEncode({
          'library': jsonDecode(AnimeBackup.encode(_entries)),
          'trash': _trash,
          'snapshot': _snapshot == null
              ? null
              : jsonDecode(AnimeBackup.encode(_snapshot!)),
        });
        if (!loadFailed && !recovered && await _file.exists()) {
          await atomicWrite(_previous, await _file.readAsBytes());
        }
        if ((loadFailed || recovered) && await _file.exists()) {
          await atomicWrite(
            File(
              '${directory.path}/anime-v1.damaged-${DateTime.now().millisecondsSinceEpoch}.json',
            ),
            await _file.readAsBytes(),
          );
        }
        await atomicWrite(_file, utf8.encode(raw));
        error = null;
        loadFailed = false;
        recovered = false;
      } catch (e) {
        _entries = before;
        _trash = oldTrash;
        _snapshot = oldSnapshot;
        // A refused change has its own message and is not a storage problem.
        if (e is! FormatException) {
          error = 'Anime changes could not be saved. Free some space and try again.';
        }
        rethrow;
      } finally {
        busy = false;
        notifyListeners();
      }
    });
    _writes = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> save(AnimeEntry entry) => saveAll([entry]);

  /// Saves every entry in one write, or none of them.
  Future<void> saveAll(Iterable<AnimeEntry> entries) => _change(() {
    if (loadFailed) {
      throw const FormatException('Recover the saved library first.');
    }
    final next = {for (final entry in _entries) entry.id: entry};
    for (final entry in entries) {
      next[entry.id] = AnimeEntry.fromJson(entry.toJson());
    }
    _entries = next.values.toList();
  });

  /// Returns the new trash item's id, for [restore].
  Future<String> remove(String id) async {
    late String trashId;
    await _change(() {
      final entry = _entries.where((e) => e.id == id).firstOrNull;
      if (entry == null) {
        throw const FormatException('This anime is no longer in the library.');
      }
      final row = _trashRow(entry);
      trashId = row['trashId'] as String;
      _trash = [..._trash, row];
      _entries = _entries.where((e) => e.id != id).toList();
    });
    return trashId;
  }

  Future<void> removeAll(Set<String> ids) => _change(() {
    _trash = [
      ..._trash,
      ..._entries.where((e) => ids.contains(e.id)).map(_trashRow),
    ];
    _entries = _entries.where((e) => !ids.contains(e.id)).toList();
  });

  /// Restores exactly the trash item [trashId].
  Future<void> restore(String trashId) => _change(() {
    final row = _trash.where((e) => e['trashId'] == trashId).firstOrNull;
    if (row == null) {
      throw const FormatException('This anime is no longer in the trash.');
    }
    final entry = AnimeEntry.fromJson(row['entry']);
    if (_entries.any((e) => e.id == entry.id)) {
      throw const FormatException('This anime is already in the library.');
    }
    _entries = [..._entries, entry];
    _trash = _trash.where((e) => e != row).toList();
  });
  Future<void> importEntries(
    List<AnimeEntry> incoming, {
    required bool replace,
  }) => _change(() {
    final before = _entries.toList();
    if (replace) {
      _trash = [..._trash, ..._entries.map(_trashRow)];
      _entries = incoming.toList();
    } else {
      final merged = AnimeImportIndex(_entries);
      var changed = false;
      for (final entry in incoming) {
        final index = merged.matchIndex(entry);
        if (index < 0) {
          merged.add(entry);
          changed = true;
        } else if (entry.importUpdates(merged.entries[index])) {
          merged.replace(index, entry.importOver(merged.entries[index]));
          changed = true;
        }
      }
      // A merge that changes nothing keeps the earlier pre-import library.
      if (!changed) return;
      _entries = merged.entries;
    }
    _snapshot = before;
  });
  Future<void> restoreSnapshot() => _change(() {
    if (_snapshot == null) return;
    final old = _entries;
    _entries = _snapshot!;
    _snapshot = old;
  });
}
