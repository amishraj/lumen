import 'dart:async';

import 'package:flutter/services.dart';

/// One entry of the queue handed to iOS.
class NativeDownloadItem {
  const NativeDownloadItem({
    required this.key,
    required this.url,
    required this.file,
    required this.title,
    required this.detail,
    this.delay = Duration.zero,
  });

  final String key;
  final String url;

  /// Name relative to the downloads directory. iOS resolves the directory
  /// itself, because it may have to file a finished download without Dart.
  final String file;
  final String title;
  final String detail;

  /// How long iOS should wait before starting this one. Only used when the
  /// app is about to leave the screen; see [handoverDelays].
  final Duration delay;

  Map<String, Object?> toMap() => {
        'key': key,
        'url': url,
        'file': file,
        'title': title,
        'detail': detail,
        'delay': delay.inMilliseconds / 1000.0,
      };
}

enum NativeDownloadEventKind { progress, done, error }

class NativeDownloadEvent {
  const NativeDownloadEvent({
    required this.kind,
    required this.key,
    this.received = 0,
    this.total,
    this.bytesPerSecond,
    this.error,
  });

  final NativeDownloadEventKind kind;
  final String key;
  final int received;
  final int? total;
  final double? bytesPerSecond;
  final String? error;

  static NativeDownloadEvent fromMap(Map<Object?, Object?> m) {
    final total = (m['total'] as num?)?.toInt();
    return NativeDownloadEvent(
      kind: NativeDownloadEventKind.values.byName('${m['kind']}'),
      key: '${m['key']}',
      received: (m['received'] as num?)?.toInt() ?? 0,
      total: total == null || total <= 0 ? null : total,
      bytesPerSecond: (m['speed'] as num?)?.toDouble(),
      error: m['error'] as String?,
    );
  }
}

/// What iOS currently holds: transfers it is running, and results that landed
/// while Dart was not there to hear about them.
class NativeDownloadSnapshot {
  const NativeDownloadSnapshot({required this.running, required this.events});
  final List<NativeDownloadEvent> running;
  final List<NativeDownloadEvent> events;
}

/// The Dart side of `ios/Runner/DownloadCenter.swift`.
///
/// iOS suspends the app seconds after it leaves the screen, which stops any
/// transfer running in this process. These run in the system's own transfer
/// process instead, so they carry on with the app suspended or terminated.
class NativeDownloads {
  NativeDownloads({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('lumen/downloads') {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'event') {
        _events.add(NativeDownloadEvent.fromMap(call.arguments as Map));
      }
    });
  }

  final MethodChannel _channel;
  final _events = StreamController<NativeDownloadEvent>.broadcast();

  Stream<NativeDownloadEvent> get events => _events.stream;

  Future<NativeDownloadSnapshot> sync() async {
    final r = await _channel.invokeMapMethod<String, Object?>('sync') ?? {};
    List<NativeDownloadEvent> list(String k) => [
          for (final e in (r[k] as List? ?? const []))
            NativeDownloadEvent.fromMap(e as Map)
        ];
    return NativeDownloadSnapshot(
        running: list('running'), events: list('events'));
  }

  /// Make iOS match [queue], which is in download order. With [handover] false
  /// only the first item runs; with it true every item is scheduled, so the
  /// queue keeps draining after the app is suspended. Returns the keys that
  /// are transferring now.
  Future<Set<String>> apply(List<NativeDownloadItem> queue,
      {required bool handover}) async {
    final r = await _channel.invokeListMethod<String>('apply', {
      'items': [for (final i in queue) i.toMap()],
      'handover': handover,
    });
    return {...?r};
  }

  /// Stop a transfer but keep what has arrived, for a later resume.
  Future<void> pause(String key) => _channel.invokeMethod('pause', key);

  /// Stop a transfer and forget it.
  Future<void> cancel(String key) => _channel.invokeMethod('cancel', key);

  /// The result for [key] is saved in the database; iOS can drop its copy.
  Future<void> ack(String key) => _channel.invokeMethod('ack', key);

  /// Ask to send notifications. iOS shows the prompt once, ever.
  Future<void> askToNotify() => _channel.invokeMethod('askToNotify');
}

/// When each waiting download should start once the app is off screen.
///
/// iOS only runs a queue at full priority if every item was scheduled while
/// the app was open, and scheduled items otherwise all start together and
/// split the connection, so the first episode finishes last. Spacing the
/// starts by how long each is expected to take keeps them in order without
/// needing the app to wake up in between.
///
/// Sizes of waiting items are unknown, so each is assumed to be as large as
/// the current one. A wrong guess overlaps two downloads or leaves a short
/// gap; it never changes who goes first.
List<Duration> handoverDelays({
  required int count,
  required bool hasActive,
  int received = 0,
  int? total,
  double? bytesPerSecond,
}) {
  const unknown = Duration(minutes: 3);
  const longest = Duration(minutes: 30);
  Duration clamp(Duration d) => d > longest ? longest : d;

  var each = unknown;
  var left = unknown;
  if (total != null && bytesPerSecond != null && bytesPerSecond > 1) {
    Duration at(int bytes) =>
        Duration(seconds: (bytes / bytesPerSecond).ceil().clamp(0, 1 << 30));
    each = clamp(at(total));
    left = clamp(at((total - received).clamp(0, total)));
  }
  final first = hasActive ? left : Duration.zero;
  return [for (var i = 0; i < count; i++) first + each * i];
}
