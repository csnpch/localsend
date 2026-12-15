import 'dart:io';

import 'package:localsend_app/provider/send_all_media/send_history_store.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late SendHistoryStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('send_history_test');
    store = SendHistoryStore(() async => dir);
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  test('load returns empty for an unknown device', () async {
    expect(await store.load('AB'), isEmpty);
  });

  test('markSent then load', () async {
    await store.markSent('AB', '1');
    await store.markSent('AB', '2');

    expect(await store.load('AB'), {'1', '2'});
    expect(await SendHistoryStore(() async => dir).load('AB'), {'1', '2'});
  });

  test('keeps devices apart', () async {
    await store.markSent('AB', '1');

    expect(await store.load('CD'), isEmpty);
  });

  test('ignores a torn last line', () async {
    await store.markSent('AB', '0');
    final file = dir.listSync().whereType<File>().single;
    file.writeAsStringSync('1\n2\n3');

    expect(await store.load('AB'), {'1', '2'});
  });

  test('concurrent markSent keeps every id', () async {
    await Future.wait([for (var i = 0; i < 50; i++) store.markSent('AB', '$i')]);

    expect(await store.load('AB'), {for (var i = 0; i < 50; i++) '$i'});
  });

  test('clear forgets one device only', () async {
    await store.markSent('AB', '1');
    await store.markSent('CD', '2');

    await store.clear('AB');

    expect(await store.load('AB'), isEmpty);
    expect(await store.load('CD'), {'2'});
  });

  test('fingerprint with path characters stays inside the directory', () async {
    await store.markSent('../x/y', '1');

    final entries = dir.listSync(recursive: true);
    expect(entries, hasLength(1));
    expect(entries.single, isA<File>());
    expect(entries.single.parent.path, dir.path);
    expect(await store.load('../x/y'), {'1'});
  });

  test('an append after a torn line does not merge with it', () async {
    await store.markSent('AB', '0');
    final file = dir.listSync().whereType<File>().single;
    file.writeAsStringSync('1\n2\n3');

    await SendHistoryStore(() async => dir).markSent('AB', '4');

    expect(await store.load('AB'), {'1', '2', '4'});
  });

  test('pending remote sessions per device', () async {
    expect(await store.loadPendingRemoteSessions('AB'), isEmpty);

    await store.addPendingRemoteSession('AB', 'r1');
    await store.addPendingRemoteSession('AB', 'r2');
    expect(await store.loadPendingRemoteSessions('AB'), {'r1', 'r2'});
    expect(await store.loadPendingRemoteSessions('CD'), isEmpty);
    expect(await store.load('AB'), isEmpty);

    await store.removePendingRemoteSession('AB', 'r1');
    expect(await store.loadPendingRemoteSessions('AB'), {'r2'});
    expect(await SendHistoryStore(() async => dir).loadPendingRemoteSessions('AB'), {'r2'});
  });
}
