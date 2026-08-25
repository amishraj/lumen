import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lumen/aurora/aurora_focus.dart';
import 'package:lumen/shared/input_mode.dart';

/// Opening a show on a TV must land the remote ON the up-next episode.
///
/// It didn't. The page scrolled down to the right episode and stopped there:
/// focus was still on the season chip that autofocused at the top — a scope
/// only ever grants ONE autofocus, and the chips build before the episode
/// list, so the card's own autofocus was dropped every time. The chip was by
/// then a screenful above the viewport, so nothing on screen showed a ring and
/// OK re-picked the season the page was already on. Indistinguishable, from
/// the sofa, from a dead button.
///
/// The list here is virtualised exactly like the real one, so the target card
/// genuinely does not exist on the first frame — which is the other half of
/// the problem, and why the walk has to page down before it can aim.
void main() {
  setUp(() => InputMode.keyboard.value = true); // driving with a remote
  tearDown(() => InputMode.keyboard.value = false);

  const rowH = 120.0;
  const rows = 120;

  Future<void> pumpList(
    WidgetTester tester, {
    required int targetIndex,
    required GlobalKey targetKey,
    required FocusNode targetFocus,
    required FocusNode chipFocus,
  }) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          controller: tester.controller,
          slivers: [
            // Stands in for the season rail: it autofocuses, it is at the top
            // of the page, and it scrolls away.
            SliverToBoxAdapter(
              child: Focus(
                focusNode: chipFocus,
                autofocus: true,
                child: const SizedBox(height: 90, child: Text('Season 2')),
              ),
            ),
            SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, i) => SizedBox(
                  key: i == targetIndex ? targetKey : ValueKey('row-$i'),
                  height: rowH,
                  child: Focus(
                    focusNode: i == targetIndex ? targetFocus : null,
                    child: Text('Episode $i'),
                  ),
                ),
                childCount: rows,
              ),
            ),
          ],
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('the up-next card ends up focused, and on screen',
      (tester) async {
    final targetKey = GlobalKey();
    final targetFocus = FocusNode(debugLabel: 'resume');
    final chipFocus = FocusNode(debugLabel: 'chip');
    addTearDown(targetFocus.dispose);
    addTearDown(chipFocus.dispose);

    await pumpList(tester,
        targetIndex: 74,
        targetKey: targetKey,
        targetFocus: targetFocus,
        chipFocus: chipFocus);

    // What the bug looked like: the chip has the focus, and the card 74 rows
    // down has not even been built.
    expect(chipFocus.hasFocus, isTrue);
    expect(targetKey.currentContext, isNull);

    auroraRevealAndFocus(
      controller: tester.controller,
      target: targetKey,
      focus: targetFocus,
      alive: () => true,
    );
    await tester.pumpAndSettle();

    expect(targetFocus.hasFocus, isTrue,
        reason: 'the remote has to be ON the episode it scrolled to');
    expect(chipFocus.hasFocus, isFalse);

    final card = tester.getRect(find.byKey(targetKey));
    final screen = tester.getRect(find.byType(CustomScrollView));
    expect(card.top, greaterThanOrEqualTo(screen.top - 0.5));
    expect(card.bottom, lessThanOrEqualTo(screen.bottom + 0.5));
  });

  testWidgets('a target already on screen is focused without a walk',
      (tester) async {
    final targetKey = GlobalKey();
    final targetFocus = FocusNode(debugLabel: 'resume');
    final chipFocus = FocusNode(debugLabel: 'chip');
    addTearDown(targetFocus.dispose);
    addTearDown(chipFocus.dispose);

    await pumpList(tester,
        targetIndex: 1,
        targetKey: targetKey,
        targetFocus: targetFocus,
        chipFocus: chipFocus);

    auroraRevealAndFocus(
      controller: tester.controller,
      target: targetKey,
      focus: targetFocus,
      alive: () => true,
    );
    await tester.pumpAndSettle();

    expect(targetFocus.hasFocus, isTrue);
  });

  testWidgets('a page that has moved on keeps its focus', (tester) async {
    final targetKey = GlobalKey();
    final targetFocus = FocusNode(debugLabel: 'resume');
    final chipFocus = FocusNode(debugLabel: 'chip');
    addTearDown(targetFocus.dispose);
    addTearDown(chipFocus.dispose);

    await pumpList(tester,
        targetIndex: 74,
        targetKey: targetKey,
        targetFocus: targetFocus,
        chipFocus: chipFocus);

    // e.g. the user opened the watched editor while the page was scrolling.
    var alive = true;
    auroraRevealAndFocus(
      controller: tester.controller,
      target: targetKey,
      focus: targetFocus,
      alive: () => alive,
    );
    await tester.pump();
    alive = false;
    await tester.pumpAndSettle();

    expect(targetFocus.hasFocus, isFalse);
  });

  /// How many frames the walk spent paging down before the card existed.
  ///
  /// This is the cost that matters: every one of those frames builds — and on
  /// a real page, DECODES the artwork for — a whole viewport of episodes that
  /// nobody will ever look at. Twelve of them is a visible freeze when a show
  /// opens, and a spike of image memory on the boxes least able to absorb one.
  Future<int> stepsToReach(
    WidgetTester tester, {
    required GlobalKey targetKey,
    double? fraction,
    required FocusNode targetFocus,
  }) async {
    auroraRevealAndFocus(
      controller: tester.controller,
      target: targetKey,
      focus: targetFocus,
      alive: () => true,
      fraction: fraction,
    );
    var steps = 0;
    while (targetKey.currentContext == null && steps < 60) {
      await tester.pump();
      steps++;
    }
    await tester.pumpAndSettle();
    return steps;
  }

  testWidgets('the aim collapses a long walk into one jump', (tester) async {
    final blindKey = GlobalKey();
    final blindFocus = FocusNode(debugLabel: 'blind');
    final chipA = FocusNode(debugLabel: 'chipA');
    addTearDown(blindFocus.dispose);
    addTearDown(chipA.dispose);

    // Episode 100 of a 120-episode season: the pathological case, and the one
    // an anime library hits constantly.
    await pumpList(tester,
        targetIndex: 100,
        targetKey: blindKey,
        targetFocus: blindFocus,
        chipFocus: chipA);
    final blind = await stepsToReach(tester,
        targetKey: blindKey, targetFocus: blindFocus);

    final aimedKey = GlobalKey();
    final aimedFocus = FocusNode(debugLabel: 'aimed');
    final chipB = FocusNode(debugLabel: 'chipB');
    addTearDown(aimedFocus.dispose);
    addTearDown(chipB.dispose);

    await pumpList(tester,
        targetIndex: 100,
        targetKey: aimedKey,
        targetFocus: aimedFocus,
        chipFocus: chipB);
    final aimed = await stepsToReach(tester,
        targetKey: aimedKey, fraction: 100 / rows, targetFocus: aimedFocus);

    expect(blind, greaterThan(4),
        reason: 'without an aim this is a walk, one viewport at a time');
    expect(aimed, lessThan(blind),
        reason: 'the aim has to actually save frames, not just exist');
    expect(aimed, lessThanOrEqualTo(3));
    // ...and it still lands, focused and on screen.
    expect(aimedFocus.hasFocus, isTrue);
    final card = tester.getRect(find.byKey(aimedKey));
    final screen = tester.getRect(find.byType(CustomScrollView));
    expect(card.top, greaterThanOrEqualTo(screen.top - 0.5));
    expect(card.bottom, lessThanOrEqualTo(screen.bottom + 0.5));
  });

  testWidgets('an aim that points nowhere useful still lands', (tester) async {
    // A hint is a hint. Aim at the very top for a card near the bottom and the
    // plain walk has to take over from there rather than give up.
    final targetKey = GlobalKey();
    final targetFocus = FocusNode(debugLabel: 'resume');
    final chipFocus = FocusNode(debugLabel: 'chip');
    addTearDown(targetFocus.dispose);
    addTearDown(chipFocus.dispose);

    await pumpList(tester,
        targetIndex: 74,
        targetKey: targetKey,
        targetFocus: targetFocus,
        chipFocus: chipFocus);

    auroraRevealAndFocus(
      controller: tester.controller,
      target: targetKey,
      focus: targetFocus,
      alive: () => true,
      fraction: 0.01,
    );
    await tester.pumpAndSettle();

    expect(targetFocus.hasFocus, isTrue);
  });

  testWidgets('on a touch device the selection is left alone', (tester) async {
    InputMode.keyboard.value = false; // thumbs, not a remote

    final targetKey = GlobalKey();
    final targetFocus = FocusNode(debugLabel: 'resume');
    final chipFocus = FocusNode(debugLabel: 'chip');
    addTearDown(targetFocus.dispose);
    addTearDown(chipFocus.dispose);

    await pumpList(tester,
        targetIndex: 74,
        targetKey: targetKey,
        targetFocus: targetFocus,
        chipFocus: chipFocus);

    auroraRevealAndFocus(
      controller: tester.controller,
      target: targetKey,
      focus: targetFocus,
      alive: () => true,
    );
    await tester.pumpAndSettle();

    // Still scrolled there — just not focused.
    expect(targetKey.currentContext, isNotNull);
    expect(targetFocus.hasFocus, isFalse);
  });
}

/// One controller per test, disposed with it.
extension on WidgetTester {
  static final _controllers = Expando<ScrollController>();

  ScrollController get controller {
    final existing = _controllers[this];
    if (existing != null) return existing;
    final made = ScrollController();
    _controllers[this] = made;
    addTearDown(made.dispose);
    return made;
  }
}
