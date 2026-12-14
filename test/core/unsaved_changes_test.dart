import 'package:companion/anime/anime_entry.dart';
import 'package:companion/anime/anime_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<List<AnimeEntry?>> openEditor(WidgetTester tester) async {
    final results = <AnimeEntry?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => results.add(
              await Navigator.push<AnimeEntry>(
                context,
                MaterialPageRoute(builder: (_) => const AnimeEditor()),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return results;
  }

  testWidgets('Back on an untouched editor closes it at once', (tester) async {
    await openEditor(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(AnimeEditor), findsNothing);
  });

  testWidgets('Back after typing asks before discarding', (tester) async {
    await openEditor(tester);
    await tester.enterText(find.byType(TextFormField).first, 'Typed title');
    await tester.pump();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);

    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(find.text('Typed title'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.byType(AnimeEditor), findsNothing);
  });

  testWidgets('saving an edited form is never blocked', (tester) async {
    final results = await openEditor(tester);
    await tester.enterText(find.byType(TextFormField).first, 'Saved title');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsNothing);
    expect(find.byType(AnimeEditor), findsNothing);
    expect(results.single?.title, 'Saved title');
  });
}
