import 'dart:async';
import 'dart:io';

import 'package:localsend_app/provider/send_all_media/media_batch_sender.dart';
import 'package:localsend_app/provider/send_all_media/media_library.dart';
import 'package:localsend_app/provider/send_all_media/send_all_media_provider.dart';
import 'package:localsend_app/provider/send_all_media/send_history_store.dart';
import 'package:localsend_app/provider/send_all_media/transfer_keep_alive.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _FakeLibrary implements MediaLibrary {
  final List<AssetEntity> assets;
  final Object? error;

  _FakeLibrary(int count, {this.error}) : assets = [for (var i = 0; i < count; i++) AssetEntity(id: '$i', typeInt: 1, width: 1, height: 1)];

  @override
  bool get lastLoadWasLimited => false;

  @override
  Future<List<AssetEntity>> loadAll() async {
    if (error != null) {
      throw error!;
    }
    return assets;
  }
}

class _FakeSender implements MediaBatchSender {
  /// Decides whether the receiver confirms an asset id.
  final bool Function(String id) confirms;

  /// Returned as the session error.
  final String? error;

  /// Ids that cannot be read.
  final Set<String> unreadable;

  /// The first [busyTimes] calls are refused as busy.
  final int busyTimes;

  /// The [failTimes] calls after those fail with a connection error before anything is confirmed.
  final int failTimes;

  /// When set, the first batch confirms [confirmBeforeBlock] ids and then waits for this.
  final Completer<void>? block;
  final int confirmBeforeBlock;

  /// The first batch leaves its receiver session open (its cancel did not arrive).
  final bool leaveFirstSessionOpen;

  /// Whether [cancelRemote] reaches the receiver.
  bool cancelReachesReceiver = true;

  final batches = <List<String>>[];
  final canceledRemote = <String>[];
  final _openRemoteSessions = <String>{};
  bool cancelCalled = false;
  final firstBatchStarted = Completer<void>();
  int _calls = 0;

  _FakeSender({
    this.confirms = _all,
    this.error,
    this.unreadable = const {},
    this.busyTimes = 0,
    this.failTimes = 0,
    this.block,
    this.confirmBeforeBlock = 0,
    this.leaveFirstSessionOpen = false,
  });

  static bool _all(String id) => true;

  @override
  Future<MediaBatchResult> send({
    required Device target,
    required List<AssetEntity> assets,
    required void Function(String assetId) onSent,
    void Function(String remoteSessionId)? onRemoteSession,
  }) async {
    _calls++;
    batches.add(assets.map((a) => a.id).toList());
    if (!firstBatchStarted.isCompleted) {
      firstBatchStarted.complete();
    }
    if (_calls <= busyTimes || _openRemoteSessions.isNotEmpty) {
      return const MediaBatchResult(error: 'recipientBusy', receiverBusy: true);
    }
    if (_calls <= busyTimes + failTimes) {
      return const MediaBatchResult(error: 'tls handshake eof');
    }
    final unreadableHere = assets.map((a) => a.id).where(unreadable.contains).toSet();
    final readable = assets.where((a) => !unreadableHere.contains(a.id)).toList();
    if (readable.isEmpty) {
      return MediaBatchResult(unreadable: unreadableHere);
    }
    onRemoteSession?.call('remote-$_calls');
    if (leaveFirstSessionOpen && batches.length == 1) {
      onSent(readable.first.id);
      _openRemoteSessions.add('remote-$_calls');
      return MediaBatchResult(error: 'connection lost', unreadable: unreadableHere, remoteSessionClosed: false);
    }
    if (block != null && batches.length == 1) {
      for (final asset in readable.take(confirmBeforeBlock)) {
        onSent(asset.id);
      }
      await block!.future;
      return MediaBatchResult(error: 'canceled', unreadable: unreadableHere);
    }
    for (final asset in readable) {
      if (confirms(asset.id)) {
        onSent(asset.id);
      }
    }
    return MediaBatchResult(error: error, unreadable: unreadableHere);
  }

  @override
  void cancel() {
    cancelCalled = true;
  }

  @override
  Future<bool> cancelRemote(Device target, String remoteSessionId) async {
    canceledRemote.add(remoteSessionId);
    if (!cancelReachesReceiver) {
      return false;
    }
    _openRemoteSessions.remove(remoteSessionId);
    return true;
  }
}

class _FakeKeepAlive implements TransferKeepAlive {
  final events = <String>[];

  @override
  void start() => events.add('start');

  @override
  void stop() => events.add('stop');
}

Device _device() {
  return Device(
    signalingId: null,
    ip: '192.168.1.2',
    version: '2.1',
    port: 53317,
    https: true,
    fingerprint: 'PC',
    alias: 'PC',
    deviceModel: 'Windows',
    deviceType: DeviceType.desktop,
    download: false,
    channels: [HttpChannel(host: '192.168.1.2', port: 53317, https: true)],
  );
}

void main() {
  late Directory dir;
  late SendHistoryStore history;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('send_all_media_test');
    history = SendHistoryStore(() async => dir);
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  late _FakeKeepAlive keepAlive;
  var retryDelay = Duration.zero;
  setUp(() => retryDelay = Duration.zero);

  /// Lets the run go on until [condition] holds.
  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 10000 && !condition(); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(condition(), isTrue);
  }

  RefenaContainer container(MediaLibrary library, MediaBatchSender sender) {
    keepAlive = _FakeKeepAlive();
    final ref = RefenaContainer(
      overrides: [
        mediaLibraryProvider.overrideWithValue(library),
        mediaBatchSenderProvider.overrideWithValue(sender),
        sendHistoryStoreProvider.overrideWithValue(history),
        transferKeepAliveProvider.overrideWithValue(keepAlive),
        sendAllMediaProvider.overrideWithNotifier((ref) => SendAllMediaNotifier(retryDelay: retryDelay)),
      ],
    );
    addTearDown(ref.disposeContainer);
    return ref;
  }

  test('sends everything in batches of 100, oldest first', () async {
    final sender = _FakeSender();
    final ref = container(_FakeLibrary(250), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(sender.batches.map((b) => b.length), [100, 100, 50]);
    expect(sender.batches.expand((b) => b), [for (var i = 0; i < 250; i++) '$i']);
    final state = ref.read(sendAllMediaProvider);
    expect(state.status, SendAllMediaStatus.done);
    expect(state.sent, 250);
    expect(state.total, 250);
    expect(await history.load('PC'), hasLength(250));
  });

  test('resumes after the already sent ids', () async {
    for (var i = 0; i < 150; i++) {
      await history.markSent('PC', '$i');
    }
    final sender = _FakeSender();
    final ref = container(_FakeLibrary(250), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(sender.batches, hasLength(1));
    expect(sender.batches.single.first, '150');
    expect(ref.read(sendAllMediaProvider).sent, 250);
    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.done);
  });

  test('does not retry failed ids in the same run', () async {
    final sender = _FakeSender(confirms: (id) => id != '5');
    final ref = container(_FakeLibrary(250), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    final state = ref.read(sendAllMediaProvider);
    expect(state.status, SendAllMediaStatus.done);
    expect(sender.batches.expand((b) => b).where((id) => id == '5'), hasLength(1));
    expect(state.failedThisRun, 1);
    expect(await history.load('PC'), isNot(contains('5')));
  });

  test('a batch that confirms nothing is retried until paused', () async {
    final sender = _FakeSender(confirms: (_) => false, error: 'declined');
    final ref = container(_FakeLibrary(250), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await until(() => sender.batches.length >= 3);

    final state = ref.read(sendAllMediaProvider);
    expect(state.status, SendAllMediaStatus.running);
    expect(state.waitingReason, contains('declined'));
    ref.notifier(sendAllMediaProvider).pause();
    await run;
    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.paused);
    expect(sender.batches.every((b) => b.first == '0'), isTrue);
  });

  test('a lost connection is retried and the run goes on', () async {
    final sender = _FakeSender(failTimes: 3);
    final ref = container(_FakeLibrary(150), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    final state = ref.read(sendAllMediaProvider);
    expect(state.status, SendAllMediaStatus.done);
    expect(state.sent, 150);
    expect(state.waitingReason, isNull);
    expect(sender.batches, hasLength(5));
  });

  test('pause ends the wait before a retry at once', () async {
    retryDelay = const Duration(hours: 1);
    final sender = _FakeSender(failTimes: 1);
    final ref = container(_FakeLibrary(50), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await until(() => ref.read(sendAllMediaProvider).waitingReason != null);
    ref.notifier(sendAllMediaProvider).pause();

    await run.timeout(const Duration(seconds: 5));
    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.paused);
    expect(sender.batches, hasLength(1));
  });

  test('pause cancels the running batch and keeps confirmed ids', () async {
    final block = Completer<void>();
    final sender = _FakeSender(block: block, confirmBeforeBlock: 10);
    final ref = container(_FakeLibrary(250), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await sender.firstBatchStarted.future;
    ref.notifier(sendAllMediaProvider).pause();
    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.pausing);
    expect(sender.cancelCalled, isTrue);

    block.complete();
    await run;

    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.paused);
    expect(sender.batches, hasLength(1));
    expect(await history.load('PC'), {for (var i = 0; i < 10; i++) '$i'});
  });

  test('start while running is ignored', () async {
    final block = Completer<void>();
    final sender = _FakeSender(block: block);
    final ref = container(_FakeLibrary(250), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await sender.firstBatchStarted.future;
    await ref.notifier(sendAllMediaProvider).start(_device());
    expect(sender.batches, hasLength(1));

    ref.notifier(sendAllMediaProvider).pause();
    block.complete();
    await run;
  });

  test('permission denied', () async {
    final sender = _FakeSender();
    final ref = container(_FakeLibrary(0, error: const MediaPermissionException()), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.error);
    expect(sender.batches, isEmpty);
  });

  test('a new run after pause starts with the unsent files', () async {
    final block = Completer<void>();
    final first = _FakeSender(block: block, confirmBeforeBlock: 10);
    final ref = container(_FakeLibrary(30), first);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await first.firstBatchStarted.future;
    ref.notifier(sendAllMediaProvider).pause();
    block.complete();
    await run;

    final second = _FakeSender();
    final ref2 = container(_FakeLibrary(30), second);
    await ref2.notifier(sendAllMediaProvider).start(_device());

    expect(second.batches.single.first, '10');
    expect(ref2.read(sendAllMediaProvider).sent, 30);
  });

  test('a busy receiver is retried', () async {
    final sender = _FakeSender(busyTimes: 2);
    final ref = container(_FakeLibrary(50), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.done);
    expect(sender.batches, hasLength(3));
    expect(ref.read(sendAllMediaProvider).sent, 50);
  });

  test('a receiver that stays busy is waited for, telling to restart it', () async {
    final sender = _FakeSender(busyTimes: sendAllMediaBusyRetries + 3);
    final ref = container(_FakeLibrary(50), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await until(() => sender.batches.length >= sendAllMediaBusyRetries + 2);
    expect(ref.read(sendAllMediaProvider).waitingReason, contains('ปิดแล้วเปิด LocalSend'));

    await run;
    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.done);
    expect(sender.batches, hasLength(sendAllMediaBusyRetries + 4));
  });

  test('a batch of only unreadable files is skipped, not fatal', () async {
    final sender = _FakeSender(unreadable: {for (var i = 0; i < 100; i++) '$i'});
    final ref = container(_FakeLibrary(250), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    final state = ref.read(sendAllMediaProvider);
    expect(state.status, SendAllMediaStatus.done);
    expect(state.sent, 150);
    expect(state.failedThisRun, 100);
  });

  test('a receiver session left by a killed app is cancelled before the run', () async {
    await history.addPendingRemoteSession('PC', 'stale');
    final sender = _FakeSender();
    final ref = container(_FakeLibrary(10), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(sender.canceledRemote, ['stale']);
    expect(await history.loadPendingRemoteSessions('PC'), isEmpty);
  });

  test('the receiver session is remembered while a batch runs', () async {
    final block = Completer<void>();
    final sender = _FakeSender(block: block);
    final ref = container(_FakeLibrary(10), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await sender.firstBatchStarted.future;
    await Future<void>.delayed(Duration.zero);
    expect(await history.loadPendingRemoteSessions('PC'), {'remote-1'});

    ref.notifier(sendAllMediaProvider).pause();
    block.complete();
    await run;
    expect(await history.loadPendingRemoteSessions('PC'), isEmpty);
  });

  test('the transfer is kept alive for the whole run', () async {
    final sender = _FakeSender(failTimes: 2);
    final ref = container(_FakeLibrary(10), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(sender.batches, hasLength(3));
    expect(keepAlive.events, ['start', 'stop']);
  });

  test('a receiver session left open is cancelled again before the busy retry', () async {
    final sender = _FakeSender(leaveFirstSessionOpen: true);
    final ref = container(_FakeLibrary(150), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    expect(sender.canceledRemote, ['remote-1']);
    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.done);
    expect(ref.read(sendAllMediaProvider).sent, 150 - 99);
    expect(await history.loadPendingRemoteSessions('PC'), isEmpty);
  });

  test('a receiver session is remembered until its cancel arrives', () async {
    final sender = _FakeSender(leaveFirstSessionOpen: true)..cancelReachesReceiver = false;
    final ref = container(_FakeLibrary(150), sender);

    final run = ref.notifier(sendAllMediaProvider).start(_device());
    await until(() => sender.batches.length >= 3);
    ref.notifier(sendAllMediaProvider).pause();
    await run;

    expect(ref.read(sendAllMediaProvider).status, SendAllMediaStatus.paused);
    expect(sender.canceledRemote.length, greaterThanOrEqualTo(2));
    expect(await history.loadPendingRemoteSessions('PC'), {'remote-1'});
  });

  test('the log tells what happened', () async {
    final sender = _FakeSender(busyTimes: 1);
    final ref = container(_FakeLibrary(10), sender);

    await ref.notifier(sendAllMediaProvider).start(_device());

    final log = ref.read(sendAllMediaProvider).log.join('\n');
    expect(log, contains('ไม่ว่าง'));
    expect(log, contains('ชุดที่ 1'));
  });
}
