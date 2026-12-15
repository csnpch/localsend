import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

final _logger = Logger('SendAllMedia');

const _uuid = Uuid();

final mediaBatchSenderProvider = Provider<MediaBatchSender>((ref) => SessionMediaBatchSender(ref));

/// Sends one batch of media to a device.
abstract class MediaBatchSender {
  /// Sends [assets] to [target] and calls [onSent] for every asset the receiver confirmed.
  /// Returns the error of the session, or null.
  Future<String?> send({required Device target, required List<AssetEntity> assets, required void Function(String assetId) onSent});

  /// Cancels the running batch, if any.
  void cancel();
}

/// Sends a batch as one ordinary background session of [sendProvider].
class SessionMediaBatchSender implements MediaBatchSender {
  final Ref _ref;
  String? _runningSessionId;

  SessionMediaBatchSender(this._ref);

  @override
  Future<String?> send({required Device target, required List<AssetEntity> assets, required void Function(String assetId) onSent}) async {
    final files = <CrossFile>[];
    for (final asset in assets) {
      try {
        files.add(await CrossFileConverters.convertAssetEntity(asset));
      } catch (e) {
        // e.g. deleted meanwhile, or only in the cloud
        _logger.warning('Could not read asset ${asset.id}', e);
      }
    }
    if (files.isEmpty) {
      return 'อ่านไฟล์ในชุดนี้ไม่ได้';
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
        onFileFinished: (file) {
          final id = file.asset?.id;
          if (id != null) {
            onSent(id);
          }
        },
      );
    } catch (e) {
      _logger.warning('Batch failed', e);
      sendNotifier.closeSession(sessionId);
      return e.toString();
    } finally {
      _runningSessionId = null;
    }

    // A fully successful background session has closed itself.
    final session = _ref.read(sendProvider)[sessionId];
    if (session == null) {
      return null;
    }
    final error = session.errorMessage ?? session.status.name;
    sendNotifier.closeSession(sessionId);
    return error;
  }

  @override
  void cancel() {
    final sessionId = _runningSessionId;
    if (sessionId != null) {
      _ref.notifier(sendProvider).cancelSession(sessionId);
    }
  }
}
