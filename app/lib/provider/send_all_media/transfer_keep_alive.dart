import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:refena_flutter/refena_flutter.dart';

final transferKeepAliveProvider = Provider<TransferKeepAlive>((ref) => const ForegroundTransferKeepAlive());

/// Keeps the process alive for a whole run, across the sessions of its batches.
abstract class TransferKeepAlive {
  void start();

  void stop();
}

/// Holds the transfer foreground service for the run.
///
/// Every batch session registers itself too, but the service is only started by the first registration,
/// and Android 12+ rejects that while the app is in the background. Holding one registration for the
/// whole run (started from the user's tap) keeps it running between batches.
class ForegroundTransferKeepAlive implements TransferKeepAlive {
  static const _id = 'send-all-media';

  const ForegroundTransferKeepAlive();

  @override
  void start() => TransferNotification.start(sessionId: _id, receiving: false);

  @override
  void stop() => TransferNotification.stop(_id);
}
