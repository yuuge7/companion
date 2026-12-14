import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:companion/books/models/book.dart';
import 'package:companion/books/models/reading_session.dart';
import 'package:companion/books/screens/add_edit_book_screen.dart';
import 'package:companion/books/screens/book_detail_screen.dart';
import 'package:companion/books/services/book_lookup.dart';
import 'package:companion/books/services/library_model.dart';
import 'package:companion/books/services/storage_service.dart';
import 'package:companion/books/services/theme_notifier.dart';
import 'package:companion/books/widgets/read_format_fields.dart';
import 'package:companion/core/app_frame.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/reading_flow.dart';

Book _reading({int page = 40}) => Book(
  id: 'a',
  title: 'Alpha',
  totalPages: 100,
  status: BookStatus.reading,
  sessions: [
    ReadingSession(
      id: 's',
      startDate: DateTime(2026, 1, 1),
      format: BookFormat.paperback,
      totalLength: 100,
      currentPage: page,
    ),
  ],
);

Future<void> _save(WidgetTester tester) async {
  final save = find.byKey(const ValueKey('save-book'));
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  await reveal(tester, save);
  await tester.tap(save);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(LibraryModel.platform, (_) async => null);
  });

  group('library model', () {
    late MemoryStorage storage;
    late LibraryModel model;
    setUp(() async {
      storage = MemoryStorage();
      model = LibraryModel(storage: storage);
      await model.load();
    });
    tearDown(() => model.dispose());

    test(
      'A current read removed by a move to To Read can be put back',
      () async {
        final book = Book(id: 'b', title: 'B', totalPages: 100);
        await model.addBook(book);
        await model.addBook(Book(id: 'c', title: 'C'));
        await model.startReading(book);
        await model.updatePage(book, 30);
        expect(
          model.currentReadsRemovedBy(['b', 'c'], BookStatus.onHold),
          isEmpty,
        );
        final previous = model.currentReadsRemovedBy([
          'b',
          'c',
        ], BookStatus.toRead);
        expect(previous.map((b) => b.id), ['b']);
        expect(await model.bulk(['b', 'c'], status: BookStatus.toRead), isTrue);
        expect(model.byId('b')!.openSession, isNull);
        expect(await model.putBack(previous), isTrue);
        final restored = model.byId('b')!;
        expect(restored.status, BookStatus.reading);
        expect(restored.openSession!.currentPage, 30);
        expect(restored.openSession!.progress.single.page, 30);
        expect(model.byId('c')!.status, BookStatus.toRead);
        expect(
          storage.saved.firstWhere((b) => b.id == 'b').openSession,
          isNotNull,
        );
      },
    );

    test('Restoring waits its turn and later changes wait for it', () async {
      final first = model.addBook(Book(id: 'a', title: 'A'));
      final restore = model.restoreCompanion(
        ImportData([Book(id: 'r', title: 'Restored')]),
      );
      final after = model.addBook(Book(id: 'b', title: 'B'));
      await Future.wait<Object?>([first, restore, after]);
      expect(model.books.map((b) => b.id), ['r', 'b']);
      expect(storage.saved.map((b) => b.id), ['r', 'b']);
    });

    test(
      'A failed restore reaches the caller and does not block later saves',
      () async {
        final bad = Book(id: 'x', title: 'X');
        await expectLater(
          model.restoreCompanion(ImportData([bad, bad])),
          throwsA(isA<LibraryFormatException>()),
        );
        expect(await model.addBook(Book(id: 'a', title: 'A')), isTrue);
        expect(model.books.single.id, 'a');
      },
    );
  });

  test('Legacy reads keep their own length and only gain a format', () {
    final book = Book(
      id: 'b',
      title: 'B',
      totalPages: 320,
      sessions: [
        ReadingSession(
          id: 'kept',
          startDate: DateTime(2020),
          endDate: DateTime(2020, 2),
          currentPage: 300,
          totalLength: 300,
        ),
        ReadingSession(
          id: 'filled',
          startDate: DateTime(2021),
          endDate: DateTime(2021, 2),
          currentPage: 320,
        ),
      ],
    );
    expect(book.sessions.first.format, BookFormat.paperback);
    expect(book.sessions.first.totalLength, 300);
    expect(book.sessions.last.format, BookFormat.paperback);
    expect(book.sessions.last.totalLength, 320);
  });

  test('An unreadable cover does not lock the library', () async {
    final directory = await Directory.systemTemp.createTemp('book-audit-');
    addTearDown(() => directory.delete(recursive: true));
    final storage = StorageService(directory: directory);
    final junk = File('${directory.path}/junk.png')
      ..writeAsStringSync('not an image');
    await storage.saveBooks([
      Book(id: 'a', title: 'A', coverImagePath: junk.path),
      Book(id: 'b', title: 'B'),
    ]);
    final saved = await storage.file('books.json');
    final before = await saved.readAsString();
    final books = await storage.loadBooks();
    expect(books.map((b) => b.id), ['a', 'b']);
    expect(books.first.coverImagePath, junk.path);
    expect(await saved.readAsString(), before);
  });

  test(
    'One unknown setting falls back alone and is not saved over the rest',
    () async {
      final storage = MemoryStorage()
        ..settings = {
          'theme': 'auto',
          'defaultPrecision': 'roughly',
          'goalTarget': 30,
          'goalYear': 2027,
          'goalUnit': 'pages',
        };
      final prefs = ThemeNotifier(storage: storage);
      addTearDown(prefs.dispose);
      await prefs.load();
      expect(prefs.error, isNull);
      expect(prefs.mode, ThemeMode.system);
      expect(prefs.defaultPrecision, DatePrecision.exact);
      expect(prefs.goalTarget, 30);
      expect(prefs.goalYear, 2027);
      expect(prefs.goalUnit, 'pages');
      expect(await prefs.update({'dynamicColor': true}), isTrue);
      expect(storage.settings['goalTarget'], 30);
      expect(storage.settings['goalYear'], 2027);

      storage.settings = {
        'theme': 5,
        'goalTarget': 0,
        'goalYear': 50,
        'goalUnit': 'chapters',
      };
      await prefs.load();
      expect(prefs.mode, ThemeMode.system);
      expect(prefs.goalTarget, 12);
      expect(prefs.goalYear, DateTime.now().year);
      expect(prefs.goalUnit, 'books');
    },
  );

  test('Very long digit runs are not read as lengths', () {
    const digits = '99999999999999999999999';
    expect(parseReadLength(BookFormat.paperback, digits), isNull);
    expect(parseReadLength(BookFormat.audiobook, '$digits:30'), isNull);
    expect(parseReadLength(BookFormat.audiobook, '2:30'), 150);
  });

  test('Goodreads CSV text keeps a BOM out and falls back from UTF-8', () {
    expect(
      StorageService.decodeCsvText([0xEF, 0xBB, 0xBF, ...utf8.encode('Tï')]),
      'Tï',
    );
    // "Café" as saved by Windows-1252 spreadsheet apps.
    expect(StorageService.decodeCsvText([0x43, 0x61, 0x66, 0xE9]), 'Café');
  });

  test('Lookup tolerates odd field types and drops missing names', () async {
    final lookup = BookLookup(
      fetch: (uri) async => Uint8List.fromList(
        utf8.encode(
          jsonEncode(
            uri.path == '/search.json'
                ? {
                    'docs': [
                      {
                        'title': 5,
                        'author_name': ['A'],
                      },
                      {
                        'title': 'Kept',
                        'author_name': 'not a list',
                        'edition_key': [1],
                      },
                      'junk',
                    ],
                  }
                : {
                    'ISBN:9780140328721': {
                      'title': 'Fox',
                      'authors': [
                        {'name': null},
                        {'name': 'Roald Dahl'},
                        'Someone',
                      ],
                      'identifiers': {
                        'isbn_13': [9780140328721],
                        'isbn_10': ['0140328726'],
                      },
                      'publishers': [
                        {'name': 3},
                      ],
                      'publish_date': 1988,
                      'number_of_pages': '96',
                      'cover': 'x',
                    },
                  },
          ),
        ),
      ),
    );
    final found = (await lookup.search('fox')).single;
    expect(found.title, 'Kept');
    expect(found.author, '');
    expect(found.edition, '');
    final edition = (await lookup.search('978-0-14-032872-1')).single;
    expect(edition.title, 'Fox');
    expect(edition.author, 'Roald Dahl, Someone');
    expect(edition.isbn, '0140328726');
    expect(edition.publisher, '');
    expect(edition.year, isNull);
    expect(edition.pages, isNull);
    expect(edition.coverUrl, '');
  });

  testWidgets('Editing total pages carries the new length to the open read', (
    tester,
  ) async {
    final library = LibraryModel(
      storage: MemoryStorage()..saved = [_reading()],
    );
    await library.load();
    await tester.pumpWidget(
      CompanionFrame(
        library: library,
        settings: TestSettings(),
        home: AddEditBookScreen(book: library.books.single),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('field-Total pages')),
      '30',
    );
    await _save(tester);
    expect(find.textContaining('Your current read is at 40.'), findsOneWidget);
    expect(library.books.single.openSession!.totalLength, 100);
    await tester.enterText(
      find.byKey(const ValueKey('field-Total pages')),
      '250',
    );
    await _save(tester);
    await waitFor(
      tester,
      () => library.books.single.openSession!.totalLength == 250,
    );
    expect(library.books.single.progressTotal, 250);
    expect(library.books.single.openSession!.currentPage, 40);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'The editor asks before a move to To Read drops the current read',
    (tester) async {
      final library = LibraryModel(
        storage: MemoryStorage()..saved = [_reading()],
      );
      await library.load();
      await tester.pumpWidget(
        CompanionFrame(
          library: library,
          settings: TestSettings(),
          home: AddEditBookScreen(book: library.books.single),
        ),
      );
      await tester.pumpAndSettle();
      final shelf = find.byType(DropdownButtonFormField<BookStatus>);
      await reveal(tester, shelf);
      await tester.tap(shelf);
      await tester.pumpAndSettle();
      await tester.tap(find.text('To Read').last);
      await tester.pumpAndSettle();
      await _save(tester);
      expect(find.text('Move to To Read?'), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Cancel'),
        ),
      );
      await tester.pumpAndSettle();
      expect(library.books.single.openSession, isNotNull);
      await _save(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Move to To Read'));
      await tester.pumpAndSettle();
      await waitFor(tester, () => library.books.single.openSession == null);
      expect(library.books.single.status, BookStatus.toRead);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('A page number too long to read says so', (tester) async {
    final library = LibraryModel(
      storage: MemoryStorage()..saved = [_reading()],
    );
    await library.load();
    await tester.pumpWidget(
      CompanionFrame(
        library: library,
        settings: TestSettings(),
        home: const BookDetailScreen(bookId: 'a', updateProgress: true),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('progress-input')),
      '99999999999999999999999',
    );
    await tester.tap(find.text('Save page'));
    await tester.pumpAndSettle();
    expect(find.text('That number is too large.'), findsOneWidget);
    expect(library.books.single.openSession!.currentPage, 40);
    expect(tester.takeException(), isNull);
  });
}
