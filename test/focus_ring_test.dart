import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lumen/aurora/widgets/aurora_buttons.dart';

/// The focus ring has to trace the button it is on.
///
/// [AuroraFocusable] drew every ring as a rounded rectangle, so a circular
/// button got a ring described by a corner radius — 40, which happens to read
/// as round on a 40px chip and as a visible squircle on the player's 86px
/// play/pause button. The ring and the button disagreed about their own shape,
/// which is exactly the "not a perfect overlap" you can see at a glance.
void main() {
  Future<Rect> pumpButton(WidgetTester tester, double size) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: AuroraIconButton(
            icon: Icons.play_arrow_rounded,
            size: size,
            onPressed: () {},
          ),
        ),
      ),
    ));
    return tester.getRect(find.byType(AuroraIconButton));
  }

  /// The ring is the OUTER of the two animated containers (it wraps the glass
  /// button), and tree order is depth-first.
  AnimatedContainer ring(WidgetTester tester) =>
      tester.widget<AnimatedContainer>(find.byType(AnimatedContainer).first);

  AnimatedContainer button(WidgetTester tester) =>
      tester.widget<AnimatedContainer>(find.byType(AnimatedContainer).last);

  testWidgets('a round button gets a round ring, not a rounded square',
      (tester) async {
    await pumpButton(tester, 42); // the player's play/pause

    final ringBox = ring(tester).decoration! as BoxDecoration;
    final buttonBox = button(tester).decoration! as BoxDecoration;

    expect(buttonBox.shape, BoxShape.circle, reason: 'the button is a circle');
    expect(ringBox.shape, BoxShape.circle,
        reason: 'so the ring has to be one too, at any size');
    expect(ringBox.borderRadius, isNull,
        reason: 'a corner radius can only match a circle at one size');
  });

  testWidgets('ring and button stay concentric across sizes', (tester) async {
    for (final size in [20.0, 26.0, 42.0]) {
      await pumpButton(tester, size);
      final r = tester.getRect(find.byType(AnimatedContainer).first);
      final b = tester.getRect(find.byType(AnimatedContainer).last);

      expect(r.center.dx, closeTo(b.center.dx, 0.01));
      expect(r.center.dy, closeTo(b.center.dy, 0.01));
      // Square boxes both, so "circle" is a real circle and not an ellipse.
      expect(r.width, closeTo(r.height, 0.01));
      expect(b.width, closeTo(b.height, 0.01));
      // The ring sits just outside the button, evenly on every side.
      expect(r.width - b.width, closeTo(4.8, 0.01)); // 2 × the 2.4px border
    }
  });
}
