import 'package:flutter/material.dart';

import 'companion_backup.dart';
import 'companion_backup_screen.dart';

/// Shown instead of the libraries when a restore was interrupted and its
/// recovery copy cannot be used. The libraries may be a mix of old and new, so
/// they are never opened without the user choosing to.
class RestoreRecoveryScreen extends StatefulWidget {
  const RestoreRecoveryScreen({
    super.key,
    required this.backup,
    required this.onRetry,
    required this.onOpen,
  });
  final CompanionBackup backup;
  final VoidCallback onRetry, onOpen;
  @override
  State<RestoreRecoveryScreen> createState() => _RestoreRecoveryScreenState();
}

class _RestoreRecoveryScreenState extends State<RestoreRecoveryScreen> {
  bool _busy = false, _working = false;
  String? _message;

  /// The lock screen is not running yet, so app lock is checked here.
  Future<void> _run(Future<bool> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    var done = false;
    try {
      final settings = widget.backup.data.settings;
      if (settings.appLock && !await settings.authenticate()) {
        throw FormatException(
          settings.authProblem?.message ??
              'Unlock with your screen lock to continue.',
        );
      }
      done = await action();
    } catch (e) {
      _message = e is FormatException
          ? e.message
          : 'Could not finish. Check available storage and try again.';
    }
    if (!mounted) return;
    setState(() => _busy = _working = false);
    if (done) widget.onOpen();
  }

  Future<bool> _confirm(String title, String message, String action) async =>
      mounted &&
      await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(title),
              content: Text(message),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(action),
                ),
              ],
            ),
          ) ==
          true;

  Future<bool> _restore() async {
    final bytes = await pickCompanionBackup();
    if (bytes == null) return false;
    final preview = widget.backup.decode(bytes);
    final counts = preview.counts.entries
        .map((e) => '${e.key}: ${e.value}')
        .join(', ');
    if (!await _confirm(
      'Restore this backup?',
      'It replaces all four libraries. $counts.',
      'Restore',
    )) {
      return false;
    }
    if (mounted) setState(() => _working = true);
    await widget.backup.restoreAfterFailedRecovery(preview);
    return true;
  }

  Future<bool> _open() async {
    if (!await _confirm(
      'Open without recovering?',
      'Some libraries may have old data and others new data. The recovery files stay on this phone.',
      'Open anyway',
    )) {
      return false;
    }
    await widget.backup.skipFailedRecovery();
    return true;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'A restore did not finish',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 12),
              const Text(
                'Companion could not bring back your previous libraries. Nothing has been deleted. Free some space and try again, or restore one of your backups.',
              ),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _busy ? null : widget.onRetry,
                child: const Text('Try again'),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _busy ? null : () => _run(_restore),
                child: const Text('Choose a backup to restore'),
              ),
              TextButton(
                onPressed: _busy ? null : () => _run(_open),
                child: const Text('Open without recovering'),
              ),
              if (_working)
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: LinearProgressIndicator(),
                ),
              if (_message != null)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Semantics(liveRegion: true, child: Text(_message!)),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
