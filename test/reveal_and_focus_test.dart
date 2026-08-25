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
