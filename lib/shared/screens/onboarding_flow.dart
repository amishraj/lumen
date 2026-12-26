import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../aurora/aurora_theme.dart';
import '../../aurora/screens/aurora_account.dart';
import '../../state/providers.dart';
import '../../state/sync_providers.dart';
import 'add_source_screen.dart';

/// Fresh-install onboarding: sign in (everything restores from the account)
/// or set up manually. Signing in pulls `src` docs → playlists fill → the
/// boot router leaves this screen on its own (same handoff shape the vault
/// restore uses).
///
/// The state that needs saying out loud is that handoff FAILING. This screen
/// used to look byte-for-byte identical before and after a successful sign-in,
/// so a device that signed in and received nothing was indistinguishable from
/// one that had never signed in at all — it reads as a hung app rather than as
/// an empty inbox, and it leaves the user with no move to make.
///
/// Signed in and still here means one of exactly two things, and the screen
/// should not pretend to know which: either nothing has arrived yet (retry the
/// pull — by far the more likely, since most accounts do carry a source), or
/// the account genuinely has none (add one). Both are offered.
class OnboardingFlow extends ConsumerStatefulWidget {
  const OnboardingFlow({super.key});

  @override
  ConsumerState<OnboardingFlow> createState() => _OnboardingFlowState();
}

class _OnboardingFlowState extends ConsumerState<OnboardingFlow> {
  String? _status;
  bool _busy = false;

  /// Re-pull the whole account. Resets the sync cursor, which is what makes
  /// this different from "Sync now": it asks for the account's complete
  /// current state rather than the changes since wherever this device thinks
  /// it got to.
  Future<void> _repull() async {
    setState(() {
      _busy = true;
      _status = 'Checking your account…';
    });
    try {
      final sync = await ref.read(syncServiceProvider.future);
      await sync.repullEverything();
      ref.invalidate(playlistsProvider);
      final repo = await ref.read(repositoryProvider.future);
      final n = (await repo.playlists()).length;
      if (!mounted) return;
      // n > 0 → LumenRoot swaps this screen out on the next frame and this
      // status is never seen; the message is for the case where it doesn't.
      setState(() {
        _busy = false;
        _status = n > 0
            ? 'Found $n source${n == 1 ? '' : 's'} — opening…'
            : 'Nothing came back. This account has no source saved on it yet.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = "Couldn't reach the server. Check your connection.";
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // The account sync may have just delivered sources — when playlists land,
    // LumenRoot swaps this screen out; nothing to do here but offer paths.
    ref.listen(lumenSignedInProvider, (_, next) {
      if (next.valueOrNull == true) ref.invalidate(playlistsProvider);
    });
    final signedIn = ref.watch(lumenSignedInProvider).valueOrNull ?? false;

    return Scaffold(
      backgroundColor: const Color(0xFF06070B),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ShaderMask(
                      shaderCallback: (r) => Aurora.gradient.createShader(r),
                      child: const Text('lumen',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: 44,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -1.2,
                              color: Colors.white)),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      signedIn
                          ? "You're signed in, but no source has reached this "
                              'device yet.'
                          : 'Welcome. Sign in and everything follows you —\n'
                              'sources, keys, progress, favorites.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          color: Color(0xFF8B93A7), height: 1.5),
                    ),
                    const SizedBox(height: 32),
                    if (signedIn) ...[
                      SizedBox(
                        height: 54,
                        child: FilledButton.icon(
                          autofocus: true,
                          icon: _busy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2, color: Colors.white))
                              : const Icon(Icons.cloud_download_outlined),
                          label: const Text('Re-pull my account'),
                          onPressed: _busy ? null : _repull,
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 54,
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.playlist_add_rounded),
                          label: const Text('Add a source'),
                          onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                  builder: (_) => const AddSourceScreen(firstRun: true))),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextButton(
                        onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                                builder: (_) => const AuroraAccountScreen())),
                        child: const Text('Account'),
                      ),
                    ] else ...[
                      SizedBox(
                        height: 54,
                        child: FilledButton.icon(
                          autofocus: true,
                          icon: const Icon(Icons.person_rounded),
                          label: const Text('Sign in to your Lumen account'),
                          onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                  builder: (_) => const AuroraAccountScreen())),
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 54,
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.playlist_add_rounded),
                          label: const Text('Set up manually'),
                          onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                  builder: (_) => const AddSourceScreen(firstRun: true))),
                        ),
                      ),
                    ],
                    if (_status != null) ...[
                      const SizedBox(height: 18),
                      Text(_status!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              color: Color(0xFF8B93A7),
                              fontSize: 13,
                              height: 1.4)),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
