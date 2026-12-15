import 'dart:async';

import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/send_all_media/media_batch_sender.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

/// Records the calls of [SessionMediaBatchSender] and plays a scripted session.
class _FakeSendNotifier extends SendNotifier {
  /// Status the session is left in; null means it closed itself (full success).
  SessionStatus? leaveStatus;
  String? leaveError;
  String? remoteSessionId;
  bool confirmAll = true;
  Completer<void>? block;
  bool cancelDelivered = true;

  final startedFiles = <List<CrossFile>>[];
  final endedSessions = <String>[];

  @override
  Future<void> startSession({
    required Device target,
    required List<CrossFile> files,
    required bool background,
    String? sessionId,
    bool? createChecksums,
    void Function(SendingFile file)? onFileFinished,
    void Function(String remoteSessionId)? onRemoteSession,
  }) async {
    startedFiles.add(files);
    final id = sessionId!;
    state = {
      ...state,
      id: SendSessionState(
        sessionId: id,
        remoteSessionId: remoteSessionId,
        background: background,
        status: SessionStatus.sending,
        target: target,
        files: {},
        hashedFileCount: files.length,
        startTime: null,
        endTime: null,
        sendingTasks: null,
        errorMessage: null,
      ),
    };
    if (remoteSessionId != null) {
      onRemoteSession?.call(remoteSessionId!);
    }
    if (block != null) {
      await block!.future;
      return;
    }
    if (confirmAll) {
      for (final file in files) {
        onFileFinished?.call(_sendingFile(file));
      }
    }
    final status = leaveStatus;
    if (status == null) {
      state = {...state}..remove(id);
    } else {
      state = {...state, id: state[id]!.copyWith(status: status, errorMessage: leaveError)};
    }
  }

  @override
  Future<bool> endSession(String sessionId) async {
    endedSessions.add(sessionId);
    state = {...state}..remove(sessionId);
    return cancelDelivered;
  }
}

SendingFile _sendingFile(CrossFile file) {
  return SendingFile(
    file: FileDto(id: file.name, fileName: file.name, size: file.size, fileType: file.fileType, hash: null, preview: null, metadata: null),
    token: 'token',
    thumbnail: null,
    asset: file.asset,
    path: file.path,
    bytes: null,
    errorMessage: null,
  );
}

AssetEntity _asset(String id) => AssetEntity(id: id, typeInt: 1, width: 1, height: 1);

Future<CrossFile> _convert(AssetEntity asset) async {
  return CrossFile(
    name: '${asset.id}.jpg',
    fileType: FileType.image,
    size: 1,
    thumbnail: null,
    asset: asset,
    path: '/media/${asset.id}.jpg',
    bytes: null,
    lastModified: null,
    lastAccessed: null,
  );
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
  late _FakeSendNotifier notifier;
  late RefenaContainer ref;

  setUp(() {
    notifier = _FakeSendNotifier();
    ref = RefenaContainer(overrides: [sendProvider.overrideWithNotifier((ref) => notifier)]);
  });

  tearDown(() => ref.disposeContainer());

  SessionMediaBatchSender sender({Future<CrossFile> Function(AssetEntity)? converter}) {
    return ref.read(Provider((ref) => SessionMediaBatchSender(ref, converter: converter ?? _convert)));
  }

  test('forwards the remote session and every confirmed asset', () async {
    notifier.remoteSessionId = 'r1';
    final sent = <String>[];
    final remote = <String>[];

    final result = await sender().send(target: _device(), assets: [_asset('1'), _asset('2')], onSent: sent.add, onRemoteSession: remote.add);

    expect(sent, ['1', '2']);
    expect(remote, ['r1']);
    expect(result.error, isNull);
    expect(result.receiverBusy, isFalse);
    expect(result.remoteSessionClosed, isTrue);
    expect(notifier.endedSessions, isEmpty);
  });

  test('a session left open is ended with the receiver', () async {
    notifier.leaveStatus = SessionStatus.finishedWithErrors;
    notifier.leaveError = 'connection lost';

    final result = await sender().send(target: _device(), assets: [_asset('1')], onSent: (_) {});

    expect(result.error, 'connection lost');
    expect(result.remoteSessionClosed, isTrue);
    expect(notifier.endedSessions, hasLength(1));
    expect(ref.read(sendProvider), isEmpty);
  });

  test('a cancel that did not reach the receiver is reported', () async {
    notifier.leaveStatus = SessionStatus.finishedWithErrors;
    notifier.cancelDelivered = false;

    final result = await sender().send(target: _device(), assets: [_asset('1')], onSent: (_) {});

    expect(result.remoteSessionClosed, isFalse);
  });

  test('a busy receiver is reported', () async {
    notifier.leaveStatus = SessionStatus.recipientBusy;
    notifier.confirmAll = false;

    final result = await sender().send(target: _device(), assets: [_asset('1')], onSent: (_) {});

    expect(result.receiverBusy, isTrue);
  });

  test('no session starts when no asset is readable', () async {
    final result = await sender(converter: (_) async => throw StateError('gone')).send(
      target: _device(),
      assets: [_asset('1'), _asset('2')],
      onSent: (_) {},
    );

    expect(notifier.startedFiles, isEmpty);
    expect(result.unreadable, {'1', '2'});
  });

  test('unreadable assets are left out and reported', () async {
    final result = await sender(
      converter: (asset) async => asset.id == '2' ? throw StateError('gone') : _convert(asset),
    ).send(target: _device(), assets: [_asset('1'), _asset('2'), _asset('3')], onSent: (_) {});

    expect(notifier.startedFiles.single.map((f) => f.asset!.id), ['1', '3']);
    expect(result.unreadable, {'2'});
  });

  test('cancel while converting starts no session', () async {
    final converting = Completer<void>();
    final proceed = Completer<void>();
    final batchSender = sender(
      converter: (asset) async {
        if (!converting.isCompleted) {
          converting.complete();
        }
        await proceed.future;
        return _convert(asset);
      },
    );

    final result = batchSender.send(target: _device(), assets: [_asset('1'), _asset('2')], onSent: (_) {});
    await converting.future;
    batchSender.cancel();
    proceed.complete();
    await result;

    expect(notifier.startedFiles, isEmpty);
  });

  test('cancel during the session ends it with the receiver', () async {
    notifier.block = Completer<void>();
    final batchSender = sender();

    final result = batchSender.send(target: _device(), assets: [_asset('1')], onSent: (_) {});
    await Future<void>.delayed(Duration.zero);
    batchSender.cancel();
    notifier.block!.complete();
    await result;

    expect(notifier.endedSessions, hasLength(1));
  });
}
