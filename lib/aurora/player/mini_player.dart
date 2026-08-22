import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../main.dart' show rootNavigatorKey;
import '../../shared/pip_window.dart';
import '../../state/pip_settings.dart';
import '../../state/playback_engine.dart';
import '../../state/providers.dart';
import 'aurora_player.dart';

/// Picture-in-picture: keep watching while you do something else.
///
/// Two shapes, because the platforms genuinely differ:
///
///  - **macOS** shrinks the real window into a small, resizable, always-on-top
///    panel, so it stays visible over other applications. libmpv renders into a
///    Flutter texture, so there is no AVPlayerLayer for system PiP to adopt —
///    a floating window is the route macOS actually offers. See [PipWindow].
///  - **iOS** cannot draw above other apps at all; system PiP is the only
///    mechanism and it needs that same layer. So there it is the in-app
///    floating card, which still lets you browse Lumen while watching.
///
/// Both share one mechanism: the ENTIRE player screen is reparented by
/// GlobalKey out of its route and into an overlay above the Navigator, in a
/// single frame. Its State — the libmpv session, progress checkpoints, Trakt
/// scrobble, subtitle pick — carries on untouched, because nothing was rebuilt
/// from scratch. The screen simply finds itself rendering its mini face.

/// Tells the (reparented) player screen which face to wear.
class MiniPlayerScope extends InheritedWidget {
  const MiniPlayerScope({super.key, required this.mini, required super.child});

  final bool mini;

  /// False when absent, so a player opened by a path that never minimizes
  /// behaves exactly as it did before this feature existed.
  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MiniPlayerScope>()?.mini ??
      false;

  @override
  bool updateShouldNotify(MiniPlayerScope old) => old.mini != mini;
}

/// The minimized session: the live, GlobalKey'd player screen widget.
class MiniSession {
  const MiniSession({required this.screen, required this.windowed});

  final AuroraPlayerScreen screen;

  /// macOS: the OS window itself is the PiP surface, so the card fills it.
  final bool windowed;
}

final miniPlayerProvider = StateProvider<MiniSession?>((ref) => null);

/// The one way to open the full-screen player.
///
/// It attaches the GlobalKey that makes minimizing possible: without a stable
/// key the screen cannot be reparented, and reparenting is what preserves the
/// running playback. The key is minted HERE rather than inside the route
/// builder — builders re-run on dependency changes, and a key created inside
/// one would be a fresh identity per rebuild, throwing away the session
/// mid-play.
Future<void> pushAuroraPlayer(
  BuildContext context,
  WidgetRef ref,
  AuroraPlayerScreen Function(Key key) build,
) {
  closeMiniPlayer(ref); // one pipeline, one video
  final screen = build(GlobalKey(debugLabel: 'aurora-player'));
  return Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => MiniPlayerScope(mini: false, child: screen),
  ));
}

/// Swap the full-screen route for the miniplayer. The provider write and the
/// route removal land in the same frame, which is what makes the GlobalKey
/// move a reparent rather than a dispose-and-rebuild.
Future<void> minimizeAuroraPlayer(
  WidgetRef ref,
  BuildContext context,
  AuroraPlayerScreen screen,
) async {
  final route = ModalRoute.of(context);
  if (route == null) return;
  // Captured before the await: the context belongs to a route that is about to
  // be removed, so it must not be touched afterwards.
  final navigator = Navigator.of(context);

  final wantFloat = PipWindow.supported &&
      await ref.read(pipFloatWindowProvider.future).catchError((_) => false);

  // Hand over to the card FIRST, then reshape the window. The other order
  // leaves the full-screen player rendering inside a 480px window for the
  // frames the resize animation takes.
  ref.read(miniPlayerProvider.notifier).state =
      MiniSession(screen: screen, windowed: wantFloat);
  navigator.removeRoute(route);

  if (wantFloat && !await PipWindow.enter()) {
    // The platform refused. Fall back to the in-app card rather than leaving
    // the user with a minimized player and a full-size empty window.
    final s = ref.read(miniPlayerProvider);
    if (s != null) {
      ref.read(miniPlayerProvider.notifier).state =
          MiniSession(screen: s.screen, windowed: false);
    }
  }
}

/// Bring the floating session back to full screen.
///
/// Zero-duration route on purpose: the overlay releases the GlobalKey and the
/// new route claims it within one frame. Any transition would leave two live
/// elements holding the same key, which is exactly what GlobalKey forbids.
void expandMiniPlayer(WidgetRef ref) {
  final s = ref.read(miniPlayerProvider);
  if (s == null) return;
  ref.read(miniPlayerProvider.notifier).state = null;
  if (s.windowed) unawaited(PipWindow.exit());
  final route = PageRouteBuilder<void>(
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    opaque: true,
    pageBuilder: (_, __, ___) => MiniPlayerScope(mini: false, child: s.screen),
  );
  rootNavigatorKey.currentState?.push(route).then((_) {
    _refreshAfterPlayback(ref);
  });
}

/// End the floating session. Unmounting the screen runs its normal dispose —
/// final progress checkpoint, Trakt stop-scrobble, verified engine stop — so
/// closing the card is exactly as safe as backing out of the full player.
void closeMiniPlayer(WidgetRef ref) {
  final s = ref.read(miniPlayerProvider);
  if (s == null) return;
  ref.read(miniPlayerProvider.notifier).state = null;
  if (s.windowed) unawaited(PipWindow.exit());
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

/// Live play/pause state, read straight off the engine rather than threaded
/// out of the player screen — the card's controls sit outside that State.
final miniPlayingProvider = StreamProvider.autoDispose<bool>(
    (ref) => PlaybackEngine.instance.player.stream.playing);

/// Toggle playback from the card.
void miniTogglePlay() {
  try {
    PlaybackEngine.instance.player.playOrPause();
  } catch (_) {/* engine gone — the card is about to close anyway */}
}

/// Hosts the miniplayer ABOVE the Navigator (installed from
/// `MaterialApp.builder`) so it survives every push and pop beneath it.
class MiniPlayerHost extends ConsumerStatefulWidget {
  const MiniPlayerHost({super.key});

  @override
  ConsumerState<MiniPlayerHost> createState() => _MiniPlayerHostState();
}

class _MiniPlayerHostState extends ConsumerState<MiniPlayerHost> {
  /// Which corner the card rests in; release snaps to the nearest one.
  Alignment _corner = Alignment.bottomRight;

  /// Live top-left while a drag is in flight, null when parked.
  Offset? _dragPos;

  /// Card width in logical pixels — the user's chosen size, persisted for the
  /// session. Height follows 16:9.
  double _width = 320;

  static const _pad = 16.0;
  static const _minW = 200.0;
  static const _maxW = 640.0;

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(miniPlayerProvider);
    if (session == null) return const SizedBox.shrink();

    // macOS floating-window mode: the OS window IS the PiP surface, so the
    // card fills it edge to edge. No corner, no in-app drag — AppKit owns
    // moving and resizing the window itself.
    if (session.windowed) {
      return Positioned.fill(
        child: ColoredBox(
          color: Colors.black,
          child: _MiniCard(
            screen: session.screen,
            windowed: true,
            onResize: null,
          ),
        ),
      );
    }

    final media = MediaQuery.of(context);
    final size = media.size;
    final w = _width.clamp(_minW, size.width - 2 * _pad);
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
        left: pos.dx.clamp(0.0, (size.width - w).clamp(0.0, double.infinity)),
        top: pos.dy.clamp(0.0, (size.height - h).clamp(0.0, double.infinity)),
        width: w,
        height: h,
        // The remote/keyboard must never land inside the card — it is a
        // pointer surface; focus stays with the screen beneath.
        child: ExcludeFocus(
          child: Material(
            color: Colors.black,
            elevation: 18,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: _MiniCard(
              screen: session.screen,
              windowed: false,
              onDrag: (delta) => setState(() {
                _dragPos = (_dragPos ?? pos) + delta;
              }),
              onDragEnd: () => setState(() {
                final p = _dragPos ?? pos;
                _corner = Alignment(
                  p.dx + w / 2 > size.width / 2 ? 1 : -1,
                  p.dy + h / 2 > size.height / 2 ? 1 : -1,
                );
                _dragPos = null;
              }),
              onResize: (delta) => setState(() {
                // Anchored to the card's top-left, so growing never walks it
                // off screen.
                _width = (_width + delta.dx)
                    .clamp(_minW, _maxW.clamp(_minW, size.width - 2 * _pad));
              }),
            ),
          ),
        ),
      ),
    ]);
  }
}

/// The card face: video, hover-revealed controls, drag surface, resize grip.
///
/// The layer ORDER here is the whole reason the buttons work. Previously the
/// drag handler wrapped the entire card, so it sat in the gesture arena for
/// every pointer — and on a mouse the pan slop is two logical pixels, so any
/// click that drifted slightly was claimed as a drag and the button's tap was
/// rejected. That is why pause and ✕ did nothing. The drag surface now lives
/// *inside* the stack, beneath the controls: `RenderStack` hit-tests children
/// topmost-first and stops at the first hit, so a pointer on a button never
/// reaches the drag layer at all.
class _MiniCard extends ConsumerStatefulWidget {
  const _MiniCard({
    required this.screen,
    required this.windowed,
    this.onDrag,
    this.onDragEnd,
    this.onResize,
  });

  final AuroraPlayerScreen screen;
  final bool windowed;
  final void Function(Offset delta)? onDrag;
  final VoidCallback? onDragEnd;
  final void Function(Offset delta)? onResize;

  @override
  ConsumerState<_MiniCard> createState() => _MiniCardState();
}

class _MiniCardState extends ConsumerState<_MiniCard> {
  bool _hovering = false;

  /// Touch devices have no hover, so a tap toggles the controls instead, and
  /// they fade away again on their own.
  bool _touchRevealed = false;
  Timer? _hideTimer;

  bool get _showControls => _hovering || _touchRevealed;

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  void _revealForTouch() {
    _hideTimer?.cancel();
    setState(() => _touchRevealed = true);
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _touchRevealed = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final isTouch = Platform.isIOS || Platform.isAndroid;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: Stack(fit: StackFit.expand, children: [
        // 1. The video, and beneath it the player's own mini face.
        MiniPlayerScope(mini: true, child: widget.screen),

        // 2. Drag surface + tap-to-reveal. BELOW the controls, so it never
        //    competes with them for a click (see the class doc).
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: isTouch ? _revealForTouch : null,
            onPanStart: widget.windowed
                // macOS floating window: hand the drag to AppKit so the real
                // window moves, not a card inside it.
                ? (_) => PipWindow.drag()
                : (widget.onDrag == null ? null : (_) {}),
            onPanUpdate:
                widget.windowed ? null : (d) => widget.onDrag?.call(d.delta),
            onPanEnd: widget.windowed ? null : (_) => widget.onDragEnd?.call(),
          ),
        ),

        // 3. Controls, revealed on hover (or a tap on touch).
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !_showControls,
            child: AnimatedOpacity(
              opacity: _showControls ? 1 : 0,
              duration: const Duration(milliseconds: 150),
              child: _Controls(
                onExpand: () => expandMiniPlayer(ref),
                onClose: () => closeMiniPlayer(ref),
              ),
            ),
          ),
        ),

        // 4. Resize grip, bottom-right. In-app card only — a real window is
        //    resized by its own edges.
        if (widget.onResize != null)
          Positioned(
            right: 0,
            bottom: 0,
            width: 26,
            height: 26,
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeUpLeftDownRight,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (d) => widget.onResize!(d.delta),
                child: AnimatedOpacity(
                  opacity: _showControls ? 0.9 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: const Padding(
                    padding: EdgeInsets.all(5),
                    child: Icon(Icons.open_in_full_rounded,
                        size: 13, color: Colors.white70),
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}

/// The overlay: a scrim, the big centre play/pause, and expand / close.
class _Controls extends ConsumerWidget {
  const _Controls({required this.onExpand, required this.onClose});

  final VoidCallback onExpand;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playing = ref.watch(miniPlayingProvider).valueOrNull ??
        PlaybackEngine.instance.player.state.playing;
    return DecoratedBox(
      decoration: const BoxDecoration(color: Color(0x66000000)),
      child: Stack(fit: StackFit.expand, children: [
        // The big centre button the feature was asked for: one large, obvious
        // target rather than a 20px icon on a 320px card.
        Center(
          child: _RoundButton(
            icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
            size: 54,
            iconSize: 30,
            tooltip: playing ? 'Pause' : 'Play',
            onPressed: () => miniTogglePlay(),
          ),
        ),
        Positioned(
          top: 6,
          left: 6,
          child: _RoundButton(
            icon: Icons.open_in_full_rounded,
            size: 30,
            iconSize: 15,
            tooltip: 'Back to full screen',
            onPressed: onExpand,
          ),
        ),
        Positioned(
          top: 6,
          right: 6,
          child: _RoundButton(
            icon: Icons.close_rounded,
            size: 30,
            iconSize: 16,
            tooltip: 'Close',
            onPressed: onClose,
          ),
        ),
      ]),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.size,
    required this.iconSize,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final double size;
  final double iconSize;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: const Color(0x99000000),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(icon, size: iconSize, color: Colors.white),
          ),
        ),
      ),
    );
  }
}
