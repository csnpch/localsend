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

const _maxLogLines = 100;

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

  /// What happened, newest last, for troubleshooting.
  final List<String> log;

  const SendAllMediaState({
    this.status = SendAllMediaStatus.idle,
    this.target,
    this.total = 0,
    this.sent = 0,
    this.failedThisRun = 0,
    this.batch = 0,
    this.errorMessage,
    this.limitedAccess = false,
    this.log = const [],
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
    List<String>? log,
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
      log: log ?? this.log,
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

    state = SendAllMediaState(status: SendAllMediaStatus.loading, target: target, log: state.log);
    _log('เริ่มส่งไป ${target.alias}');

    try {
      // A batch interrupted by a crash or a lost connection leaves its session open on the receiver,
      // which then refuses every new one until it is cancelled (it has no timeout).
      await _cancelOpenRemoteSessions(target);

      final all = await library.loadAll();
      final sent = await history.load(fingerprint);
      final skipped = <String>{};

      if (_pauseRequested) {
        _setPaused();
        return;
      }

      state = state.copyWith(
        status: SendAllMediaStatus.running,
        total: all.length,
        sent: all.where((a) => sent.contains(a.id)).length,
        limitedAccess: library.lastLoadWasLimited,
      );
      _log('พบ ${all.length} ไฟล์ ส่งแล้ว ${state.sent}');

      var busyRetries = 0;
      while (true) {
        if (_pauseRequested) {
          _setPaused();
          return;
        }

        final next = all.where((a) => !sent.contains(a.id) && !skipped.contains(a.id)).take(sendAllMediaBatchSize).toList();
        if (next.isEmpty) {
          state = state.copyWith(status: SendAllMediaStatus.done);
          _log('ส่งครบแล้ว');
          return;
        }

        if (busyRetries == 0) {
          state = state.copyWith(batch: state.batch + 1);
        }
        final confirmed = <String>{};
        final writes = <Future<void>>[];
        String? remoteSessionId;
        final result = await sender.send(
          target: target,
          assets: next,
          onRemoteSession: (id) {
            remoteSessionId = id;
            writes.add(history.addPendingRemoteSession(fingerprint, id));
          },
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
        final remoteId = remoteSessionId;
        if (remoteId != null) {
          if (result.remoteSessionClosed) {
            await history.removePendingRemoteSession(fingerprint, remoteId);
          } else {
            _log('ชุดที่ ${state.batch}: ยกเลิก session บนเครื่องปลายทางไม่สำเร็จ จะลองใหม่');
          }
        }
        _log(
          'ชุดที่ ${state.batch}: ส่งได้ ${confirmed.length}/${next.length}'
          '${result.unreadable.isEmpty ? '' : ' อ่านไม่ได้ ${result.unreadable.length}'}'
          '${result.error == null ? '' : ' (${result.error})'}',
        );

        if (_pauseRequested) {
          _setPaused();
          return;
        }

        if (result.receiverBusy && confirmed.isEmpty) {
          if (busyRetries < sendAllMediaBusyRetries) {
            busyRetries++;
            _log('เครื่องปลายทางไม่ว่าง ลองใหม่ครั้งที่ $busyRetries');
            // The receiver may still hold a session of ours whose cancel did not arrive.
            await _cancelOpenRemoteSessions(target);
            await Future<void>.delayed(busyRetryDelay);
            continue;
          }
          state = state.copyWith(
            status: SendAllMediaStatus.error,
            errorMessage: () => 'เครื่องปลายทางไม่ว่าง (${result.error}) ถ้ายังเป็นอยู่ ให้ปิดแล้วเปิด LocalSend บนเครื่องปลายทางใหม่',
          );
          _log('หยุด: เครื่องปลายทางไม่ว่าง');
          return;
        }
        busyRetries = 0;

        skipped.addAll(next.map((a) => a.id).where((id) => !confirmed.contains(id)));
        state = state.copyWith(failedThisRun: skipped.length);

        final allUnreadable = result.unreadable.length == next.length;
        if (confirmed.isEmpty && !allUnreadable) {
          state = state.copyWith(status: SendAllMediaStatus.error, errorMessage: () => result.error ?? 'ส่งไม่สำเร็จ');
          _log('หยุด: ${result.error ?? 'ส่งไม่สำเร็จ'}');
          return;
        }
      }
    } catch (e, st) {
      _logger.warning('Send all media failed', e, st);
      state = state.copyWith(status: SendAllMediaStatus.error, errorMessage: () => e.toString());
      _log('หยุด: $e');
    }
  }

  /// Cancels the receiver sessions of ours that may still be open; keeps those the receiver did not confirm.
  Future<void> _cancelOpenRemoteSessions(Device target) async {
    final history = ref.read(sendHistoryStoreProvider);
    final sender = ref.read(mediaBatchSenderProvider);
    for (final id in await history.loadPendingRemoteSessions(target.fingerprint)) {
      if (await sender.cancelRemote(target, id)) {
        await history.removePendingRemoteSession(target.fingerprint, id);
        _log('ยกเลิก session ที่ค้างบนเครื่องปลายทางแล้ว');
      } else {
        _log('ยกเลิก session ที่ค้างบนเครื่องปลายทางไม่สำเร็จ');
      }
    }
  }

  void _setPaused() {
    state = state.copyWith(status: SendAllMediaStatus.paused);
    _log('หยุดชั่วคราว');
  }

  void _log(String message) {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final line = '${two(now.hour)}:${two(now.minute)}:${two(now.second)} $message';
    final log = [...state.log, line];
    state = state.copyWith(log: log.length > _maxLogLines ? log.sublist(log.length - _maxLogLines) : log);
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
