import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/sources/realdebrid_service.dart';
import 'package:lumen/data/sources/trakt_service.dart';
import 'package:lumen/shared/screens/add_source_screen.dart';
import 'package:lumen/shared/screens/onboarding_flow.dart';
import 'package:lumen/shared/screens/setup_accounts_screen.dart';
import 'package:lumen/state/sync_providers.dart';

/// A new account has no source, so onboarding is the only screen it can reach.
/// Onboarding PUSHES the add-source screen, and that screen used to treat
/// "pushed" as "opened from Settings" and skip the chooser — leaving a
/// Real-Debrid-only user with an IPTV form and no way forward.
void main() {
  Future<void> pump(WidgetTester tester, Widget home,
      {bool signedIn = true, bool rd = false}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        lumenSignedInProvider.overrideWith((ref) async => signedIn),
        rdEnabledProvider.overrideWith((ref) async => rd),
        traktConnectedProvider.overrideWith((ref) async => false),
      ],
      child: MaterialApp(home: home),
    ));
    await tester.pumpAndSettle();
  }

  for (final (signedIn, button) in [
    (true, 'Add a source'),
    (false, 'Set up manually'),
  ]) {
    testWidgets('onboarding "$button" offers Real-Debrid', (tester) async {
      await pump(tester, const OnboardingFlow(), signedIn: signedIn);
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();

      expect(find.text('Real-Debrid'), findsOneWidget);
      expect(find.text('My IPTV provider'), findsOneWidget);
      expect(find.text('IPTV + Real-Debrid'), findsOneWidget);

      await tester.tap(find.text('Real-Debrid'));
      await tester.pumpAndSettle();
      expect(find.text('Connect Real-Debrid (enter a code)'), findsOneWidget);
      expect(find.textContaining('TMDB'), findsNothing);

      // Back returns to the chooser, not out of setup.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('How will you watch?'), findsOneWidget);
    });
  }

  testWidgets('Real-Debrid linked elsewhere unlocks Start watching',
      (tester) async {
    await pump(tester, const AddSourceScreen(firstRun: true), rd: true);
    await tester.tap(find.text('Real-Debrid'));
    await tester.pumpAndSettle();
    expect(find.text('Start watching'), findsOneWidget);
  });

  testWidgets('from Settings, the source form opens directly', (tester) async {
    await pump(tester, const AddSourceScreen());
    expect(find.text('How will you watch?'), findsNothing);
    expect(find.text('M3U URL'), findsOneWidget);
  });

  testWidgets('the accounts step never asks for a metadata key',
      (tester) async {
    await pump(tester, const SetupAccountsScreen());
    expect(find.text('Connect Trakt'), findsOneWidget);
    expect(find.text('Connect Real-Debrid'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('TMDB'), findsNothing);
  });
}
