import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../main.dart' show rootNavigatorKey;
import '../../state/providers.dart';
import 'aurora_player.dart';

/// In-app picture-in-picture, YouTube-style: minimize the player to a
/// draggable floating card and keep watching while you browse; tap to expand,
/// ✕ to stop.
///
/// Why in-app rather than OS-level PiP: video here is rendered by libmpv
/// through media_kit's own texture — there is no AVPlayerLayer for
/// AVPictureInPictureController to adopt, on iOS or macOS. Feeding mpv frames
/// into a sample-buffer layer is a large native pipeline with real failure
/// modes; the in-app miniplayer delivers the actual behaviour wanted
/// (keep watching while doing something else in Lumen) with none of them.
///
/// The mechanism is a GlobalKey reparent. The full player screen's State —
/// its libmpv session, progress checkpoints, Trakt scrobble, subtitle pick,
/// everything — must survive the move, so the SAME widget (same GlobalKey) is
/// re-homed from the route into an overlay above the Navigator in a single
/// frame. Nothing restarts, because nothing was rebuilt from scratch: the
/// screen simply finds itself rendering its mini face (see
/// [MiniPlayerScope]) somewhere else in the tree.

/// Tells the (reparented) player screen which face to wear.
class MiniPlayerScope extends InheritedWidget {
  const MiniPlayerScope({super.key, required this.mini, required super.child});

  final bool mini;

  /// False when absent, so a player pushed by a path that never minimizes
  /// behaves exactly as before this feature existed.
  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<MiniPlayerScope>()
          ?.mini ??
      false;

  @override
  bool updateShouldNotify(MiniPlayerScope old) => old.mini != mini;
}

/// The minimized session: the live, GlobalKey'd player screen widget.
class MiniSession {
  const MiniSession({required this.screen});
  final AuroraPlayerScreen screen;
}

final miniPlayerProvider = StateProvider<MiniSession?>((ref) => null);

/// The one way to open the full-screen player. Attaches the GlobalKey that
/// makes minimizing possible (a keyless screen cannot be reparented without
/// losing its state — i.e. restarting playback), and ends any session already
/// floating: one pipeline, one video.
///
/// The key is created HERE, outside the route builder — builders re-run on
/// dependency changes, and a key minted inside one would be a fresh identity
/// per rebuild, discarding the player's state mid-session.
Future<void> pushAuroraPlayer(
  BuildContext context,
  WidgetRef ref,
  AuroraPlayerScreen Function(Key key) build,
) {
  closeMiniPlayer(ref);
  final screen = build(GlobalKey(debugLabel: 'aurora-player'));
  return Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => MiniPlayerScope(mini: false, child: screen),
  ));
}

/// Called by the player screen itself: swap the route for the floating card.
/// Provider write and route removal land in the same frame, which is what
/// makes the GlobalKey move a reparent instead of a dispose+rebuild.
void minimizeAuroraPlayer(
    WidgetRef ref, BuildContext context, AuroraPlayerScreen screen) {
  final route = ModalRoute.of(context);
  if (route == null) return;
  ref.read(miniPlayerProvider.notifier).state = MiniSession(screen: screen);
  Navigator.of(context).removeRoute(route);
}

/// Bring the floating session back to full screen. Zero-duration route: the
/// overlay releases the GlobalKey and the new route claims it in one frame —
/// any transition would mean two frames where both hold it, which is the one
/// thing GlobalKey forbids.
void expandMiniPlayer(WidgetRef ref) {
  final s = ref.read(miniPlayerProvider);
  if (s == null) return;
  ref.read(miniPlayerProvider.notifier).state = null;
  final route = PageRouteBuilder<void>(
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    opaque: true,
    pageBuilder: (_, __, ___) =>
        MiniPlayerScope(mini: false, child: s.screen),
  );
  rootNavigatorKey.currentState?.push(route).then((_) {
    _refreshAfterPlayback(ref);
  });
}

/// End the floating session. Unmounting the screen runs its normal dispose —
/// final progress checkpoint, Trakt stop-scrobble, verified engine stop — so
/// closing the mini is exactly as safe as backing out of the full player.
void closeMiniPlayer(WidgetRef ref) {
  if (ref.read(miniPlayerProvider) == null) return;
  ref.read(miniPlayerProvider.notifier).state = null;
  // The dispose above runs when the overlay rebuilds; refresh the rows that
  // show watch state after it has had a frame to write.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    _refreshAfterPlayback(ref);
  });
}

void _refreshAfterPlayback(WidgetRef ref) {
  try {
    ref.invalidate(continueWatchingProvider);
    ref.invalidate(recentlyWatchedProvider);
    ref.invalidate(watchedIdsProvider);
    ref.invalidate(progressFractionsProvider);
  } catch (_) {/* app tearing down */}
}

/// The floating card itself. Lives ABOVE the Navigator (installed from
/// MaterialApp.builder), so it stays put while the user pushes and pops
/// screens beneath it — that persistence is the entire feature.
class MiniPlayerHost extends ConsumerStatefulWidget {
  const MiniPlayerHost({super.key});

  @override
  ConsumerState<MiniPlayerHost> createState() => _MiniPlayerHostState();
}

class _MiniPlayerHostState extends ConsumerState<MiniPlayerHost> {
  /// Which corner the card rests in. Dragging is free; release snaps to the
  /// nearest corner, YouTube-style, so it never straddles content awkwardly.
  Alignment _corner = Alignment.bottomRight;

  /// Live position while a drag is in flight, null when parked.
  Offset? _dragPos;

  static const _pad = 16.0;

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(miniPlayerProvider);
    if (session == null) return const SizedBox.shrink();

    final media = MediaQuery.of(context);
    final size = media.size;
    final w = (size.width * 0.42).clamp(230.0, 380.0);
    final h = w * 9 / 16;
    final insets = EdgeInsets.fromLTRB(
      _pad + media.padding.left,
      _pad + media.padding.top,
      _pad + media.padding.right,
      _pad + media.padding.bottom,
    );

    Offset parked(Alignment a) => Offset(
          a.x > 0 ? size.width - insets.right - w : insets.left,
          a.y > 0 ? size.height - insets.bottom - h : insets.top,
        );

    final pos = _dragPos ?? parked(_corner);

    return Stack(children: [
      Positioned(
        left: pos.dx.clamp(0.0, size.width - w),
        top: pos.dy.clamp(0.0, size.height - h),
        width: w,
        height: h,
        child: GestureDetector(
          onPanStart: (_) => setState(() => _dragPos = pos),
          onPanUpdate: (d) =>
              setState(() => _dragPos = _dragPos! + d.delta),
          onPanEnd: (_) => setState(() {
            final p = _dragPos!;
            final centreX = p.dx + w / 2;
            final centreY = p.dy + h / 2;
            _corner = Alignment(
              centreX > size.width / 2 ? 1 : -1,
              centreY > size.height / 2 ? 1 : -1,
            );
            _dragPos = null;
          }),
          // The remote/keyboard must never land inside the card — it is a
          // pointer surface; focus stays with whatever screen is beneath.
          child: ExcludeFocus(
            child: Material(
              color: Colors.black,
              elevation: 18,
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: MiniPlayerScope(mini: true, child: session.screen),
            ),
          ),
        ),
      ),
    ]);
  }
}
