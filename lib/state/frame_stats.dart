import 'package:flutter/scheduler.dart';

/// Frame times from the running app, so "it feels shaky" on a particular PC
/// comes with a number. Shown in Settings on desktop.
///
/// [build] is Dart work (widgets, layout); [raster] is drawing. Which of the
/// two is high says where to look.
class FrameStats {
  FrameStats._();
  static final FrameStats instance = FrameStats._();

  /// Enough for about ten seconds of motion at 120 Hz.
  static const _capacity = 1200;

  final List<({int build, int raster})> _frames = [];
  int _next = 0;
  bool _installed = false;

  void install() {
    if (_installed) return;
    _installed = true;
    SchedulerBinding.instance.addTimingsCallback((timings) {
      for (final FrameTiming t in timings) {
        add(t.buildDuration, t.rasterDuration);
      }
    });
  }

  void add(Duration build, Duration raster) {
    final frame = (build: build.inMicroseconds, raster: raster.inMicroseconds);
    if (_frames.length < _capacity) {
      _frames.add(frame);
    } else {
      _frames[_next] = frame;
      _next = (_next + 1) % _capacity;
    }
  }

  void reset() {
    _frames.clear();
    _next = 0;
  }

  /// Null until a frame has been recorded. [refreshRate] sets the budget a
  /// frame has to fit in; a display that reports none is taken as 60 Hz.
  FrameSummary? summary(double refreshRate) {
    if (_frames.isEmpty) return null;
    final budget = 1e6 / (refreshRate > 0 ? refreshRate : 60);
    double p95(int Function(({int build, int raster})) of) {
      final sorted = _frames.map(of).toList()..sort();
      return sorted[((sorted.length - 1) * 0.95).round()] / 1000;
    }

    final late =
        _frames.where((f) => f.build > budget || f.raster > budget).length;
    return FrameSummary(
      frames: _frames.length,
      buildP95Ms: p95((f) => f.build),
      rasterP95Ms: p95((f) => f.raster),
      latePercent: late * 100 / _frames.length,
    );
  }
}

class FrameSummary {
  const FrameSummary({
    required this.frames,
    required this.buildP95Ms,
    required this.rasterP95Ms,
    required this.latePercent,
  });

  final int frames;
  final double buildP95Ms;
  final double rasterP95Ms;
  final double latePercent;
}
