import 'core/companion_data.dart';
import 'core/companion_backup.dart';
import 'core/companion_backup_screen.dart';
import 'core/companion_hub.dart';
import 'core/automatic_backup.dart';
import 'core/restore_recovery_screen.dart';
import 'core/theme.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'anime/anime_library.dart';
import 'core/app_frame.dart';
import 'core/library.dart';
import 'books/library_controller.dart';
import 'manga/library_controller.dart';
import 'film/library_controller.dart';
import 'anime/library_controller.dart';
import 'books/screens/settings_screen.dart';
import 'books/services/library_model.dart';
import 'books/services/storage_service.dart';
import 'books/services/theme_notifier.dart';
import 'core/backup_type.dart';
import 'film/android_services.dart';
import 'film/app_state.dart' as film_state;
import 'film/diagnostics.dart';
import 'film/storage.dart';
import 'manga/app_state.dart' as manga_state;
import 'manga/home_widget.dart';
import 'manga/storage.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  await Diagnostics.initialize();
  runApp(const CompanionStartup());
}

/// Android's scheduled job can create a complete archive without opening UI.
@pragma('vm:entry-point')
void companionBackupMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  AutomaticBackup.channel.setMethodCallHandler((call) async {
    if (call.method != 'prepare') throw MissingPluginException();
    final CompanionDependencies dependencies;
    try {
      dependencies = await CompanionDependencies.load();
    } on InterruptedRestoreException catch (e) {
      e.dependencies.dispose();
      throw PlatformException(
        code: 'backup_invalid',
        message: 'A restore did not finish. Open Companion to recover your libraries.',
      );
    }
    final data = dependencies.companionData();
    try {
      return await AutomaticBackup.prepareForNative(
        data,
        call.arguments as String,
      );
    } finally {
      data.dispose();
      dependencies.dispose();
    }
  });
  await AutomaticBackup.channel.invokeMethod<void>('ready');
}

/// A restore was interrupted and could not be recovered. The libraries are
/// loaded, but may be a mix of old and new data.
class InterruptedRestoreException implements Exception {
  const InterruptedRestoreException(this.dependencies);
  final CompanionDependencies dependencies;
}

class CompanionDependencies {
  const CompanionDependencies({
    required this.books,
    required this.settings,
    required this.manga,
    required this.film,
    required this.anime,
    required this.preferences,
  });
  final LibraryModel books;
  final ThemeNotifier settings;
  final manga_state.AppState manga;
  final film_state.AppState film;
  final AnimeLibrary anime;
  final SharedPreferences preferences;

  static Future<CompanionDependencies> load() async {
    final preferences = await SharedPreferences.getInstance();
    final support = await getApplicationSupportDirectory();
    final documents = await getApplicationDocumentsDirectory();
    final bookStorage = StorageService(
      directory: Directory('${documents.path}/books'),
    );
    final books = LibraryModel(storage: bookStorage);
    final settings = ThemeNotifier(storage: bookStorage);
    final anime = AnimeLibrary(Directory('${support.path}/anime'));
    final mangaStore = MangaStore(preferences);
    final mangaState = manga_state.AppState(
      mangaStore,
      onSaved: () => unawaited(refreshHomeWidget()),
    );
    void disposeCreated() {
      books.dispose();
      settings.dispose();
      anime.dispose();
      mangaState.dispose();
    }

    final ShelfStore filmStore;
    final film_state.AppState filmState;
    try {
      filmStore = await ShelfStore.open(
        directory: Directory('${support.path}/film'),
      );
      filmState = film_state.AppState(filmStore);
    } catch (_) {
      // "Try again" builds a fresh set; drop this one.
      disposeCreated();
      rethrow;
    }
    try {
      await Future.wait([books.load(), settings.load(), anime.load()]);
    } catch (_) {
      disposeCreated();
      filmState.dispose();
      rethrow;
    }
    if (!filmState.loadFailed &&
        (filmStore.needsMigration || filmStore.recovered)) {
      try {
        await filmStore.save(filmState.entries);
      } catch (error, stack) {
        Diagnostics.record(error, stack, source: 'film migration');
      }
    }
    if (mangaStore.repairedIds) {
      try {
        await mangaStore.save(mangaState.entries);
      } catch (error, stack) {
        Diagnostics.record(error, stack, source: 'manga id repair');
      }
    }
    final dependencies = CompanionDependencies(
      books: books,
      settings: settings,
      manga: mangaState,
      film: filmState,
      anime: anime,
      preferences: preferences,
    );
    final companion = dependencies.companionData();
    try {
      await CompanionBackup(companion).recoverInterruptedRestore();
    } catch (error, stack) {
      Diagnostics.record(error, stack, source: 'interrupted restore');
      throw InterruptedRestoreException(dependencies);
    } finally {
      companion.dispose();
    }
    return dependencies;
  }

  CompanionData companionData() => CompanionData(
    books: books,
    settings: settings,
    mangaLibrary: manga,
    filmLibrary: film,
    anime: anime,
    preferences: preferences,
  );

  void dispose() {
    books.dispose();
    settings.dispose();
    manga.dispose();
    film.dispose();
    anime.dispose();
  }
}

class CompanionStartup extends StatefulWidget {
  const CompanionStartup({super.key, this.load = CompanionDependencies.load});
  final Future<CompanionDependencies> Function() load;
  @override
  State<CompanionStartup> createState() => _CompanionStartupState();
}

class _CompanionStartupState extends State<CompanionStartup> {
  late Future<CompanionDependencies> _load = widget.load();
  CompanionDependencies? _dependencies;
  CompanionData? _recovery;
  @override
  void dispose() {
    _recovery?.dispose();
    _dependencies?.dispose();
    super.dispose();
  }

  void _retry() => setState(() {
    _recovery?.dispose();
    _recovery = null;
    _dependencies?.dispose();
    _dependencies = null;
    _load = widget.load();
  });

  Widget _recoveryScreen(CompanionDependencies dependencies) {
    _dependencies = dependencies;
    _recovery ??= dependencies.companionData();
    return RestoreRecoveryScreen(
      backup: CompanionBackup(_recovery!),
      onRetry: _retry,
      onOpen: () => setState(() {
        _recovery?.dispose();
        _recovery = null;
        _load = Future.value(dependencies);
      }),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<CompanionDependencies>(
    future: _load,
    builder: (context, snapshot) {
      // A retry keeps the old error until it finishes, so check for that first.
      final done = snapshot.connectionState == ConnectionState.done;
      if (done && snapshot.hasData) {
        _dependencies = snapshot.data;
        return CompanionApp(dependencies: snapshot.data!);
      }
      final error = done ? snapshot.error : null;
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'Companion',
        theme: buildCompanionTheme(Brightness.light),
        darkTheme: buildCompanionTheme(Brightness.dark),
        home: error is InterruptedRestoreException
            ? _recoveryScreen(error.dependencies)
            : Scaffold(
                body: Center(
                  child: error != null
                      ? Padding(
                          padding: const EdgeInsets.all(28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                'Companion could not open its local storage.',
                              ),
                              const SizedBox(height: 12),
                              FilledButton(
                                onPressed: _retry,
                                child: const Text('Try again'),
                              ),
                            ],
                          ),
                        )
                      : const CircularProgressIndicator(),
                ),
              ),
      );
    },
  );
}

class CompanionApp extends StatelessWidget {
  const CompanionApp({super.key, required this.dependencies});
  final CompanionDependencies dependencies;
  @override
  Widget build(BuildContext context) => CompanionFrame(
    library: dependencies.books,
    settings: dependencies.settings,
    home: CompanionShell(dependencies: dependencies),
  );
}

class CompanionShell extends StatefulWidget {
  const CompanionShell({super.key, required this.dependencies});
  final CompanionDependencies dependencies;
  @override
  State<CompanionShell> createState() => _CompanionShellState();
}

class _CompanionShellState extends State<CompanionShell> {
  static const _navigation = MethodChannel(
    'io.github.yuuge7.companion/navigation',
  );
  static const _icons = [
    Icons.menu_book_outlined,
    Icons.auto_stories_outlined,
    Icons.movie_outlined,
    Icons.live_tv_outlined,
    Icons.settings_outlined,
  ];
  final _navigators = List.generate(4, (_) => GlobalKey<NavigatorState>());
  final _visited = <int>{};
  late final List<LibraryController> _libraries;
  late final CompanionData _companion;
  late int _index;
  AppLifecycleListener? _lifecycle;
  CompanionDependencies get deps => widget.dependencies;
  @override
  void initState() {
    super.initState();
    _companion = deps.companionData();
    AutomaticBackup.attach(_companion);
    _libraries = [
      BookLibraryController(deps.books, deps.settings),
      MangaLibraryController(deps.manga),
      FilmLibraryController(deps.film),
      AnimeLibraryController(deps.anime),
    ];
    _index = CompanionMode.values.indexWhere(
      (mode) => mode.name == deps.preferences.getString('companion-mode-v1'),
    );
    if (_index < 0) _index = 0;
    _visited.add(_index);
    listenForWidgetChanges(() => unawaited(deps.manga.reloadFromDisk()));
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(deps.manga.reloadFromDisk()),
    );
    _navigation.setMethodCallHandler((call) async {
      if (call.method == 'openMode') _openMode(call.arguments as String?);
    });
    unawaited(_initialMode());
    unawaited(AndroidServices.refreshWidget());
  }

  Future<void> _initialMode() async {
    try {
      // At launch, only a widget's own book page can be open. Keep it.
      _openMode(
        await _navigation.invokeMethod<String>('initialMode'),
        closePages: false,
      );
    } on MissingPluginException {
      /* Unit tests and desktop. */
    }
  }

  void _openMode(String? name, {bool closePages = true}) {
    final index = CompanionMode.values.indexWhere((mode) => mode.name == name);
    if (!mounted || index < 0) return;
    final reached = !closePages || _closePages();
    _select(index);
    if (!reached) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Save or close this page to open ${CompanionMode.values[index].label}.',
          ),
        ),
      );
    }
  }

  /// Closes Settings and other pages above the libraries. Stops at an editor,
  /// a dialog or a page that refuses to close, so nothing typed or running is
  /// lost.
  bool _closePages() {
    var reached = false;
    Navigator.of(context).popUntil((route) {
      reached = route.isFirst;
      return reached ||
          isLibraryEditor(route) ||
          route is PopupRoute ||
          route.popDisposition == RoutePopDisposition.doNotPop;
    });
    return reached;
  }

  void _select(int index) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (index == 4) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (settingsContext) => SettingsScreen(
            includeBookSettings: false,
            libraryLinks: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Across your libraries',
                  style: Theme.of(settingsContext).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.calendar_month_outlined),
                  title: const Text('Activity diary & year in review'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => openLibraryPage(
                    settingsContext,
                    CompanionHub(data: _companion, libraries: _libraries),
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.history_outlined),
                  title: const Text('Rediscover your backlog'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => openLibraryPage(
                    settingsContext,
                    CompanionHub(
                      data: _companion,
                      libraries: _libraries,
                      initialTab: 1,
                    ),
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.shelves),
                  title: const Text('Physical collection'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => openLibraryPage(
                    settingsContext,
                    CompanionHub(
                      data: _companion,
                      libraries: _libraries,
                      initialTab: 2,
                    ),
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.backup_outlined),
                  title: const Text('Complete Companion backup'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => openLibraryPage(
                    settingsContext,
                    CompanionBackupScreen(data: _companion),
                  ),
                ),
                const SizedBox(height: 20),
                ...CompanionMode.values.map(
                  (mode) => ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(_icons[mode.index]),
                    title: Text('Open ${mode.label}'),
                    subtitle: Text(
                      '${mode.description}. Imports and exports stay in this section.',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.pop(settingsContext);
                      _select(mode.index);
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      return;
    }
    setState(() {
      _index = index;
      _visited.add(index);
    });
    unawaited(
      deps.preferences.setString(
        'companion-mode-v1',
        CompanionMode.values[index].name,
      ),
    );
  }

  @override
  void dispose() {
    for (final library in _libraries) {
      library.dispose();
    }
    AutomaticBackup.detach();
    _companion.dispose();
    _lifecycle?.dispose();
    _navigation.setMethodCallHandler(null);
    super.dispose();
  }

  Widget _branch(int index) {
    if (!_visited.contains(index)) return const SizedBox.shrink();
    return ExcludeFocus(
      excluding: index != _index,
      child: HeroMode(
        enabled: index == _index,
        child: TickerMode(
          enabled: index == _index,
          child: ScaffoldMessenger(
            child: NavigatorPopHandler<Object?>(
              enabled: index == _index,
              onPopWithResult: (result) {
                // Disabled handlers still receive a blocked root pop. Leave
                // hidden libraries and each navigator's first route intact.
                if (index == _index) {
                  _navigators[index].currentState?.maybePop(result);
                }
              },
              child: Navigator(
                key: _navigators[index],
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (_) => LibraryScreen(
                    controller: _libraries[index],
                    onCompanion: (context) => openLibraryPage(
                      context,
                      CompanionHub(data: _companion, libraries: _libraries),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final content = IndexedStack(
      index: _index,
      children: List.generate(4, (i) => _branch(i)),
    );
    final labels = [
      ...CompanionMode.values.map((mode) => mode.label),
      'Settings',
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        // Count the space kept clear for system bars at the sides, so they do
        // not switch a landscape phone to the bottom bar.
        final view = View.of(context);
        final sides =
            (view.padding.left + view.padding.right) / view.devicePixelRatio;
        if (constraints.maxWidth + sides >= 900) {
          return Scaffold(
            body: Row(
              children: [
                NavigationRail(
                  selectedIndex: _index,
                  onDestinationSelected: _select,
                  labelType: NavigationRailLabelType.all,
                  scrollable: true,
                  destinations: List.generate(
                    5,
                    (i) => NavigationRailDestination(
                      icon: Icon(_icons[i]),
                      label: Text(labels[i]),
                    ),
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(child: content),
              ],
            ),
          );
        }
        return Scaffold(
          body: content,
          bottomNavigationBar: NavigationBar(
            selectedIndex: _index,
            onDestinationSelected: _select,
            destinations: List.generate(
              5,
              (i) => NavigationDestination(
                icon: Icon(_icons[i]),
                label: labels[i],
                tooltip: i == 4
                    ? 'Shared appearance and privacy'
                    : CompanionMode.values[i].description,
              ),
            ),
          ),
        );
      },
    );
  }
}
