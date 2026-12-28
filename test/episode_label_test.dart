import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/aurora/player/aurora_player.dart';
import 'package:lumen/data/sources/tmdb_service.dart';
import 'package:lumen/shared/episode_label.dart';

void main() {
  group('episodeName', () {
    String? name(String raw) => episodeName(raw, episode: 2, showTitle: 'Dark');

    test('reads the name out of queue, download and provider shapes', () {
      expect(name('S1E2 · Lies'), 'Lies');
      expect(name('S1 E2 · Lies'), 'Lies');
      expect(name('S1E2 · Dark - S01E02 - Lies'), 'Lies');
      expect(name('S1E2 · Dark 1x02 Lies'), 'Lies');
      expect(name('Lies'), 'Lies');
    });

    test('keeps names that contain numbers, parts and punctuation', () {
      expect(name('S1E2 · The End (1)'), 'The End (1)');
      expect(name('S1E2 · 1984: A Year'), '1984: A Year');
      expect(name('S1E2 · Who Are You?'), 'Who Are You?');
      expect(name('S1E2 · 33'), '33');
    });

    test('keeps non-Latin names', () {
      expect(episodeName('S1E2 · Ложь', episode: 2, showTitle: 'Тьма'), 'Ложь');
    });

    test('is null when the source only restates the show or number', () {
      expect(name('S1E2 · Dark - S01E02'), isNull);
      expect(name('S1E2 · Episode 2'), isNull);
      expect(name('S1E2 · 02'), isNull);
      expect(name('S1E2 · Dark'), isNull);
      expect(name('S1E2'), isNull);
    });
  });

  group('player episode line', () {
    Future<void> pump(WidgetTester tester, Map<int, TmdbEpisode> tmdb,
        {double width = 400}) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tmdbSeasonProvider((title: 'Dark', season: 2))
              .overrideWith((ref) async => tmdb),
        ],
        child: MaterialApp(
          home: Center(
            child: SizedBox(
              width: width,
              child: debugEpisodeLine(
                  showTitle: 'Dark',
                  season: 2,
                  episode: 3,
                  raw: 'S2E3 · Dark - S02E03'),
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    testWidgets('fills in the TMDB name the source lacks', (tester) async {
      await pump(tester, const {3: TmdbEpisode(number: 3, name: 'Ghosts')});
      expect(find.text('S2 E3 · Ghosts'), findsOneWidget);
    });

    testWidgets('shows the numbers alone when nobody knows the name',
        (tester) async {
      await pump(tester, const {});
      expect(find.text('S2 E3'), findsOneWidget);
    });

    testWidgets('a long name fits a narrow phone column', (tester) async {
      await pump(
          tester,
          const {
            3: TmdbEpisode(
                number: 3, name: 'The One With A Rather Long Title Indeed')
          },
          width: 160);
      expect(tester.takeException(), isNull);
    });
  });
}
