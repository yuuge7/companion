import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';

import '../models/reading_session.dart';
import 'storage_service.dart';

/// Why the last [ThemeNotifier.authenticate] failed, when it is known.
enum AuthProblem {
  noDeviceLock(
    'This phone has no screen lock. Set a PIN, pattern, password or biometrics in Android settings, then try again.',
  ),
  unavailable(
    'Android could not check your screen lock. Try again in a moment.',
  );

  const AuthProblem(this.message);
  final String message;
}

class ThemeNotifier extends ChangeNotifier {
  ThemeNotifier({StorageService? storage})
    : storage = storage ?? StorageService();
  final StorageService storage;
  ThemeMode mode = ThemeMode.system;
  bool loaded = false,
      securePreview = false,
      appLock = false,
      dynamicColor = false,
      autoSnapshots = true;
  DatePrecision defaultPrecision = DatePrecision.exact;
  int firstDayOfWeek = 1, goalYear = DateTime.now().year, goalTarget = 12;
  String goalUnit = 'books';
  String? error;
  AuthProblem? authProblem;
  Future<void> _queue = Future.value();
  Future<void> settle() => _queue;

  /// The saved file could not be read; it is copied aside before the first
  /// write replaces it.
  bool _unreadable = false;
  Future<void> load() async {
    try {
      try {
        final nativeLock = await const MethodChannel('book_companion/device')
            .invokeMethod<bool>('appLockEnabled');
        if (nativeLock != null) appLock = nativeLock;
      } on MissingPluginException {
        /* Tests / other hosts. */
      } catch (e) {
        // Android's answer is optional; the saved file is still read.
        await storage.logError('settings_native', e);
      }
      final p = await storage.loadSettings();
      // Each value is read on its own, so one unknown value falls back to its
      // default without losing the others.
      final theme = p['theme'];
      mode =
          (theme is String ? ThemeMode.values.asNameMap()[theme] : null) ??
          ThemeMode.system;
      securePreview = p['securePreview'] == true;
      // Without a saved value, keep Android's copy so the lock never turns
      // itself off.
      if (p['appLock'] case final bool saved) appLock = saved;
      dynamicColor = p['dynamicColor'] == true;
      autoSnapshots = p['autoSnapshots'] != false;
      final precision = p['defaultPrecision'];
      defaultPrecision =
          (precision is String
              ? DatePrecision.values.asNameMap()[precision]
              : null) ??
          DatePrecision.exact;
      firstDayOfWeek = p['firstDayOfWeek'] == 0 ? 0 : 1;
      final year = p['goalYear'];
      goalYear = year is int && year >= 1900 && year <= 9999
          ? year
          : DateTime.now().year;
      final target = p['goalTarget'];
      goalTarget = target is int && target >= 1 ? target : 12;
      goalUnit = p['goalUnit'] == 'pages' ? 'pages' : 'books';
      _unreadable = false;
      await applyPrivacy();
    } catch (e) {
      _unreadable = true;
      error =
          'Settings could not be loaded. Your saved settings have been kept.';
      await storage.logError('settings_load', e);
    }
    loaded = true;
    notifyListeners();
  }

  Map<String, dynamic> toJson() => {
    'theme': mode.name,
    'securePreview': securePreview,
    'appLock': appLock,
    'dynamicColor': dynamicColor,
    'autoSnapshots': autoSnapshots,
    'defaultPrecision': defaultPrecision.name,
    'firstDayOfWeek': firstDayOfWeek,
    'goalYear': goalYear,
    'goalTarget': goalTarget,
    'goalUnit': goalUnit,
  };
  Future<bool> update(Map<String, dynamic> patch) async {
    var ok = false;
    await (_queue = _queue.then((_) async {
      try {
        final next = {...toJson(), ...patch};
        if (_unreadable) {
          final saved = await storage.file('settings.json');
          if (await saved.exists()) {
            await saved.copy(
              '${saved.path}.damaged-${DateTime.now().millisecondsSinceEpoch}',
            );
          }
          _unreadable = false;
        }
        await storage.saveSettings(next);
        await load();
        error = null;
        ok = true;
      } catch (e) {
        error = 'Settings were not saved. Please try again.';
        await storage.logError('settings_save', e);
      }
      notifyListeners();
    }));
    return ok;
  }

  Future<void> applyPrivacy() async {
    try {
      await const MethodChannel('book_companion/device')
          .invokeMethod<void>('securePreview', securePreview || appLock);
      await const MethodChannel('book_companion/device')
          .invokeMethod<void>('widgetPrivacy', appLock);
    } on MissingPluginException {
      /* Tests / other hosts. */
    } on PlatformException catch (e) {
      // The settings themselves were read; do not mark them unreadable.
      await storage.logError('privacy', e);
    }
  }

  Future<bool> authenticate() async {
    authProblem = null;
    try {
      return await LocalAuthentication().authenticate(
        localizedReason: 'Unlock Companion',
        persistAcrossBackgrounding: true,
      );
    } on LocalAuthException catch (e) {
      authProblem = switch (e.code) {
        LocalAuthExceptionCode.noCredentialsSet ||
        LocalAuthExceptionCode.noBiometricsEnrolled ||
        LocalAuthExceptionCode.noBiometricHardware => AuthProblem.noDeviceLock,
        LocalAuthExceptionCode.userCanceled ||
        LocalAuthExceptionCode.systemCanceled ||
        LocalAuthExceptionCode.timeout => null,
        _ => AuthProblem.unavailable,
      };
    } catch (_) {
      authProblem = AuthProblem.unavailable;
    }
    return false;
  }

  Future<void> openSecuritySettings() async {
    try {
      await const MethodChannel('book_companion/device')
          .invokeMethod<void>('openSecuritySettings');
    } catch (_) {
      /* The message already says where to go. */
    }
  }

  Future<void> cycle() => update({
    'theme': switch (mode) {
      ThemeMode.system => 'light',
      ThemeMode.light => 'dark',
      ThemeMode.dark => 'system',
    },
  });
  String get label => 'Theme: ${mode.name}';
  IconData get icon => switch (mode) {
    ThemeMode.system => Icons.settings_brightness_outlined,
    ThemeMode.light => Icons.light_mode_outlined,
    ThemeMode.dark => Icons.dark_mode_outlined,
  };
}
