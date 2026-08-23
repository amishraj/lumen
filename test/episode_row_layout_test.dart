import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lumen/aurora/screens/aurora_series.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/data/sources/tmdb_service.dart';

/// The episode row must survive a phone-width line.
///
/// The regression this guards: on a 360dp screen the row had ~320dp to work
/// with, ~210 of which went to the still and the card's own padding — and the
/// title line then tried to fit a title, an IMDb chip, a WATCHED pill and a
/// download button into what was left. Every fixed-width child in a Row keeps
/// its width, so the line simply ran off the end and painted the yellow-and-
/// black overflow stripe. It only ever showed up on *watched* episodes,
/// because the pill is what tipped it over.
///
/// A layout overflow raises a FlutterError during paint, which the test
/// binding records — so "no exceptions" is a real assertion here, not a
/// tautology.
void main() {
  const episode = Episode(
    id: 'e1',
    title: 'The One With A Rather Long Episode Title Indeed',
    season: 2,
    episode: 11,
    url: 'http://example.invalid/e1',
    plot: 'A long-enough synopsis to run past the two lines the row allows '
        'for it, so the ellipsis path is exercised as well as the happy one.',
    durationSecs: 52 * 60,
  );

  const meta = TmdbEpisode(
    number: 11,
    name: 'The One With A Rather Long Episode Title Indeed',
    overview: 'Another long synopsis, from TMDB this time, which is the one '
        'the row actually prefers when both are present.',
    rating: 8.7,
  );

  Future<void> pumpAt(
    WidgetTester tester,
    Size size, {
    required bool compact,
    required bool watched,
    bool editing = false,
    bool isResume = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(
            // The real gutter the sliver applies at this width.
            padding: EdgeInsets.symmetric(horizontal: compact ? 14 : 20),
            child: debugEpisodeRow(
              episode: episode,
              meta: meta,
              title: episode.title,
              watched: watched,
              isResume: isResume,
              compact: compact,
              editing: editing,
              progress: isResume
                  ? (fraction: 0.42, watched: false, updatedAt: 0)
                  : null,
              // Stands in for _EpisodeDownloadButton, which is the same
              // 30x30 box but needs a ProviderScope and a database.
              downloadAction:
                  editing ? null : const SizedBox(width: 30, height: 30),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  group('compact (phone) row', () {
    for (final width in [320.0, 360.0, 393.0, 430.0]) {
      testWidgets('lays out at ${width.toInt()}dp — watched', (tester) async {
        await pumpAt(tester, Size(width, 800), compact: true, watched: true);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('lays out at 360dp — resuming, in progress', (tester) async {
      await pumpAt(tester, const Size(360, 800),
          compact: true, watched: false, isResume: true);
      expect(tester.takeException(), isNull);
    });

    testWidgets('lays out at 360dp — edit mode, checkbox present',
        (tester) async {
      await pumpAt(tester, const Size(360, 800),
          compact: true, watched: true, editing: true);
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.check_box_rounded), findsOneWidget);
    });

    testWidgets('drops the WATCHED pill — the meta line carries it instead',
        (tester) async {
      await pumpAt(tester, const Size(360, 800), compact: true, watched: true);
      expect(find.text('WATCHED'), findsNothing);
      expect(find.text('Watched'), findsOneWidget);
    });

    testWidgets('gives the description the full row width', (tester) async {
      await pumpAt(tester, const Size(360, 800), compact: true, watched: false);
      final row = tester.getSize(find.byType(SingleChildScrollView));
      final text = tester.getSize(find.text(meta.overview!));
      // Beside the thumbnail it would be ~130dp. Underneath, it gets nearly
      // the whole line — which is the point of the layout change.
      expect(text.width, greaterThan(row.width * 0.8));
    });
  });

  group('wide (10-foot) card', () {
    testWidgets('still lays out at 1280dp — watched', (tester) async {
      await pumpAt(tester, const Size(1280, 800), compact: false, watched: true);
      expect(tester.takeException(), isNull);
      expect(find.text('WATCHED'), findsOneWidget);
    });

    testWidgets('lays out at the 760dp compact boundary', (tester) async {
      await pumpAt(tester, const Size(760, 800), compact: false, watched: true);
      expect(tester.takeException(), isNull);
    });
  });
}
