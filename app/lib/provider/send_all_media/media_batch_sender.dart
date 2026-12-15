import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

final _logger = Logger('SendAllMedia');

const _uuid = Uuid();

final mediaBatchSenderProvider = Provider<MediaBatchSender>((ref) => SessionMediaBatchSender(ref));

class MediaBatchResult {
  /// The error of the session, if it did not end successfully.
  final String? error;

  /// The receiver refused the session because it is busy with another one.
  final bool receiverBusy;

  /// Assets that could not be read and were not sent (e.g. deleted or only in the cloud).
  final Set<String> unreadable;

  /// False if the receiver may still hold the session: it ended early, and the cancel did not reach the receiver.
  final bool remoteSessionClosed;

  const MediaBatchResult({this.error, this.receiverBusy = false, this.unreadable = const {}, this.remoteSessionClosed = true});
}

/// Sends one batch of media to a device.
abstract class MediaBatchSender {
  /// Sends [assets] to [target] and calls [onSent] for every asset the receiver confirmed.
  /// [onRemoteSession] gets the receiver's session id as soon as the receiver accepted.
  Future<MediaBatchResult> send({
    required Device target,
    required List<AssetEntity> assets,
    required void Function(String assetId) onSent,
    void Function(String remoteSessionId)? onRemoteSession,
  });

  /// Cancels the running batch, if any; a batch still being prepared does not start.
  void cancel();

  /// Tells [target] to drop a session of an earlier batch, e.g. one left open by a crash.
  /// Returns whether the receiver was reached.
  Future<bool> cancelRemote(Device target, String remoteSessionId);
}

/// Sends a batch as one ordinary background session of [sendProvider].
class SessionMediaBatchSender implements MediaBatchSender {
  final Ref _ref;
  final Future<CrossFile> Function(AssetEntity asset) _converter;
  String? _runningSessionId;
  bool _cancelRequested = false;
  Future<bool>? _cancelEnd;

  SessionMediaBatchSender(this._ref, {Future<CrossFile> Function(AssetEntity asset)? converter})
    : _converter = converter ?? CrossFileConverters.convertAssetEntity;

  @override
  Future<MediaBatchResult> send({
    required Device target,
    required List<AssetEntity> assets,
    required void Function(String assetId) onSent,
    void Function(String remoteSessionId)? onRemoteSession,
  }) async {
    _cancelRequested = false;
    _cancelEnd = null;
    final files = <CrossFile>[];
    final unreadable = <String>{};
    for (final asset in assets) {
      try {
        files.add(await _converter(asset));
      } catch (e) {
        _logger.warning('Could not read asset ${asset.id}', e);
        unreadable.add(asset.id);
      }
      if (_cancelRequested) {
        return MediaBatchResult(unreadable: unreadable);
      }
    }
    if (files.isEmpty) {
      return MediaBatchResult(unreadable: unreadable);
    }

    final sessionId = _uuid.v4();
    _runningSessionId = sessionId;
    final sendNotifier = _ref.notifier(sendProvider);
    try {
      await sendNotifier.startSession(
        target: target,
        files: files,
        background: true,
        sessionId: sessionId,
        createChecksums: false,
        onRemoteSession: onRemoteSession,
        onFileFinished: (file) {
          final id = file.asset?.id;
          if (id != null) {
            onSent(id);
          }
        },
      );
    } catch (e) {
      _logger.warning('Batch failed', e);
      final closed = await sendNotifier.endSession(sessionId);
      return MediaBatchResult(error: e.toString(), unreadable: unreadable, remoteSessionClosed: closed);
    } finally {
      _runningSessionId = null;
    }

    final cancelEnd = _cancelEnd;
    if (cancelEnd != null) {
      // Paused: the session was ended by [cancel].
      return MediaBatchResult(error: 'canceled', unreadable: unreadable, remoteSessionClosed: await cancelEnd);
    }

    // A fully successful background session has closed itself.
    final session = _ref.read(sendProvider)[sessionId];
    if (session == null) {
      return MediaBatchResult(unreadable: unreadable);
    }
    // Ending it also tells the receiver, which otherwise keeps waiting for the files that were not sent
    // and refuses the next batch as busy.
    final closed = await sendNotifier.endSession(sessionId);
    return MediaBatchResult(
      error: session.errorMessage ?? session.status.name,
      receiverBusy: session.status == SessionStatus.recipientBusy,
      unreadable: unreadable,
      remoteSessionClosed: closed,
    );
  }

  @override
  void cancel() {
    _cancelRequested = true;
    final sessionId = _runningSessionId;
    if (sessionId != null) {
      _cancelEnd = _ref.notifier(sendProvider).endSession(sessionId);
    }
  }

  @override
  Future<bool> cancelRemote(Device target, String remoteSessionId) {
    return _ref.notifier(sendProvider).cancelRemoteSession(target, remoteSessionId);
  }
}
