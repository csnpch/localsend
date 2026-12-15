import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

final sendHistoryStoreProvider = Provider<SendHistoryStore>((ref) {
  return SendHistoryStore(() async => Directory(p.join((await getApplicationSupportDirectory()).path, 'send_all_media')));
});

/// Remembers which media assets have been sent to which device.
///
/// One append-only text file per device, one asset id per line.
/// A line is only complete once its newline is written, so a write torn by a crash
/// loses at most the asset that was being recorded, which is then simply sent again.
class SendHistoryStore {
  final Future<Directory> Function() _directory;

  /// Serializes the writes, so concurrent appends cannot interleave.
  Future<void> _pending = Future.value();

  SendHistoryStore(this._directory);

  Future<Set<String>> load(String fingerprint) async {
    await _pending;
    final file = await _file(fingerprint);
    if (!file.existsSync()) {
      return {};
    }
    final content = await file.readAsString();
    final lines = content.split('\n');
    // The last element is either empty (complete file) or a torn line.
    return lines.sublist(0, lines.length - 1).where((line) => line.isNotEmpty).toSet();
  }

  Future<void> markSent(String fingerprint, String assetId) {
    return _enqueue(() async {
      final file = await _file(fingerprint);
      await file.parent.create(recursive: true);
      await file.writeAsString('$assetId\n', mode: FileMode.append, flush: true);
    });
  }

  Future<void> clear(String fingerprint) {
    return _enqueue(() async {
      final file = await _file(fingerprint);
      if (file.existsSync()) {
        await file.delete();
      }
    });
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final result = _pending.then((_) => action());
    // A failed write must not block the following ones.
    _pending = result.catchError((_) {});
    return result;
  }

  Future<File> _file(String fingerprint) async {
    final safeName = fingerprint.replaceAll(RegExp('[^A-Za-z0-9]'), '_');
    return File(p.join((await _directory()).path, 'sent_$safeName.txt'));
  }
}
