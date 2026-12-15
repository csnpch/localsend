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

  /// Files whose torn last line has already been dropped by this instance.
  final _repaired = <String>{};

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
      if (_repaired.add(file.path)) {
        await _dropTornLine(file);
      }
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

  /// Receiver sessions of this app that may still be open on the receiver, which then refuses new ones
  /// (it has no timeout). An id stays here until the receiver confirmed the cancel or the session completed.
  Future<Set<String>> loadPendingRemoteSessions(String fingerprint) async {
    await _pending;
    final file = await _pendingFile(fingerprint);
    if (!file.existsSync()) {
      return {};
    }
    return (await file.readAsLines()).map((line) => line.trim()).where((line) => line.isNotEmpty).toSet();
  }

  Future<void> addPendingRemoteSession(String fingerprint, String remoteSessionId) {
    return _enqueue(() async {
      final file = await _pendingFile(fingerprint);
      await file.parent.create(recursive: true);
      await file.writeAsString('$remoteSessionId\n', mode: FileMode.append, flush: true);
    });
  }

  Future<void> removePendingRemoteSession(String fingerprint, String remoteSessionId) {
    return _enqueue(() async {
      final file = await _pendingFile(fingerprint);
      if (!file.existsSync()) {
        return;
      }
      final rest = (await file.readAsLines()).map((line) => line.trim()).where((line) => line.isNotEmpty && line != remoteSessionId);
      if (rest.isEmpty) {
        await file.delete();
      } else {
        await file.writeAsString('${rest.join('\n')}\n', flush: true);
      }
    });
  }

  /// Cuts a line torn by a crash, so the next append does not merge with it into a different id.
  static Future<void> _dropTornLine(File file) async {
    if (!file.existsSync()) {
      return;
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty || bytes.last == 0x0A) {
      return;
    }
    final keep = bytes.lastIndexOf(0x0A) + 1;
    final raf = await file.open(mode: FileMode.append);
    try {
      await raf.truncate(keep);
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final result = _pending.then((_) => action());
    // A failed write must not block the following ones.
    _pending = result.catchError((_) {});
    return result;
  }

  Future<File> _file(String fingerprint) async {
    return File(p.join((await _directory()).path, 'sent_${_safeName(fingerprint)}.txt'));
  }

  Future<File> _pendingFile(String fingerprint) async {
    return File(p.join((await _directory()).path, 'pending_${_safeName(fingerprint)}.txt'));
  }

  static String _safeName(String fingerprint) => fingerprint.replaceAll(RegExp('[^A-Za-z0-9]'), '_');
}
