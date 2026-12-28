import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/state/frame_stats.dart';

void main() {
  final stats = FrameStats.instance;
  setUp(stats.reset);

  test('nothing recorded, nothing to say', () {
    expect(stats.summary(120), isNull);
  });

  test('late is judged against the display, not a fixed 60 Hz', () {
    for (var i = 0; i < 90; i++) {
      stats.add(const Duration(milliseconds: 2), const Duration(milliseconds: 1));
    }
    for (var i = 0; i < 10; i++) {
      stats.add(
          const Duration(milliseconds: 2), const Duration(milliseconds: 12));
    }
    expect(stats.summary(120)!.latePercent, 10);
    expect(stats.summary(60)!.latePercent, 0);
    expect(stats.summary(0)!.latePercent, 0);
    expect(stats.summary(120)!.rasterP95Ms, 12);
    expect(stats.summary(120)!.buildP95Ms, 2);
  });

  test('old frames fall out', () {
    for (var i = 0; i < 10; i++) {
      stats.add(Duration.zero, const Duration(seconds: 1));
    }
    for (var i = 0; i < 1200; i++) {
      stats.add(Duration.zero, const Duration(milliseconds: 1));
    }
    expect(stats.summary(60)!.latePercent, 0);
    expect(stats.summary(60)!.frames, 1200);
  });
}
