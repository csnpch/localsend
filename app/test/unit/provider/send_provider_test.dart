import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/cancel.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' show RsHashFileEvent;
import 'package:localsend_isolates/rust/api/http.dart';
import 'package:localsend_isolates/rust/api/model.dart' show PrepareUploadRequestDto, PrepareUploadResponseDto, ProtocolType;
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:localsend_isolates/util/notification_strings.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.mocks.dart';

class _SyncState extends Fake implements SyncState {}

class _Settings extends Fake implements SettingsState {
  final bool checksums;

  _Settings({this.checksums = false});

  @override
  bool get createChecksums => checksums;
}

class _TestSettingsService extends SettingsService {
  final bool checksums;

  _TestSettingsService(super.persistence, {this.checksums = false});

  @override
  SettingsState init() => _Settings(checksums: checksums);
}

class _CancellationToken extends Fake implements RsCancellationToken {
  @override
  void cancel() {}
}

class _RustLibApi extends Fake implements RustLibApi {
  int hashCalls = 0;

  @override
  RsCancellationToken crateApiCancelCreateCancellationToken() => _CancellationToken();

  @override
  Stream<RsHashFileEvent> crateApiCryptoHashFile({String? path, int? fileDescriptor, Uint8List? bytes, required RsCancellationToken cancelToken}) {
    hashCalls++;
    return Stream.error(UnsupportedError('no hashing in tests'));
  }
}

/// A client whose prepare-upload request is answered by the test.
class _HttpClient extends Fake implements RsHttpClient {
  final prepareUploadResponse = Completer<PrepareUploadResult>();
  final prepareUploadCalled = Completer<void>();
  final canceledSessions = <String>[];
  PrepareUploadRequestDto? payload;

  @override
  Future<PrepareUploadResult> prepareUpload({
    required ProtocolType protocol,
    required String ip,
    required int port,
    required PrepareUploadRequestDto payload,
    String? publicKey,
    String? pin,
    required RsCancellationToken cancelToken,
  }) {
    this.payload = payload;
    prepareUploadCalled.complete();
    return prepareUploadResponse.future;
  }

  bool failCancel = false;

  @override
  Future<void> cancel({required ProtocolType protocol, required String ip, required int port, required String sessionId}) async {
    if (failCancel) {
      throw Exception('unreachable');
    }
    canceledSessions.add(sessionId);
  }
}

class _HttpClientCollection extends Fake implements HttpClientCollection {
  final RsHttpClient client;

  _HttpClientCollection(this.client);

  @override
  RsHttpClient pinnedTo(String fingerprint) => client;
}

final _rustApi = _RustLibApi();

const _textFile = CrossFile(
  name: 'a.txt',
  fileType: FileType.text,
  size: 1,
  thumbnail: null,
  asset: null,
  path: null,
  bytes: [97],
  lastModified: null,
  lastAccessed: null,
);

RefenaContainer _createContainer(_HttpClient client, {bool checksums = false, Stream<HttpUploadEvent>? uploadEvents}) {
  return RefenaContainer(
    overrides: [
      persistenceProvider.overrideWithValue(MockPersistenceService()),
      settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService(), checksums: checksums)),
      httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
      deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
      parentIsolateProvider.overrideWithReducer(
        notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
        reducer: {
          IsolateDiscoveryReportOutboundAction: null,
          if (uploadEvents != null) IsolateHttpUploadFilesAction: (state) => (state, IsolateHttpUploadActionResult(taskId: 1, events: uploadEvents)),
        },
      ),
    ],
  );
}

/// Starts a background session for [_textFile] whose receiver accepts it as `remote-session`,
/// and returns the session future once the upload has begun.
Future<({Future<void> session})> _startAcceptedSession(
  RefenaContainer ref,
  _HttpClient client, {
  void Function(SendingFile file)? onFileFinished,
  void Function(String remoteSessionId)? onRemoteSession,
}) async {
  final session = ref
      .notifier(sendProvider)
      .startSession(
        target: _createDevice(fingerprint: 'target'),
        files: [_textFile],
        background: true,
        sessionId: 'local',
        onFileFinished: onFileFinished,
        onRemoteSession: onRemoteSession,
      );
  await client.prepareUploadCalled.future;
  final fileId = client.payload!.files.keys.single;
  client.prepareUploadResponse.complete(
    PrepareUploadResult(
      statusCode: 200,
      response: PrepareUploadResponseDto(sessionId: 'remote-session', files: {fileId: 'token'}),
    ),
  );
  return (session: session);
}

void main() {
  setUpAll(() {
    RustLib.initMock(api: _rustApi);
    // No foreground service in tests.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    TransferNotification.init(
      NotificationStrings(
        titleReceiving: 'receiving',
        titleSending: 'sending',
        remainingTimeMinutes: ({required m, required ss}) => '',
        remainingTimeLong: ({required h, required m}) => '',
      ),
    );
  });

  tearDownAll(() {
    debugDefaultTargetPlatformOverride = null;
  });

  test('reports the remote session and every confirmed file', () async {
    final client = _HttpClient();
    final events = StreamController<HttpUploadEvent>();
    final ref = _createContainer(client, uploadEvents: events.stream);
    addTearDown(ref.disposeContainer);
    final finished = <SendingFile>[];
    final remoteSessions = <String>[];

    final (:session) = await _startAcceptedSession(ref, client, onFileFinished: finished.add, onRemoteSession: remoteSessions.add);
    final fileId = client.payload!.files.keys.single;
    events.add(HttpUploadFileStartedEvent(fileId: fileId));
    events.add(HttpUploadFileFinishedEvent(fileId: fileId));
    await events.close();
    await session;

    expect(remoteSessions, ['remote-session']);
    expect(finished.map((f) => f.file.id), [fileId]);
    // fully successful background session closes itself
    expect(ref.read(sendProvider), isEmpty);
  });

  test('endSession tells the receiver to drop a session left open by a lost connection', () async {
    final client = _HttpClient();
    final events = StreamController<HttpUploadEvent>();
    final ref = _createContainer(client, uploadEvents: events.stream);
    addTearDown(ref.disposeContainer);

    final (:session) = await _startAcceptedSession(ref, client);
    events.addError(Exception('connection lost'));
    await events.close();
    await session;
    expect(ref.read(sendProvider)['local']!.status, SessionStatus.finishedWithErrors);

    expect(await ref.notifier(sendProvider).endSession('local'), isTrue);

    expect(client.canceledSessions, ['remote-session']);
    expect(ref.read(sendProvider), isEmpty);
  });

  test('cancelRemoteSession tells the receiver to drop a session of an earlier run', () async {
    final client = _HttpClient();
    final ref = _createContainer(client);
    addTearDown(ref.disposeContainer);

    final delivered = await ref.notifier(sendProvider).cancelRemoteSession(_createDevice(fingerprint: 'target'), 'old-remote');

    expect(client.canceledSessions, ['old-remote']);
    expect(delivered, isTrue);
  });

  test('cancelRemoteSession reports a cancel that did not reach the receiver', () async {
    final client = _HttpClient()..failCancel = true;
    final ref = _createContainer(client);
    addTearDown(ref.disposeContainer);

    final delivered = await ref.notifier(sendProvider).cancelRemoteSession(_createDevice(fingerprint: 'target'), 'old-remote');

    expect(delivered, isFalse);
  });

  test('endSession reports a cancel that did not reach the receiver', () async {
    final client = _HttpClient()..failCancel = true;
    final events = StreamController<HttpUploadEvent>();
    final ref = _createContainer(client, uploadEvents: events.stream);
    addTearDown(ref.disposeContainer);

    final (:session) = await _startAcceptedSession(ref, client);
    events.addError(Exception('connection lost'));
    await events.close();
    await session;

    expect(await ref.notifier(sendProvider).endSession('local'), isFalse);
    expect(ref.read(sendProvider), isEmpty);
  });

  test('uses the given session id', () async {
    final client = _HttpClient();
    final ref = _createContainer(client);
    addTearDown(ref.disposeContainer);

    final session = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [_textFile],
          background: true,
          sessionId: 'fixed',
        );

    await client.prepareUploadCalled.future;
    expect(ref.read(sendProvider).keys, ['fixed']);

    client.prepareUploadResponse.completeError(RsHttpClientError.statusCode(status: 403, message: 'declined'));
    await session;
    expect(ref.read(sendProvider)['fixed']!.status, SessionStatus.declined);
  });

  test('createChecksums false skips hashing even when the setting is on', () async {
    final client = _HttpClient();
    final ref = _createContainer(client, checksums: true);
    addTearDown(ref.disposeContainer);
    final hashCallsBefore = _rustApi.hashCalls;

    final session = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [_textFile],
          background: true,
          sessionId: 'no-hash',
          createChecksums: false,
        );

    await client.prepareUploadCalled.future;
    expect(_rustApi.hashCalls, hashCallsBefore);
    expect(client.payload!.files.values.single.sha256, isNull);

    ref.notifier(sendProvider).cancelSession('no-hash');
    client.prepareUploadResponse.complete(const PrepareUploadResult(statusCode: 204, response: null));
    await session;
  });

  test('the checksum setting still hashes without the override', () async {
    final client = _HttpClient();
    final ref = _createContainer(client, checksums: true);
    addTearDown(ref.disposeContainer);
    final hashCallsBefore = _rustApi.hashCalls;

    final session = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [_textFile],
          background: true,
        );

    await client.prepareUploadCalled.future;
    expect(_rustApi.hashCalls, hashCallsBefore + 1);

    ref.notifier(sendProvider).cancelSession(ref.read(sendProvider).keys.single);
    client.prepareUploadResponse.complete(const PrepareUploadResult(statusCode: 204, response: null));
    await session;
  });

  test('Should cancel the remote session when the prepare-upload response arrives after a local cancel', () async {
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(MockPersistenceService()),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {
            IsolateDiscoveryReportOutboundAction: null,
          },
        ),
      ],
    );

    final session = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [
            const CrossFile(
              name: 'a.txt',
              fileType: FileType.text,
              size: 1,
              thumbnail: null,
              asset: null,
              path: null,
              bytes: [97],
              lastModified: null,
              lastAccessed: null,
            ),
          ],
          background: true,
        );

    await client.prepareUploadCalled.future;
    final sessionId = ref.read(sendProvider).keys.single;

    ref.notifier(sendProvider).cancelSession(sessionId);
    // The receiver had already answered.
    client.prepareUploadResponse.complete(
      const PrepareUploadResult(
        statusCode: 200,
        response: PrepareUploadResponseDto(sessionId: 'remote-session', files: {'file-id': 'token'}),
      ),
    );
    await session;

    expect(ref.read(sendProvider), isEmpty);
    expect(ref.read(fileTransferProvider).getData(), isEmpty);
    expect(client.canceledSessions, ['remote-session']);
  });

  for (final text in ['Hello, 你好 👋', 'a' * 16384, 'a' * 105000, '中' * 6000]) {
    final bytes = utf8.encode(text);
    test('inline preview is bounded without losing ${bytes.length} bytes of text', () async {
      final client = _HttpClient();
      final ref = RefenaContainer(
        overrides: [
          settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
          httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
          deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
          parentIsolateProvider.overrideWithReducer(
            notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
            reducer: {IsolateDiscoveryReportOutboundAction: null},
          ),
        ],
      );
      addTearDown(ref.disposeContainer);
      final session = ref
          .notifier(sendProvider)
          .startSession(
            target: _createDevice(fingerprint: 'target'),
            files: [
              CrossFile(
                name: 'message.txt',
                fileType: FileType.text,
                size: bytes.length,
                thumbnail: null,
                asset: null,
                path: null,
                bytes: bytes,
                lastModified: null,
                lastAccessed: null,
              ),
            ],
            background: true,
          );
      await client.prepareUploadCalled.future;
      final sessionId = ref.read(sendProvider).keys.single;
      final sendingFile = ref.read(sendProvider)[sessionId]!.files.values.single;
      expect(client.payload!.files.values.single.preview, bytes.length <= 16384 ? text : isNull);
      expect(sendingFile.bytes, bytes);
      expect(sendingFile.file.size, bytes.length);

      ref.notifier(sendProvider).cancelSession(sessionId);
      client.prepareUploadResponse.complete(
        const PrepareUploadResult(
          statusCode: 200,
          response: PrepareUploadResponseDto(sessionId: 'remote', files: {}),
        ),
      );
      await session;
    });
  }
}

Device _createDevice({required String fingerprint}) {
  return Device(
    signalingId: null,
    ip: '192.168.1.2',
    version: '2.1',
    port: 53317,
    https: true,
    fingerprint: fingerprint,
    alias: 'Nice Banana',
    deviceModel: 'Pixel',
    deviceType: DeviceType.mobile,
    download: false,
    channels: [HttpChannel(host: '192.168.1.2', port: 53317, https: true)],
  );
}
