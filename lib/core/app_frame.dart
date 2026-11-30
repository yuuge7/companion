import 'dart:async';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../books/screens/book_detail_screen.dart';
import '../books/screens/home_screen.dart';
import '../books/services/library_model.dart';
import '../books/services/theme_notifier.dart';
import '../books/theme/app_theme.dart';

class CompanionFrame extends StatelessWidget {
  const CompanionFrame({super.key, this.library, this.settings, this.home});
  final Widget? home;
  final LibraryModel? library;
  final ThemeNotifier? settings;
  static final navigator = GlobalKey<NavigatorState>();
  @override
  Widget build(BuildContext context) => MultiProvider(
    providers: [
      if (library != null)
        ChangeNotifierProvider<LibraryModel>.value(value: library!)
      else
        ChangeNotifierProvider(
          create: (_) {
            final model = library ?? LibraryModel();
            if (library == null) unawaited(model.load());
            return model;
          },
        ),
      if (settings != null)
        ChangeNotifierProvider<ThemeNotifier>.value(value: settings!)
      else
        ChangeNotifierProvider(
          create: (_) {
            final model = settings ?? ThemeNotifier();
            if (settings == null) unawaited(model.load());
            return model;
          },
        ),
    ],
    child: Consumer<ThemeNotifier>(
      builder: (context, preferences, _) => DynamicColorBuilder(
        builder: (light, dark) {
          ThemeData theme(bool isDark) {
            final base = isDark ? AppTheme.dark() : AppTheme.light();
            final colors = isDark ? dark : light;
            return preferences.dynamicColor && colors != null
                ? AppTheme.fromScheme(colors)
                : base;
          }

          return _BackGuard(
            child: MaterialApp(
              navigatorKey: navigator,
              title: 'Companion',
              debugShowCheckedModeBanner: false,
              themeMode: preferences.mode,
              theme: theme(false),
              darkTheme: theme(true),
              localizationsDelegates: [
                _WeekDelegate(preferences.firstDayOfWeek),
              ],
              home: home ?? const HomeScreen(),
              builder: (context, child) => ColoredBox(
                color: Theme.of(context).scaffoldBackgroundColor,
                // In landscape, the navigation bar or a camera cutout can cover
                // buttons at the sides. Screens handle the top and bottom.
                child: SafeArea(
                  top: false,
                  bottom: false,
                  child: _LockGate(
                    child: _SaveBanner(child: child ?? const SizedBox()),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    ),
  );
}

class _SaveBanner extends StatelessWidget {
  const _SaveBanner({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final library = context.watch<LibraryModel>();
    return Column(
      children: [
        if (library.saving) const LinearProgressIndicator(),
        if (library.saveError != null)
          SafeArea(
            bottom: false,
            child: Material(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Column(
                  children: [
                    Text(
                      library.saveError!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onErrorContainer,
                      ),
                    ),
                    Wrap(
                      children: [
                        if (library.canRetry)
                          TextButton(
                            onPressed: library.retrySave,
                            child: const Text('Retry save'),
                          ),
                        TextButton(
                          onPressed: library.discardFailedChange,
                          child: Text(
                            library.canRetry ? 'Discard change' : 'Dismiss',
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        Expanded(child: child),
      ],
    );
  }
}

/// Sits above the app so it hears Back before any navigator does. While the
/// library is locked, Back must not close the screens hidden behind the lock.
class _BackGuard extends StatefulWidget {
  const _BackGuard({required this.child});
  final Widget child;
  @override
  State<_BackGuard> createState() => _BackGuardState();
}

class _BackGuardState extends State<_BackGuard> with WidgetsBindingObserver {
  bool locked = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() async {
    if (!locked) return false;
    try {
      // Leave the app without closing it, so unsaved edits are still there.
      await LibraryModel.platform.invokeMethod<bool>('leaveApp');
    } catch (_) {
      /* Stay on the lock screen. */
    }
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _LockGate extends StatefulWidget {
  const _LockGate({required this.child});
  final Widget child;
  @override
  State<_LockGate> createState() => _LockGateState();
}

class _LockGateState extends State<_LockGate> with WidgetsBindingObserver {
  bool _unlocked = false, _authenticating = false, _unlockFailed = false;
  AuthProblem? _problem;
  String? _widgetBook;
  late final _guard = context.findAncestorStateOfType<_BackGuardState>();
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    LibraryModel.platform.setMethodCallHandler((call) async {
      if (call.method == 'openBook') {
        _widgetBook = call.arguments as String?;
        if (mounted) _openPending();
      }
    });
    unawaited(
      LibraryModel.platform
          .invokeMethod<String>('initialBook')
          .then((id) {
            _widgetBook = id;
            if (mounted) _openPending();
          })
          .catchError((Object _) {}),
    );
  }

  void _openPending() {
    final prefs = context.read<ThemeNotifier>();
    final id = _widgetBook;
    if (id == null ||
        id.isEmpty ||
        !prefs.loaded ||
        (prefs.appLock && !_unlocked)) {
      return;
    }
    _widgetBook = null;
    CompanionFrame.navigator.currentState?.push(
      MaterialPageRoute<void>(
        builder: (_) => BookDetailScreen(bookId: id, updateProgress: true),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    LibraryModel.platform.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused &&
        !_authenticating &&
        context.read<ThemeNotifier>().appLock) {
      // Take effect now; the next frame may only be drawn after input arrives.
      _guard?.locked = true;
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() {
        _unlocked = false;
        _unlockFailed = false;
      });
      unawaited(context.read<LibraryModel>().refreshWidget(private: true));
    }
  }

  Future<void> _unlock() async {
    final settings = context.read<ThemeNotifier>();
    setState(() {
      _authenticating = true;
      _unlockFailed = false;
    });
    final ok = await settings.authenticate();
    if (!mounted) return;
    setState(() {
      _authenticating = false;
      _unlocked = ok;
      _unlockFailed = !ok;
      _problem = settings.authProblem;
    });
    if (ok) _openPending();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<ThemeNotifier>();
    final library = context.watch<LibraryModel>();
    library.autoSnapshots = p.autoSnapshots;
    if (!p.loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final locked = p.appLock && !_unlocked;
    _guard?.locked = locked;
    final lockScreen = Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.lock_outline, size: 40),
                const SizedBox(height: 16),
                const Text('Your library is locked'),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _authenticating ? null : _unlock,
                  child: const Text('Unlock library'),
                ),
                if (_unlockFailed) ...[
                  const SizedBox(height: 16),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _problem?.message ??
                          'Your library is still locked. Try again.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                  if (_problem == AuthProblem.noDeviceLock)
                    TextButton(
                      onPressed: p.openSecuritySettings,
                      child: const Text('Open security settings'),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    if (_widgetBook != null && !library.loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openPending();
      });
    }
    return Stack(
      children: [
        // Offstage hides and blocks touch. Keyboards follow focus, so the
        // hidden screens must not be able to hold it either.
        Offstage(
          offstage: locked,
          child: ExcludeFocus(excluding: locked, child: widget.child),
        ),
        if (locked) lockScreen,
      ],
    );
  }
}

class _WeekLocalizations extends DefaultMaterialLocalizations {
  const _WeekLocalizations(this.firstDay);
  final int firstDay;
  @override
  int get firstDayOfWeekIndex => firstDay;
}

class _WeekDelegate extends LocalizationsDelegate<MaterialLocalizations> {
  const _WeekDelegate(this.firstDay);
  final int firstDay;
  @override
  bool isSupported(Locale locale) => true;
  @override
  Future<MaterialLocalizations> load(Locale locale) =>
      SynchronousFuture(_WeekLocalizations(firstDay));
  @override
  bool shouldReload(_WeekDelegate old) => old.firstDay != firstDay;
}
