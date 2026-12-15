import 'package:localsend_app/provider/send_all_media/media_batch_sender.dart';
import 'package:localsend_app/provider/send_all_media/media_library.dart';
import 'package:localsend_app/provider/send_all_media/send_history_store.dart';
import 'package:localsend_app/provider/send_all_media/transfer_keep_alive.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';

final _logger = Logger('SendAllMedia');

/// The number of files sent per session.
const sendAllMediaBatchSize = 100;

/// How often a batch is retried while the receiver is still busy, e.g. finishing the previous session.
const sendAllMediaBusyRetries = 5;

enum SendAllMediaStatus { idle, loading, running, pausing, paused, done, error }

class SendAllMediaState {
  final SendAllMediaStatus status;
  final Device? target;
  final int total;
  final int sent;
  final int failedThisRun;
  final int batch;
  final String? errorMessage;
  final bool limitedAccess;

  const SendAllMediaState({
    this.status = SendAllMediaStatus.idle,
    this.target,
    this.total = 0,
    this.sent = 0,
    this.failedThisRun = 0,
    this.batch = 0,
    this.errorMessage,
    this.limitedAccess = false,
  });

  bool get isActive => const {SendAllMediaStatus.loading, SendAllMediaStatus.running, SendAllMediaStatus.pausing}.contains(status);

  SendAllMediaState copyWith({
    SendAllMediaStatus? status,
    Device? target,
    int? total,
    int? sent,
    int? failedThisRun,
    int? batch,
    String? Function()? errorMessage,
    bool? limitedAccess,
  }) {
    return SendAllMediaState(
      status: status ?? this.status,
      target: target ?? this.target,
      total: total ?? this.total,
      sent: sent ?? this.sent,
      failedThisRun: failedThisRun ?? this.failedThisRun,
      batch: batch ?? this.batch,
      errorMessage: errorMessage != null ? errorMessage() : this.errorMessage,
      limitedAccess: limitedAccess ?? this.limitedAccess,
    );
  }
}

final sendAllMediaProvider = NotifierProvider<SendAllMediaNotifier, SendAllMediaState>((ref) => SendAllMediaNotifier());

/// Sends every photo and video to one device, batch after batch,
/// skipping what the history says was already sent to that device.
class SendAllMediaNotifier extends Notifier<SendAllMediaState> {
  final Duration busyRetryDelay;
  bool _pauseRequested = false;

  SendAllMediaNotifier({this.busyRetryDelay = const Duration(seconds: 2)});

  @override
  SendAllMediaState init() => const SendAllMediaState();

  Future<void> start(Device target) async {
    if (state.isActive) {
      return;
    }
    _pauseRequested = false;
    final keepAlive = ref.read(transferKeepAliveProvider);
    // Started from the user's tap while the app is in the foreground, see [TransferKeepAlive].
    keepAlive.start();
    try {
      await _run(target);
    } finally {
      keepAlive.stop();
    }
  }

  Future<void> _run(Device target) async {
    final library = ref.read(mediaLibraryProvider);
    final history = ref.read(sendHistoryStoreProvider);
    final sender = ref.read(mediaBatchSenderProvider);
    final fingerprint = target.fingerprint;

    state = SendAllMediaState(status: SendAllMediaStatus.loading, target: target);

    try {
      // A batch interrupted by a crash leaves its session open on the receiver, which then refuses new ones.
      final stale = await history.loadPendingRemoteSession(fingerprint);
      if (stale != null) {
        await sender.cancelRemote(target, stale);
        await history.clearPendingRemoteSession(fingerprint);
      }

      final all = await library.loadAll();
      final sent = await history.load(fingerprint);
      final skipped = <String>{};

      if (_pauseRequested) {
        state = state.copyWith(status: SendAllMediaStatus.paused);
        return;
      }

      state = state.copyWith(
        status: SendAllMediaStatus.running,
        total: all.length,
        sent: all.where((a) => sent.contains(a.id)).length,
        limitedAccess: library.lastLoadWasLimited,
      );

      var busyRetries = 0;
      while (true) {
        if (_pauseRequested) {
          state = state.copyWith(status: SendAllMediaStatus.paused);
          return;
        }

        final next = all.where((a) => !sent.contains(a.id) && !skipped.contains(a.id)).take(sendAllMediaBatchSize).toList();
        if (next.isEmpty) {
          state = state.copyWith(status: SendAllMediaStatus.done);
          return;
        }

        if (busyRetries == 0) {
          state = state.copyWith(batch: state.batch + 1);
        }
        final confirmed = <String>{};
        final writes = <Future<void>>[];
        final result = await sender.send(
          target: target,
          assets: next,
          onRemoteSession: (remoteSessionId) => writes.add(history.savePendingRemoteSession(fingerprint, remoteSessionId)),
          onSent: (id) {
            if (!confirmed.add(id)) {
              return;
            }
            sent.add(id);
            writes.add(history.markSent(fingerprint, id));
            state = state.copyWith(sent: state.sent + 1);
          },
        );
        await Future.wait(writes);
        // The sender has ended the session with the receiver.
        await history.clearPendingRemoteSession(fingerprint);

        if (_pauseRequested) {
          state = state.copyWith(status: SendAllMediaStatus.paused);
          return;
        }

        if (result.receiverBusy && confirmed.isEmpty) {
          if (busyRetries < sendAllMediaBusyRetries) {
            busyRetries++;
            await Future<void>.delayed(busyRetryDelay);
            continue;
          }
          state = state.copyWith(status: SendAllMediaStatus.error, errorMessage: () => 'เครื่องปลายทางไม่ว่าง (${result.error})');
          return;
        }
        busyRetries = 0;

        skipped.addAll(next.map((a) => a.id).where((id) => !confirmed.contains(id)));
        state = state.copyWith(failedThisRun: skipped.length);

        final allUnreadable = result.unreadable.length == next.length;
        if (confirmed.isEmpty && !allUnreadable) {
          state = state.copyWith(status: SendAllMediaStatus.error, errorMessage: () => result.error ?? 'ส่งไม่สำเร็จ');
          return;
        }
      }
    } catch (e, st) {
      _logger.warning('Send all media failed', e, st);
      state = state.copyWith(status: SendAllMediaStatus.error, errorMessage: () => e.toString());
    }
  }

  void pause() {
    if (!state.isActive) {
      return;
    }
    _pauseRequested = true;
    state = state.copyWith(status: SendAllMediaStatus.pausing);
    ref.read(mediaBatchSenderProvider).cancel();
  }

  Future<void> resetHistory(Device target) async {
    if (state.isActive) {
      return;
    }
    await ref.read(sendHistoryStoreProvider).clear(target.fingerprint);
    state = const SendAllMediaState();
  }

  Future<int> sentCount(Device target) async {
    return (await ref.read(sendHistoryStoreProvider).load(target.fingerprint)).length;
  }
}
