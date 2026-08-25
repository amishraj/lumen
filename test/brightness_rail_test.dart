import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/aurora/player/aurora_player.dart';

/// The phone brightness control, pinned on the two things that were wrong
/// with it.
///
/// 1. The level was invisible. The fill lived in a `FractionallySizedBox` that
///    was given a `heightFactor` and no `widthFactor` — and a
///    `FractionallySizedBox` only tightens the axis it is given a factor for,
///    while a childless `DecoratedBox` takes the smallest size its constraints
///    allow. So the fill laid out the right height and ZERO width, and the
///    only thing that ever moved was the knob on top of it.
///
/// 2. It has to track the finger continuously. A relative drag maps travel to
///    level, and every intermediate position must be handed on — the screen
///    catching up in lumps at round percentages is the symptom of dropping
///    them.
void main() {
  Future<void> pump(
    WidgetTester tester,
    ValueNotifier<double> level,
    List<double> seen, {
    Size size = const Size(932, 430), // a 16 Pro Max, landscape
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        backgroundColor: Colors.black,
        body: Align(
          alignment: Alignment.centerLeft,
          child: debugBrightnessRail(
            brightness: level,
            onChanged: (v) {
              seen.add(v);
              level.value = v;
            },
          ),
        ),
      ),
    ));
  }

  /// The white fill inside the capsule — the only readout the control has.
  /// (A `FractionallySizedBox` reports the size of its constrained child, so
  /// it is the fill, not the capsule.)
  Finder fill() => find.descendant(
        of: find.byType(FractionallySizedBox),
        matching: find.byType(DecoratedBox),
      );

  /// The glass capsule itself: the innermost Align is the one the capsule
  /// wraps its fill in, and it is laid out to the capsule's full box.
  Finder capsule() => find
      .ancestor(of: find.byType(FractionallySizedBox), matching: find.byType(Align))
      .first;

  testWidgets('the fill is actually painted, at the width of the capsule',
      (tester) async {
    final level = ValueNotifier<double>(0.5);
    addTearDown(level.dispose);
    await pump(tester, level, []);

    final box = tester.getSize(capsule());
    final bar = tester.getSize(fill());

    expect(bar.width, greaterThan(0),
        reason: 'a zero-wide fill is the bug: nothing shows the level');
    expect(bar.width, box.width);
    expect(bar.height, closeTo(box.height * 0.5, 0.5));
  });

  testWidgets('the fill tracks the level', (tester) async {
    final level = ValueNotifier<double>(0.2);
    addTearDown(level.dispose);
    await pump(tester, level, []);

    final boxH = tester.getSize(capsule()).height;
    expect(tester.getSize(fill()).height, closeTo(boxH * 0.2, 0.5));

    level.value = 0.9;
    await tester.pump();
    expect(tester.getSize(fill()).height, closeTo(boxH * 0.9, 0.5));
  });

  testWidgets('a drag reports every intermediate level, not just round ones',
      (tester) async {
    final level = ValueNotifier<double>(0.5);
    addTearDown(level.dispose);
    final seen = <double>[];
    await pump(tester, level, seen);

    final gesture = await tester.startGesture(tester.getCenter(capsule()));
    // Clear the framework's drag slop first, so what follows is all real
    // dragging and the count below means what it says.
    await gesture.moveBy(const Offset(0, -kTouchSlop - 4));
    await tester.pump();
    seen.clear();

    // Twelve small upward steps — a real thumb, not one teleport.
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(0, -3));
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(seen.length, 12,
        reason: 'every move must reach the platform, or the screen lags');
    expect(seen.toSet().length, seen.length,
        reason: 'no two steps should report the same level');
    // Up brightens, monotonically.
    for (var i = 1; i < seen.length; i++) {
      expect(seen[i], greaterThan(seen[i - 1]));
    }
    expect(level.value, greaterThan(0.5));
  });

  testWidgets('a drag is relative — it never teleports to the finger',
      (tester) async {
    final level = ValueNotifier<double>(0.5);
    addTearDown(level.dispose);
    final seen = <double>[];
    await pump(tester, level, seen);

    // Drag from near the TOP of the capsule. An absolute control would slam
    // the level to ~100% the moment the finger lands there; a relative one
    // moves from where the level already was, by how far the finger travelled.
    final box = tester.getRect(capsule());
    final gesture =
        await tester.startGesture(Offset(box.center.dx, box.top + 6));
    // Two moves: the first only clears the drag slop (Flutter discards that
    // travel), the second is the drag proper.
    await gesture.moveBy(const Offset(0, -kTouchSlop - 2));
    await tester.pump();
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(level.value, lessThan(0.8),
        reason: 'starting the drag high up must not jump the level up there');
    expect(level.value, greaterThan(0.5), reason: 'up brightens');
  });
}
