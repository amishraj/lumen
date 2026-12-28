import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/shared/smooth_scroll.dart';

void main() {
  const frame = Duration(microseconds: 8333); // 120 Hz

  Future<SmoothScrollController> pumpList(WidgetTester tester) async {
    final controller = SmoothScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ListView.builder(
        controller: controller,
        itemExtent: 100,
        itemCount: 1000,
        itemBuilder: (_, i) => Text('$i'),
      ),
    ));
    return controller;
  }

  Future<void> notch(WidgetTester tester, double dy) {
    final mouse = TestPointer(1, PointerDeviceKind.mouse)
      ..hover(const Offset(200, 200));
    return tester.sendEventToBinding(mouse.scroll(Offset(0, dy)));
  }

  for (final every in [1, 2, 4]) {
    testWidgets('a wheel event every $every frame(s) never stalls the page',
        (tester) async {
      final controller = await pumpList(tester);
      await notch(tester, 100);
      await tester.pump(frame); // the glide's own first tick

      var last = controller.offset;
      for (var f = 0; f < 32; f++) {
        if (f % every == 0) await notch(tester, 100);
        await tester.pump(frame);
        expect(controller.offset, greaterThan(last), reason: 'frame $f');
        last = controller.offset;
      }
      await tester.pumpAndSettle();
      expect(controller.offset, 100 * (1 + (32 / every).ceil()));
    });
  }

  testWidgets('one notch glides and lands exactly', (tester) async {
    final controller = await pumpList(tester);
    await notch(tester, 100);
    await tester.pump(frame);
    await tester.pump(frame);
    expect(controller.offset, inExclusiveRange(0, 100));
    await tester.pumpAndSettle();
    expect(controller.offset, 100);
  });

  testWidgets('stops at the edge, and reverses from where it is heading',
      (tester) async {
    final controller = await pumpList(tester);
    await notch(tester, -100);
    await tester.pumpAndSettle();
    expect(controller.offset, 0);

    await notch(tester, 300);
    await tester.pump(frame);
    await tester.pump(frame);
    await notch(tester, -100);
    await tester.pumpAndSettle();
    expect(controller.offset, 200);
  });

  testWidgets('jumpTo cancels the glide', (tester) async {
    final controller = await pumpList(tester);
    await notch(tester, 500);
    await tester.pump(frame);
    await tester.pump(frame);
    controller.jumpTo(5000);
    await tester.pumpAndSettle();
    expect(controller.offset, 5000);
  });

  testWidgets('a display change mid-glide does not strand it', (tester) async {
    final controller = SmoothScrollController();
    addTearDown(controller.dispose);
    Widget list(double dpr) => MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(devicePixelRatio: dpr),
            child: ListView.builder(
              controller: controller,
              itemExtent: 100,
              itemCount: 1000,
              itemBuilder: (_, i) => Text('$i'),
            ),
          ),
        );
    await tester.pumpWidget(list(1));
    await notch(tester, 300);
    await tester.pump(frame);
    await tester.pump(frame);
    await tester.pumpWidget(list(2)); // Scrollable swaps its position object
    await tester.pumpAndSettle(frame, EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5));
    expect(controller.offset, 300);
  });
}
