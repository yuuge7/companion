import 'dart:io';

import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_library.dart';
import 'package:companion/anime/anime_screen.dart';
import 'package:companion/books/models/book.dart';
import 'package:companion/books/screens/add_edit_book_screen.dart';
import 'package:companion/books/screens/cover_crop_screen.dart';
import 'package:companion/books/services/library_model.dart';
import 'package:companion/books/services/theme_notifier.dart';
import 'package:companion/core/file_export.dart';
import 'package:companion/core/library.dart';
import 'package:companion/core/theme.dart';
import 'package:companion/core/widgets/star_rating.dart';
import 'package:companion/film/app_state.dart' as film;
import 'package:companion/film/models/shelf_entry.dart';
import 'package:companion/film/models/viewing.dart';
import 'package:companion/film/screens/trash_sheet.dart';
import 'package:companion/film/screens/year_review_sheet.dart';
import 'package:companion/film/storage.dart';
import 'package:companion/main.dart';
import 'package:companion/manga/app_state.dart' as manga;
import 'package:companion/manga/models/manga_entry.dart';
import 'package:companion/manga/screens/edit_sheet.dart';
import 'package:companion/manga/screens/stats_sheet.dart';
import 'package:companion/manga/storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../books/support/fakes.dart';

class _LockedSettings extends TestSettings {
  _LockedSettings({super.storage});
  int settingsOpened = 0;
  @override
  Future<bool> authenticate() async {
    authProblem = authenticationSucceeds ? null : AuthProblem.noDeviceLock;
    return authenticationSucceeds;
  }

  @override
  Future<void> openSecuritySettings() async => settingsOpened++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late CompanionDependencies deps;
  late _LockedSettings settings;
  late List<String> platformCalls;

  setUp(() async {
    platformCalls = [];
    messenger.setMockMethodCallHandler(LibraryModel.platform, (call) async {
      platformCalls.add(call.method);
      return null;
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.ionel.movie_companion/device'),
      (_) async => <String, dynamic>{},
    );
    SharedPreferences.setMockInitialValues({'companion-mode-v1': 'manga'});
    final preferences = await SharedPreferences.getInstance();
    directory = await Directory.systemTemp.createTemp('companion-app-');
    final storage = MemoryStorage()
      ..saved = [Book(id: 'b', title: 'A Wizard of Earthsea')];
    final books = LibraryModel(storage: storage);
    await books.load();
    final mangaState = manga.AppState(MangaStore(preferences));
    for (final title in ['Witch Hat Atelier', 'Monster']) {
      await mangaState.add(
        MangaEntry(
          id: title,
          title: title,
          currentChapter: 14,
          addedAt: 1,
          lastUpdated: 1,
        ),
      );
    }
    settings = _LockedSettings(storage: storage);
    deps = CompanionDependencies(
      books: books,
      settings: settings,
      manga: mangaState,
      film: film.AppState(await ShelfStore.open(memoryOnly: true)),
      anime: AnimeLibrary(directory),
      preferences: preferences,
    );
  });
  tearDown(() => directory.delete(recursive: true));

  Future<void> start(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(CompanionApp(dependencies: deps));
    await tester.pumpAndSettle();
  }

  void background(WidgetTester tester) {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  void resume(WidgetTester tester) {
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  /// The messages Android sends for an edge swipe.
  Future<void> swipeBack(WidgetTester tester) async {
    Future<void> send(String method, [Object? arguments]) =>
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          ),
          (_) {},
        );
    final event = {
      'touchOffset': [5.0, 300.0],
      'progress': 0.0,
      'swipeEdge': 0,
    };
    await send('startBackGesture', event);
    await tester.pump();
    await send('updateBackGestureProgress', {...event, 'progress': .6});
    await tester.pump();
    await send('commitBackGesture');
    await tester.pumpAndSettle();
  }

  Future<void> openMode(WidgetTester tester, String mode) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'io.github.yuuge7.companion/navigation',
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('openMode', mode),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  group('app lock', () {
    testWidgets('Back and swipes never reach the screens behind it', (
      tester,
    ) async {
      await start(tester);
      await tester.tap(find.text('Add title'));
      await tester.pumpAndSettle();
      final title = find.widgetWithText(TextField, 'Title');
      await tester.enterText(title, 'Unsaved draft');
      settings.appLock = true;
      background(tester);
      // Back can arrive before the lock screen's first frame.
      await tester.binding.handlePopRoute();
      resume(tester);
      await tester.pumpAndSettle();
      expect(find.text('Your library is locked'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await swipeBack(tester);
      expect(platformCalls.where((m) => m == 'leaveApp'), hasLength(3));
      expect(find.text('Your library is locked'), findsOneWidget);

      await tester.tap(find.text('Unlock library'));
      await tester.pumpAndSettle();
      expect(find.text('Unsaved draft'), findsOneWidget);
      // Back reaches the editor again, which asks before dropping the draft.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Discard changes?'), findsOneWidget);
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(find.text('Unsaved draft'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('keyboards cannot type into or press hidden controls', (
      tester,
    ) async {
      await start(tester);
      final search = find.byKey(const ValueKey('library-search'));
      await tester.tap(search);
      await tester.pump();
      settings.appLock = true;
      background(tester);
      // Input stops before the next frame is drawn.
      await tester.idle();
      expect(tester.testTextInput.isVisible, isFalse);
      resume(tester);
      await tester.pumpAndSettle();

      final hidden = find.byType(CompanionShell, skipOffstage: false);
      settings.authenticationSucceeds = false;
      for (var i = 0; i < 30; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        final focused = FocusManager.instance.primaryFocus?.context;
        expect(
          focused != null &&
              find
                  .ancestor(
                    of: find.byElementPredicate(
                      (e) => e == focused,
                      skipOffstage: false,
                    ),
                    matching: hidden,
                  )
                  .evaluate()
                  .isNotEmpty,
          isFalse,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
      }
      expect(deps.manga.entries.every((e) => e.currentChapter == 14), isTrue);

      settings.authenticationSucceeds = true;
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unlock library'));
      await tester.pumpAndSettle();
      await tester.enterText(search, 'Monster');
      await tester.pump();
      expect(find.text('1 title'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('explains a missing screen lock and how to fix it', (
      tester,
    ) async {
      settings
        ..appLock = true
        ..authenticationSucceeds = false;
      await start(tester);
      expect(find.text(AuthProblem.noDeviceLock.message), findsNothing);
      await tester.tap(find.text('Unlock library'));
      await tester.pumpAndSettle();
      expect(find.text(AuthProblem.noDeviceLock.message), findsOneWidget);
      expect(find.text('Monster'), findsNothing);
      await tester.tap(find.text('Open security settings'));
      expect(settings.settingsOpened, 1);
      settings.authenticationSucceeds = true;
      await tester.tap(find.text('Unlock library'));
      await tester.pumpAndSettle();
      expect(find.text('Monster'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('a back swipe closes only the visible tab\'s page', (
    tester,
  ) async {
    Finder tab(String label) => find.descendant(
      of: find.byType(NavigationBar),
      matching: find.text(label),
    );
    await start(tester);
    for (final label in ['Books', 'Manga']) {
      await tester.tap(tab(label).last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(LibraryItemRow).first);
      await tester.pumpAndSettle();
    }
    await swipeBack(tester);
    expect(find.byType(LibraryItemRow), findsWidgets);
    await tester.tap(tab('Books').last);
    await tester.pumpAndSettle();
    expect(find.byType(LibraryItemRow), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  group('widget links', () {
    testWidgets('close Settings to show their library', (tester) async {
      await start(tester);
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      expect(find.text('App settings'), findsOneWidget);
      await openMode(tester, 'books');
      expect(find.text('App settings'), findsNothing);
      expect(find.text('A Wizard of Earthsea'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('keep an open editor and say what to do', (tester) async {
      await start(tester);
      final root = tester.state<NavigatorState>(find.byType(Navigator).first);
      root.push(MaterialPageRoute<void>(builder: (_) => const AnimeEditor()));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Anime title'),
        'Unsaved anime',
      );
      root.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Lookup page')),
      );
      await tester.pumpAndSettle();
      await openMode(tester, 'books');
      expect(find.text('Lookup page'), findsNothing);
      expect(find.text('Unsaved anime'), findsOneWidget);
      expect(
        find.text('Save or close this page to open Books.'),
        findsOneWidget,
      );
      root.pop();
      await tester.pumpAndSettle();
      expect(find.text('A Wizard of Earthsea'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('keep text typed into a dialog', (tester) async {
      await start(tester);
      final root = tester.state<NavigatorState>(find.byType(Navigator).first);
      root.push(
        DialogRoute<void>(
          context: root.context,
          builder: (_) => const AlertDialog(content: TextField()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'A long quote',
      );
      await openMode(tester, 'books');
      expect(find.text('A long quote'), findsOneWidget);
      root.pop();
      await tester.pumpAndSettle();
      expect(find.text('A Wizard of Earthsea'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('Undo works after the deleted anime\'s list is gone', (
    tester,
  ) async {
    await tester.runAsync(
      () => deps.anime.saveAll([
        for (final title in ['Frieren', 'Monster'])
          AnimeEntry(id: title, title: title),
      ]),
    );
    await start(tester);
    await tester.tap(find.text('Anime').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Actions for Frieren'));
    await tester.pumpAndSettle();

    /// Saves need real time, and their results need frames.
    Future<void> until(bool Function() ready) async {
      // A generous real-time budget: the full suite can starve this test of CPU.
      for (var i = 0; i < 500 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(ready(), isTrue);
    }

    final delete = find.text('Delete title');
    await tester.ensureVisible(delete);
    await tester.pumpAndSettle();
    await tester.tap(delete);
    await until(() => find.text('Undo').evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(deps.anime.entries.single.title, 'Monster');
    await tester.enterText(
      find.byKey(const ValueKey('library-search')).last,
      'nothing matches',
    );
    await tester.pump();
    expect(find.text('No matching titles'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await until(() => deps.anime.entries.length == 2 && !deps.anime.busy);
    expect(tester.takeException(), isNull);
    expect(deps.anime.entries.map((e) => e.title), contains('Frieren'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('bulk actions only include titles that are still listed', (
    tester,
  ) async {
    await start(tester);
    await tester.longPress(find.text('Monster'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Select all visible titles'));
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('library-search')),
      'Monster',
    );
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('side navigation fits large text and shows the selected icon', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(914, 411));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(CompanionApp(dependencies: deps));
    await tester.pumpAndSettle();
    final rail = find.byType(NavigationRail);
    final settingsLabel = find.descendant(
      of: rail,
      matching: find.text('Settings'),
    );
    await tester.ensureVisible(settingsLabel);
    await tester.pumpAndSettle();
    expect(tester.getRect(settingsLabel).bottom, lessThanOrEqualTo(411));
    for (final brightness in Brightness.values) {
      final theme = buildCompanionTheme(brightness).navigationRailTheme;
      double light(Color color) => color.computeLuminance();
      final icon = light(theme.selectedIconTheme!.color!);
      final indicator = light(theme.indicatorColor!);
      final contrast = icon > indicator
          ? (icon + .05) / (indicator + .05)
          : (indicator + .05) / (icon + .05);
      expect(contrast, greaterThan(3), reason: '$brightness');
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('landscape system bars never cover buttons', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(914, 411)
      ..padding = const FakeViewPadding(left: 30, right: 48)
      ..viewPadding = const FakeViewPadding(left: 30, right: 48);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(CompanionApp(dependencies: deps));
    await tester.pumpAndSettle();
    final menu = find.byTooltip('Actions for Monster');
    expect(tester.getRect(menu).right, lessThanOrEqualTo(914 - 48));
    expect(
      tester.getRect(find.byType(NavigationRail)).left,
      greaterThanOrEqualTo(30),
    );
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(Switch).first).right,
      lessThanOrEqualTo(914 - 48),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  group('startup after a failed restore recovery', () {
    Future<void> startFailed(WidgetTester tester, {int failures = 99}) async {
      var attempts = 0;
      await tester.pumpWidget(
        CompanionStartup(
          load: () async {
            if (attempts++ < failures) throw InterruptedRestoreException(deps);
            return deps;
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('A restore did not finish'), findsOneWidget);
      expect(find.text('Monster'), findsNothing);
    }

    testWidgets('never opens mixed data without a choice', (tester) async {
      await startFailed(tester);
      await tester.tap(find.text('Open without recovering'));
      await tester.pumpAndSettle();
      expect(find.text('Open without recovering?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('A restore did not finish'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('asks for the screen lock first when app lock is on', (
      tester,
    ) async {
      settings
        ..appLock = true
        ..authenticationSucceeds = false;
      await startFailed(tester);
      for (final action in [
        'Open without recovering',
        'Choose a backup to restore',
      ]) {
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
        expect(find.text(AuthProblem.noDeviceLock.message), findsOneWidget);
        expect(find.byType(AlertDialog), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('editors', () {
    Future<T? Function()> open<T>(
      WidgetTester tester,
      Future<T?> Function(BuildContext) show,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(390, 700);
      addTearDown(tester.view.reset);
      T? result;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<LibraryModel>.value(value: deps.books),
            ChangeNotifierProvider<ThemeNotifier>.value(value: settings),
          ],
          child: MaterialApp(
            theme: buildCompanionTheme(Brightness.light),
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async => result = await show(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return () => result;
    }

    testWidgets('manga keeps its progress when a number is invalid', (
      tester,
    ) async {
      final result = await open(
        tester,
        (context) => showEditSheet(
          context,
          state: deps.manga,
          fullPage: true,
          initial: deps.manga.byId('Monster'),
        ),
      );
      final chapter = find.widgetWithText(TextField, 'Chapter you are on');
      for (final invalid in ['12.5', '-5', 'abc', '0x10', '100001']) {
        await tester.enterText(chapter, invalid);
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();
        expect(
          find.text('Use a whole number from 0 to 100,000.'),
          findsOneWidget,
          reason: invalid,
        );
      }
      expect(result(), isNull);
      await tester.enterText(chapter, '15');
      await tester.enterText(
        find.widgetWithText(TextField, 'Chapters in total'),
        '0',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(result()!.currentChapter, 15);
      expect(result()!.totalChapters, isNull);
      expect(result()!.history.single.from, 14);
      expect(
        MangaEntry.fromJson({'title': 'Old', 'currentChapter': -5})
            .currentChapter,
        0,
      );
    });

    testWidgets('anime checks fields that are off screen', (tester) async {
      final result = await open(
        tester,
        (context) => openLibraryPage<AnimeEntry>(
          context,
          AnimeEditor(initial: AnimeEntry(title: 'Show')),
        ),
      );
      final link = find.widgetWithText(TextFormField, 'Watch link');
      await tester.ensureVisible(link);
      await tester.enterText(link, 'not a link');
      await tester.ensureVisible(find.text('Find an anime'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(result(), isNull);
      // The problem is scrolled into view.
      expect(
        tester.getRect(find.text('Enter an HTTP or HTTPS URL.')).bottom,
        lessThan(700),
      );
    });

    testWidgets('books check a closed details section and open it', (
      tester,
    ) async {
      await open(
        tester,
        (context) => openLibraryPage<void>(
          context,
          AddEditBookScreen(book: deps.books.books.single),
        ),
      );
      final section = find.text('Book details (optional)');
      await tester.ensureVisible(section);
      await tester.pumpAndSettle();
      await tester.tap(section);
      await tester.pumpAndSettle();
      final year = find.byKey(const ValueKey('field-Publication year'));
      await tester.ensureVisible(year);
      await tester.enterText(year, '20x5');
      await tester.ensureVisible(section);
      await tester.pumpAndSettle();
      await tester.tap(section);
      await tester.pumpAndSettle();
      expect(year, findsNothing);
      await tester.tap(find.text('Save').first);
      await tester.pumpAndSettle();
      expect(find.text('Enter a positive whole number.'), findsOneWidget);
      expect(deps.books.books.single.year, isNull);
    });

    testWidgets('half stars can be chosen and cleared', (tester) async {
      num? saved;
      await open<void>(
        tester,
        (context) => showLibraryRating(
          context,
          0,
          (rating) async => saved = rating,
          halfStars: true,
        ),
      );
      num value() =>
          tester.widget<SharedStarRating>(find.byType(SharedStarRating)).value;
      for (final expected in [4, 3.5, 0, 4, 3.5]) {
        await tester.tap(
          find.byIcon(Icons.star_outline_rounded).evaluate().length == 5
              ? find.byIcon(Icons.star_outline_rounded).at(3)
              : find
                    .descendant(
                      of: find.byType(SharedStarRating),
                      matching: find.byType(InkResponse),
                    )
                    .at(3),
        );
        await tester.pump();
        expect(value(), expected);
      }
      expect(saved, isNull);
      await tester.tap(find.text('Save rating'));
      await tester.pumpAndSettle();
      expect(saved, 3.5);
    });

    testWidgets('screen readers can choose a rating', (tester) async {
      final semantics = tester.ensureSemantics();
      num? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SharedStarRating(value: 2, onChanged: (v) => chosen = v),
          ),
        ),
      );
      tester.semantics.tap(find.semantics.byLabel('Rate 4 out of 5'));
      expect(chosen, 4);
      semantics.dispose();
    });
  });

  group('supporting screens', () {
    Future<void> sheet(
      WidgetTester tester,
      Future<void> Function(BuildContext) show,
    ) async {
      await tester.binding.setSurfaceSize(const Size(390, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildCompanionTheme(Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => show(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    testWidgets('manga statistics count volumes and ratings', (tester) async {
      final monster = deps.manga.byId('Monster')!;
      await tester.runAsync(
        () => deps.manga.update(
          monster.copyWith(
            status: ShelfStatus.read,
            rating: 4.5,
            currentVolume: 18,
          ),
        ),
      );
      await sheet(tester, (context) => showStatsSheet(context, deps.manga));
      expect(find.text('Titles tracked'), findsOneWidget);
      expect(find.text('Volumes read'), findsOneWidget);
      expect(find.text('18'), findsOneWidget);
      expect(find.text('4.5 / 5'), findsOneWidget);
      expect(find.text('28'), findsOneWidget);
    });

    testWidgets('film trash restores a title', (tester) async {
      await tester.runAsync(() async {
        await deps.film.add(
          ShelfEntry(id: 'f', title: 'Arrival', addedAt: 1, lastUpdated: 1),
        );
        await deps.film.remove('f');
      });
      await sheet(tester, (context) => showTrashSheet(context, deps.film));
      expect(find.text('Arrival'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Restore'));
        await deps.film.settle();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(deps.film.entries.single.title, 'Arrival');
      expect(find.textContaining('Trash is empty'), findsOneWidget);
    });

    testWidgets('film year review lists this year\'s viewings', (tester) async {
      await tester.runAsync(
        () => deps.film.add(
          ShelfEntry(
            id: 'f',
            title: 'Arrival',
            runtime: 116,
            status: 'seen',
            viewings: [Viewing.now()],
            addedAt: 1,
            lastUpdated: 1,
          ),
        ),
      );
      await sheet(tester, (context) => showYearReviewSheet(context, deps.film));
      expect(find.text('Year in review'), findsOneWidget);
      expect(find.text('${DateTime.now().year}'), findsWidgets);
      expect(find.textContaining('Arrival'), findsWidgets);
    });

    testWidgets('cover cropping saves a portrait picture', (tester) async {
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => directory.path,
      );
      final source = File('${directory.path}/source.png');
      String? cropped;
      await tester.runAsync(() async {
        await source.writeAsBytes(
          img.encodePng(img.Image(width: 80, height: 60)),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async => cropped = await Navigator.push<String>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => CoverCropScreen(path: source.path),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Crop cover'), findsOneWidget);
        await tester.tap(find.text('Use cover'));
        for (var i = 0; i < 100 && cropped == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump(const Duration(milliseconds: 20));
        }
        final picture = img.decodePng(await File(cropped!).readAsBytes())!;
        expect((picture.width, picture.height), (720, 1080));
      });
    });

    test(
      'text exports write the chosen file, and cancelling writes nothing',
      () async {
        const channel = MethodChannel('plugins.flutter.io/file_selector');
        String? target = '${directory.path}/export.json';
        messenger.setMockMethodCallHandler(channel, (call) async => target);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        expect(
          await saveTextFile(fileName: 'export.json', content: 'șe ✓'),
          target,
        );
        expect(await File(target).readAsString(), 'șe ✓');
        target = null;
        expect(await saveTextFile(fileName: 'x.json', content: 'x'), isNull);
      },
      skip: !Platform.isWindows,
    );
  });
}
