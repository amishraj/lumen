import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lumen/aurora/screens/aurora_series.dart';
import 'package:lumen/data/models/models.dart';

/// The resume bar on an episode still has to have a height.
///
/// It didn't. The fill was a childless `DecoratedBox` inside a
/// `FractionallySizedBox` that was given a `widthFactor` and nothing else,
/// sitting in a `Stack` — and a Stack hands its non-positioned children LOOSE
/// constraints, a `FractionallySizedBox` only tightens the axis it was given a
/// factor for, and a childless `DecoratedBox` collapses to the smallest size
/// its constraints allow. So the bar laid out at the right width and ZERO
/// pixels tall: "42% watched" was written above a track that never filled.
///
/// The same shape appears on the detail screen's resume bar and in the
/// player's brightness rail, where it cost the level indicator entirely.
void main() {
  const episode = Episode(
    id: 'e1',
    title: 'Ozymandias',
    season: 5,
    episode: 14,
    url: 'http://example.invalid/e1',
    durationSecs: 48 * 60,
  );

  Future<void> pump(WidgetTester tester, double fraction) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: debugEpisodeRow(
            episode: episode,
            title: episode.title,
            progress: (fraction: fraction, watched: false, updatedAt: 0),
          ),
        ),
      ),
    ));
  }

  testWidgets('the resume fill is painted, at the fraction watched',
      (tester) async {
    await pump(tester, 0.42);

    final fill = find.byType(FractionallySizedBox);
    expect(fill, findsOneWidget);

    final bar = tester.getSize(fill);
    final track = tester.getSize(find.ancestor(
      of: fill,
      matching: find.byType(Stack),
    ).first);

    expect(bar.height, greaterThan(0),
        reason: 'a zero-height fill is the bug: no progress ever shows');
    expect(bar.height, track.height);
    expect(bar.width, closeTo(track.width * 0.42, 0.5));
  });

  testWidgets('a barely-started episode still shows a sliver', (tester) async {
    await pump(tester, 0.05);
    final bar = tester.getSize(find.byType(FractionallySizedBox));
    expect(bar.height, greaterThan(0));
    expect(bar.width, greaterThan(0));
  });
}
