import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/widgets.dart';

/// A [ScrollController] whose mouse-wheel scrolling glides instead of jumping.
///
/// Flutter treats a wheel notch as a teleport: `Scrollable._handlePointerScroll`
/// calls `ScrollPosition.pointerScroll`, which is a `forcePixels` — the content
/// is simply somewhere else on the next frame. Remote and keyboard navigation
/// feel smooth by comparison only because focus traversal moves the viewport
/// with an animation, so the whole app reads as "smooth on the remote, choppy
/// on the mouse".
///
/// There is no global hook for this. A `Listener` wrapped around the app cannot
/// preempt it, because pointer signals are dispatched from the innermost
/// hit-test target outward and `PointerSignalResolver` gives the event to the
/// *first* registrant — always the Scrollable itself. The one place left is the
/// position that Scrollable ends up calling, which is what this replaces.
///
/// Successive notches move the target of the glide already in flight; they never
/// start a new one. That distinction is the whole feel of a mouse wheel. An
/// animation's first tick has zero elapsed time, so restarting it on every
/// notch froze the page for one frame per notch — and a fast wheel, which
/// sends an event every frame, froze it completely until the hand stopped.
class SmoothScrollController extends ScrollController {
  SmoothScrollController({
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
    this.duration = const Duration(milliseconds: 180),
  });

  /// How long one wheel notch takes to (all but) settle. Short enough that the
  /// content keeps up with the hand; long enough to read as motion rather than
  /// a cut.
  final Duration duration;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) =>
      _SmoothScrollPosition(
        physics: physics,
        context: context,
        oldPosition: oldPosition,
        debugLabel: debugLabel,
        wheelDuration: duration,
      );
}

class _SmoothScrollPosition extends ScrollPositionWithSingleContext {
  _SmoothScrollPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
    super.debugLabel,
    required this.wheelDuration,
  });

  final Duration wheelDuration;

  @override
  void pointerScroll(double delta) {
    if (delta == 0.0) {
      // A zero delta is the inertia-cancel signal: stop where we are.
      super.pointerScroll(delta);
      return;
    }

    final current = activity;
    final glide = current is _WheelGlideActivity ? current : null;
    final target = ((glide?.target ?? pixels) + delta)
        .clamp(minScrollExtent, maxScrollExtent);
    if (target == pixels && glide == null) return;

    if (glide != null) {
      glide.target = target;
    } else {
      beginActivity(_WheelGlideActivity(
        this,
        target: target,
        settle: wheelDuration,
        vsync: context.vsync,
      ));
    }
    updateUserScrollDirection(
        delta > 0.0 ? ScrollDirection.reverse : ScrollDirection.forward);
  }
}

/// Eases the viewport toward a [target] that may move while it is running.
///
/// Each frame closes a fixed fraction of the remaining distance for the time
/// that really elapsed, so the motion is the same at 60, 144 or 240 Hz and a
/// dropped frame is made up for rather than stretching the glide.
class _WheelGlideActivity extends ScrollActivity {
  _WheelGlideActivity(
    _SmoothScrollPosition super.position, {
    required this.target,
    required Duration settle,
    required TickerProvider vsync,
  })  : // e^-4 ≈ 2% of the distance left after [settle].
        _tau = settle.inMicroseconds / 4 {
    _ticker = vsync.createTicker(_tick)..start();
  }

  double target;

  /// Read through [delegate], never captured: a window resize or display change
  /// mid-glide hands this activity to a new position object.
  _SmoothScrollPosition get _position => delegate as _SmoothScrollPosition;

  final double _tau;
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  double _velocity = 0;

  void _tick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds;
    _last = elapsed;
    if (dt <= 0) return;

    final from = _position.pixels;
    // The extent can shrink under a running glide (a filter, a row removed).
    final to = target.clamp(
        _position.minScrollExtent, _position.maxScrollExtent);
    var next = to + (from - to) * math.exp(-dt / _tau);
    final arrived = (to - next).abs() < 0.5;
    if (arrived) next = to;
    _velocity = (next - from) / dt * Duration.microsecondsPerSecond;

    final overscroll = delegate.setPixels(next);
    if (arrived || overscroll.abs() > precisionErrorTolerance) {
      delegate.goBallistic(0);
    }
  }

  @override
  void dispatchOverscrollNotification(
      ScrollMetrics metrics, BuildContext context, double overscroll) {
    OverscrollNotification(
      metrics: metrics,
      context: context,
      overscroll: overscroll,
      velocity: velocity,
    ).dispatch(context);
  }

  @override
  bool get shouldIgnorePointer => true;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => _velocity;

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }
}

/// Hands [builder] a [SmoothScrollController] that lives as long as the widget.
///
/// For the scroll views that own no controller of their own — a controller has
/// to be stable across rebuilds, so it cannot simply be constructed inline in
/// `build`. Wrap the scroll view in this and pass the controller through.
class SmoothScrollArea extends StatefulWidget {
  const SmoothScrollArea({super.key, required this.builder});

  final Widget Function(BuildContext context, ScrollController controller)
      builder;

  @override
  State<SmoothScrollArea> createState() => _SmoothScrollAreaState();
}

class _SmoothScrollAreaState extends State<SmoothScrollArea> {
  final _controller = SmoothScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _controller);
}
