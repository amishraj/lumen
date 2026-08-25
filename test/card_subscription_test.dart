import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lumen/aurora/widgets/aurora_cards.dart';
import 'package:lumen/aurora/widgets/aurora_image.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/state/downloads.dart';
import 'package:lumen/state/providers.dart';

/// A shelf of cards must not repaint because some *other* title changed.
///
/// Every card needs three facts about its own title — seen, how far in, is
/// there a copy on the device — and all three live in whole-library providers
/// that are invalidated together: by the account sync, by the Trakt refresh,
/// by every return from the player. Read whole, one of those invalidations
/// rebuilt every card on every mounted page (twice: loading, then data), for
/// a set whose answer for almost every card was identical before and after.
/// On a TV that is the visible churn on Home.
///
/// The assertion is widget identity. A card that rebuilds runs `build` again
/// and therefore constructs a *new* `AuroraImage` object; a card that was
/// never invalidated keeps the exact instance its element already holds. So
/// `identical` before and after is a precise, mechanical statement about
/// whether the card reacted — which is the property `select` buys and a
/// whole-provider watch cannot. (Frame scheduling is no use as a signal here:
/// Riverpod schedules a frame to flush ANY provider change, whether or not a
/// widget is listening to it.)
void main() {
  const one = StreamItem(
    id: 1,
    playlistId: 1,
    kind: StreamKind.movie,
    name: 'Arrival (2016)',
    url: 'http://example.invalid/1',
  );
  const two = StreamItem(
    id: 2,
    playlistId: 1,
    kind: StreamKind.movie,
    name: 'Sicario (2015)',
    url: 'http://example.invalid/2',
  );

  /// The map the fractions provider is standing on, swappable mid-test.
  final fractionSource = StateProvider<Map<int, double>>((_) => {1: 0.4});
  final watchedSource = StateProvider<Set<int>>((_) => <int>{});

  Future<ProviderContainer> pumpShelf(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final container = ProviderContainer(overrides: [
      // Synchronous overrides: the recompute lands in the same turn, so a
      // rebuild (if there is one) is scheduled before the assertion runs.
      progressFractionsProvider
          .overrideWith((ref) => ref.watch(fractionSource)),
      watchedIdsProvider.overrideWith((ref) => ref.watch(watchedSource)),
      downloadedTitleKeysProvider.overrideWithValue(const <String>{}),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Scaffold(
          body: Row(children: [
            AuroraPosterCard(item: one, width: 140, onTap: () {}),
            AuroraPosterCard(item: two, width: 140, onTap: () {}),
          ]),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    return container;
  }

  /// The `AuroraImage` instance card [i] is currently holding. A rebuild
  /// replaces it; no rebuild leaves it untouched.
  Object artOf(WidgetTester tester, int i) => tester.widget(find.descendant(
        of: find.byType(AuroraPosterCard).at(i),
        matching: find.byType(AuroraImage),
      ));

  testWidgets('a card ignores a progress change that is not its own',
      (tester) async {
    final container = await pumpShelf(tester);
    final art1 = artOf(tester, 0);
    final art2 = artOf(tester, 1);

    // A fresh map — different object, different contents — but neither card's
    // own fraction moved. This is what a sync or a Trakt pull looks like.
    container.read(fractionSource.notifier).state = {1: 0.4, 99: 0.87};
    await tester.pumpAndSettle();

    expect(identical(artOf(tester, 0), art1), isTrue,
        reason: 'watching the provider whole rebuilds every card here');
    expect(identical(artOf(tester, 1), art2), isTrue);
  });

  testWidgets('a card does react when its own progress moves', (tester) async {
    final container = await pumpShelf(tester);
    final art1 = artOf(tester, 0);
    final art2 = artOf(tester, 1);

    container.read(fractionSource.notifier).state = {1: 0.75};
    await tester.pumpAndSettle();

    expect(identical(artOf(tester, 0), art1), isFalse,
        reason: 'narrowing the subscription must not make it deaf');
    expect(identical(artOf(tester, 1), art2), isTrue,
        reason: 'and its neighbour still has no reason to move');
  });

  testWidgets('the same goes for the watched set', (tester) async {
    final container = await pumpShelf(tester);
    var art2 = artOf(tester, 1);

    // Someone else's title got marked seen.
    container.read(watchedSource.notifier).state = {404};
    await tester.pumpAndSettle();
    expect(identical(artOf(tester, 1), art2), isTrue);

    // This one did.
    art2 = artOf(tester, 1);
    container.read(watchedSource.notifier).state = {404, 2};
    await tester.pumpAndSettle();
    expect(identical(artOf(tester, 1), art2), isFalse);
  });
}
