import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:lumen/platform/native_downloads.dart';
import 'package:lumen/state/downloads.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The order downloads run in, and the contract with the iOS transfer service.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  DownloadTask movie(String name, int at) => DownloadTask(
      key: 'movie:$name',
      title: name,
      isEpisode: false,
      url: 'u',
      file: name,
      status: DownloadStatus.queued,
      createdAt: at);
  DownloadTask ep(String show, int s, int e, int at) => DownloadTask(
      key: '$show|s${s}e$e',
      title: 'S$s E$e',
      showTitle: show,
      showKey: show,
      isEpisode: true,
      season: s,
      episode: e,
      url: 'u',
      file: '$show$s$e',
      status: DownloadStatus.queued,
      createdAt: at);
  List<String> keys(Iterable<DownloadTask> l) => [for (final t in l) t.key];

  group('orderQueue', () {
    test('movies run first come, first served', () {
      expect(keys(orderQueue([movie('c', 3), movie('b', 2), movie('a', 1)])),
          ['movie:a', 'movie:b', 'movie:c']);
    });

    test('episodes run in story order however they were tapped', () {
      final q = orderQueue(
          [ep('x', 1, 1, 4), ep('x', 1, 10, 3), ep('x', 2, 1, 2), ep('x', 1, 2, 1)]);
      expect(keys(q), ['x|s1e1', 'x|s1e2', 'x|s1e10', 'x|s2e1']);
    });

    test('a movie keeps its place between episodes', () {
      final q = orderQueue([ep('x', 1, 1, 3), movie('m', 2), ep('x', 1, 2, 1)]);
      expect(keys(q), ['x|s1e1', 'movie:m', 'x|s1e2']);
    });

    test('two shows do not reorder each other', () {
      final q = orderQueue([
        ep('b', 1, 1, 4),
        ep('a', 1, 1, 3),
        ep('b', 1, 2, 2),
        ep('a', 1, 2, 1),
      ]);
      expect(keys(q), ['a|s1e1', 'b|s1e1', 'a|s1e2', 'b|s1e2']);
    });

    test('specials come after the numbered seasons', () {
      expect(keys(orderQueue([ep('x', 1, 1, 2), ep('x', 0, 1, 1)])),
          ['x|s1e1', 'x|s0e1']);
    });
  });

  group('handoverDelays', () {
    test('spaces starts by how long each download should take', () {
      expect(
          handoverDelays(
              count: 3,
              hasActive: true,
              received: 500,
              total: 1000,
              bytesPerSecond: 10),
          const [
            Duration(seconds: 50),
            Duration(seconds: 150),
            Duration(seconds: 250)
          ]);
    });

    test('starts the first at once when nothing is running', () {
      expect(handoverDelays(count: 2, hasActive: false).first, Duration.zero);
    });

    test('a stalled connection cannot push the queue out for hours', () {
      final d = handoverDelays(
          count: 1,
          hasActive: true,
          total: 4000000000,
          bytesPerSecond: 1000);
      expect(d.single, const Duration(minutes: 30));
    });
  });

  group('iOS manager', () {
    late Directory dir;
    late LibraryRepository repo;
    late FakeIos ios;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('lumen_queue_test');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => dir.path);
      AppDatabase.resetForTest();
      repo = LibraryRepository(
          await AppDatabase.open(overridePath: '${dir.path}/lumen.db'));
      ios = FakeIos();
    });

    tearDown(() async {
      AppDatabase.resetForTest();
      await dir.delete(recursive: true);
    });

    Future<DownloadManager> manager() async {
      final m = DownloadManager(Future.value(repo), native: ios);
      addTearDown(m.dispose);
      await m.ready;
      await settle();
      return m;
    }

    Future<void> add(DownloadManager m, int episode) => m.enqueue(
        key: 'x|s1e$episode',
        title: 'S1 E$episode',
        showTitle: 'X',
        showKey: 'x',
        isEpisode: true,
        season: 1,
        episode: episode,
        url: 'http://x/$episode.mkv');

    test('one at a time on screen, then the next episode in order', () async {
      final m = await manager();
      await add(m, 1);
      await add(m, 3);
      await add(m, 2);
      await settle();
      expect(ios.running, {'x|s1e1'});

      ios.finish('x|s1e1', 700);
      await settle();
      expect(m.taskFor('x|s1e1')!.isReady, isTrue);
      expect(ios.acked, ['x|s1e1']);
      expect(ios.running, {'x|s1e2'});
      expect((await repo.db.downloadByKey('x|s1e1'))!['status'], 'done');
    });

    test('leaving the app hands over the whole queue, in order', () async {
      final m = await manager();
      for (final e in [1, 3, 2]) {
        await add(m, e);
      }
      await settle();
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await settle();
      expect(ios.handover, isTrue);
      expect([for (final i in ios.queue) i.key],
          ['x|s1e1', 'x|s1e2', 'x|s1e3']);
      expect(ios.queue.first.delay, Duration.zero);
      expect(ios.queue[2].delay, greaterThan(ios.queue[1].delay));

      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle();
      expect(ios.handover, isFalse);
    });

    test('a download that finished while the app was gone is picked up',
        () async {
      await add(await manager(), 1);
      await settle();
      ios
        ..running.clear()
        ..missed = [
          const NativeDownloadEvent(
              kind: NativeDownloadEventKind.done, key: 'x|s1e1', received: 900)
        ];
      final again = await manager();
      expect(again.taskFor('x|s1e1')!.isReady, isTrue);
      expect(again.taskFor('x|s1e1')!.receivedBytes, 900);
    });

    test('a later episode waits while an earlier one finds its link', () async {
      final m = await manager();
      final link = Completer<void>();
      final first = m.resolvingEpisode(
          showKey: 'x',
          season: 1,
          episode: 1,
          body: () async {
            await link.future;
            await add(m, 1);
          });
      await add(m, 2);
      await settle();
      expect(ios.running, isEmpty);
      link.complete();
      await first;
      await settle();
      expect(ios.running, {'x|s1e1'});
    });

    test('a failed lookup releases the episodes behind it', () async {
      final m = await manager();
      final link = Completer<void>();
      final first = m.resolvingEpisode(
          showKey: 'x', season: 1, episode: 1, body: () => link.future);
      await add(m, 2);
      link.complete();
      await first;
      await settle();
      expect(ios.running, {'x|s1e2'});
    });

    test('pausing starts the next, and progress cannot un-pause', () async {
      final m = await manager();
      await add(m, 1);
      await add(m, 2);
      await settle();
      await m.pause('x|s1e1');
      ios.emit(const NativeDownloadEvent(
          kind: NativeDownloadEventKind.progress, key: 'x|s1e1', received: 5));
      await settle();
      expect(m.taskFor('x|s1e1')!.status, DownloadStatus.paused);
      expect(ios.running, {'x|s1e2'});
    });
  });
}

Future<void> settle() => Future.delayed(const Duration(milliseconds: 60));

/// Behaves as `DownloadCenter.swift` documents, without moving any bytes.
class FakeIos implements NativeDownloads {
  final _events = StreamController<NativeDownloadEvent>.broadcast();
  final running = <String>{};
  final acked = <String>[];
  List<NativeDownloadItem> queue = [];
  List<NativeDownloadEvent> missed = [];
  bool handover = false;

  void emit(NativeDownloadEvent e) => _events.add(e);

  void finish(String key, int bytes) {
    running.remove(key);
    emit(NativeDownloadEvent(
        kind: NativeDownloadEventKind.done, key: key, received: bytes));
  }

  @override
  Stream<NativeDownloadEvent> get events => _events.stream;

  @override
  Future<Set<String>> apply(List<NativeDownloadItem> queue,
      {required bool handover}) async {
    this.queue = queue;
    this.handover = handover;
    if (running.isEmpty && queue.isNotEmpty) running.add(queue.first.key);
    return {...running};
  }

  @override
  Future<NativeDownloadSnapshot> sync() async => NativeDownloadSnapshot(
      running: [
        for (final k in running)
          NativeDownloadEvent(kind: NativeDownloadEventKind.progress, key: k)
      ],
      events: missed);

  @override
  Future<void> pause(String key) async => running.remove(key);
  @override
  Future<void> cancel(String key) async => running.remove(key);
  @override
  Future<void> ack(String key) async => acked.add(key);
  @override
  Future<void> askToNotify() async {}
}
