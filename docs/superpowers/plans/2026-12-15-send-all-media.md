# Send All Media Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One tap on Android sends every photo and video, oldest first, to a chosen device in batches of 100, remembering per file what was sent so a later run continues where the last one stopped.

**Architecture:** A new `sendAllMediaProvider` (Refena `Notifier`) loops: load all media → drop ids already in the per-device history → take the next 100 → hand them to a batch sender that runs one ordinary background `SendNotifier.startSession` (checksums off) → record each file the receiver confirmed → next batch. `SendNotifier.startSession` gets three optional parameters so the runner can name the session, skip checksums and hear about each finished file. A new page on the Send tab starts, shows and pauses the run.

**Tech Stack:** Flutter/Dart, Refena, `photo_manager` (via `wechat_assets_picker`, already a dependency), `path_provider`, `wakelock_plus`, `package:test`.

**Spec:** `docs/superpowers/specs/2026-12-15-send-all-media-design.md`

## Global Constraints

- Always `fvm flutter` / `fvm dart`, run from `app/`. Format at 150 columns: `fvm dart format lib test`.
- Android only: the entry button is shown only when `defaultTargetPlatform == TargetPlatform.android`.
- Batch size is one constant: `const sendAllMediaBatchSize = 100;`.
- A file is recorded as sent only from `HttpUploadFileFinishedEvent` (receiver confirmed). Never on start, progress or session end.
- No changes to the receiver, the protocol, Rust, or `packages/`.
- Strings are hard-coded (Thai), no slang/i18n entries.
- Existing behaviour of `startSession` must be unchanged when the new parameters are omitted.

## Review Focus

1. **PC unreachable / Quick Save off (declined, busy, timeout):** a batch where nothing was confirmed stops the run with the session's error message instead of looping forever. → Task 3 test `stops with the error when a batch confirms nothing`.
2. **App killed mid-file:** that file is not in the history and is the first one sent on the next run; the history file survives a torn last line. → Task 1 test `ignores a torn last line`, Task 3 test `resumes after the already sent ids`.
3. **Some files fail inside a batch (deleted meanwhile, cloud-only asset with no origin file):** the run continues with the next batch and does not pick those ids again in the same run, so it terminates. → Task 3 test `does not retry failed ids in the same run`.
4. **Pause while a batch is uploading:** the running session is cancelled, nothing more is sent, state becomes `paused`, and files confirmed before the cancel stay recorded. → Task 3 test `pause cancels the running batch and keeps confirmed ids`.
5. **History of one device must not skip files for another device** (e.g. sending to a new PC): history is keyed by target fingerprint. → Task 1 test `keeps devices apart`.

---

### Task 0: Toolchain

No flutter toolchain is installed in this container.

- [ ] **Step 1:** Install fvm from its GitHub release (standalone linux-x64 tarball) into `~/.fvm-bin` and add it to `PATH`. Then, from the repo root, run `fvm install` (reads `.fvmrc`, `3.41.9`).
- [ ] **Step 2:** From `app/`: `fvm flutter pub get`. Expected: resolves without errors.
- [ ] **Step 3:** Baseline: `fvm flutter test test/unit/provider/send_provider_test.dart`. Expected: all pass. If the baseline cannot run here, report that and continue with `fvm flutter analyze` as the gate.

No commit.

### Task 1: Per-device send history

**Files:**
- Create: `app/lib/provider/send_all_media/send_history_store.dart`
- Test: `app/test/unit/provider/send_all_media/send_history_store_test.dart`

**Interfaces:**
- Produces:
  - `class SendHistoryStore { SendHistoryStore(Future<Directory> Function() directory); Future<Set<String>> load(String fingerprint); Future<void> markSent(String fingerprint, String assetId); Future<void> clear(String fingerprint); }`
  - `final sendHistoryStoreProvider = Provider<SendHistoryStore>((ref) => SendHistoryStore(() async => Directory(p.join((await getApplicationSupportDirectory()).path, 'send_all_media'))));`

Storage: one append-only text file per device, `sent_<fingerprint with every char outside [A-Za-z0-9] replaced by _>.txt`, one asset id per line. `markSent` appends `'$id\n'` with `flush: true` (creating the directory if missing); `load` reads lines, ignores empty ones, and ignores a last line that does not end in `\n` (torn write). Writes to one file are serialized (chain on a `Future`) so concurrent `markSent` calls cannot interleave. (Builder's call over the spec's "debounced/atomic JSON": append-only is crash-safe and does not rewrite thousands of ids per file.)

- [ ] **Step 1: Write the failing tests** (use `Directory.systemTemp.createTempSync()`):
  - `load returns empty for an unknown device` → `expect(await store.load('AB'), isEmpty)`
  - `markSent then load` → after `markSent('AB','1')`, `markSent('AB','2')`: `expect(await store.load('AB'), {'1','2'})`; a fresh `SendHistoryStore` on the same dir returns the same set.
  - `keeps devices apart` → `markSent('AB','1')`: `expect(await store.load('CD'), isEmpty)`
  - `ignores a torn last line` → write `'1\n2\n3'` directly into the device file: `expect(await store.load('AB'), {'1','2'})`
  - `concurrent markSent keeps every id` → `await Future.wait([for (i in 0..<50) store.markSent('AB','$i')])`: load has 50 ids.
  - `clear forgets one device only` → ids for `AB` and `CD`, `clear('AB')`: `AB` empty, `CD` unchanged.
  - `fingerprint with path characters stays inside the directory` → `markSent('../x/y','1')`: the only file created is directly inside the temp dir.
- [ ] **Step 2:** `fvm flutter test test/unit/provider/send_all_media/send_history_store_test.dart` → FAIL (file missing).
- [ ] **Step 3:** Implement `SendHistoryStore` and `sendHistoryStoreProvider`.
- [ ] **Step 4:** Same command → PASS.
- [ ] **Step 5:** Commit `feat(send-all-media): per-device send history`.

### Task 2: SendNotifier hooks

**Files:**
- Modify: `app/lib/provider/network/send_provider.dart` (`startSession`, the `HttpUploadFileFinishedEvent` case in `_sendFiles`)
- Test: `app/test/unit/provider/send_provider_test.dart`

**Interfaces:**
- Produces: `Future<void> startSession({required Device target, required List<CrossFile> files, required bool background, String? sessionId, bool? createChecksums, void Function(SendingFile file)? onFileFinished})`
  - `sessionId`: used instead of `_uuid.v4()` when given.
  - `createChecksums`: overrides `settingsProvider.createChecksums` when non-null.
  - `onFileFinished`: called once per file on `HttpUploadFileFinishedEvent`, after the status is set to `finished`, with `state[sessionId]!.files[event.fileId]!` (skip the call if either is null). Store the callback per session in a private `Map<String, void Function(SendingFile)>`, removed in `closeSession`; this keeps `SendSessionState` (a mappable model) unchanged.
  - Background sessions still close themselves on full success (`_finish`), and stay in state with `finishedWithErrors`/`declined`/… otherwise: the caller reads that and calls `closeSession`.

- [ ] **Step 1: Write the failing tests** in the existing harness (`_HttpClient`, `_TestSettingsService`):
  - `uses the given session id` → start with `sessionId: 'fixed'`, await `client.prepareUploadCalled.future`: `expect(ref.read(sendProvider).keys, ['fixed'])`. Then answer 403 and await: `ref.read(sendProvider)['fixed']!.status == SessionStatus.declined`.
  - `createChecksums false skips hashing even when the setting is on` → a `_Settings` variant whose `createChecksums` is `true`, start with `createChecksums: false`: the prepare-upload request is sent (`prepareUploadCalled` completes) and `payload!.files.values.single.sha256` is `null`.
- [ ] **Step 2:** `fvm flutter test test/unit/provider/send_provider_test.dart` → the two new tests FAIL (unknown named parameters).
- [ ] **Step 3:** Add the three parameters and the finished-file callback.
- [ ] **Step 4:** Same command → all PASS, old tests included.
- [ ] **Step 5:** Commit `feat(send): optional session id, checksum override and finished-file callback`.

`onFileFinished` has no unit test (it needs the upload isolate); it is checked in review and in the manual test of Task 5.

### Task 3: The run (batching, history, pause)

**Files:**
- Create: `app/lib/provider/send_all_media/send_all_media_provider.dart`
- Create: `app/lib/provider/send_all_media/media_batch_sender.dart`
- Create: `app/lib/provider/send_all_media/media_library.dart`
- Test: `app/test/unit/provider/send_all_media/send_all_media_provider_test.dart`

**Interfaces:**
- Consumes: `SendHistoryStore` / `sendHistoryStoreProvider` (Task 1); `startSession(... sessionId, createChecksums, onFileFinished)` (Task 2); `CrossFileConverters.convertAssetEntity`; `SendNotifier.cancelSession`, `closeSession`.
- Produces:
  - `media_library.dart`: `abstract class MediaLibrary { Future<List<AssetEntity>> loadAll(); }` throwing `MediaPermissionException` when access is denied; `class PhotoManagerMediaLibrary implements MediaLibrary`; `final mediaLibraryProvider = Provider<MediaLibrary>((ref) => PhotoManagerMediaLibrary());`. Implementation: `PhotoManager.requestPermissionExtend` with the same `PermissionRequestOption` as `_pickMedia` in `lib/util/native/file_picker.dart`; `getAssetPathList(type: RequestType.common, onlyAll: true, filterOption: FilterOptionGroup(orders: [const OrderOption(type: OrderOptionType.createDate, asc: true)]))`; page through the "all" path with `getAssetListPaged(page: i, size: 500)`; dedupe by `id`. A `PermissionState.limited` result is allowed but sets `bool get lastLoadWasLimited`.
  - `media_batch_sender.dart`: `abstract class MediaBatchSender { Future<String?> send({required Device target, required List<AssetEntity> assets, required void Function(String assetId) onSent}); void cancel(); }` — returns the session's error message (or `null`). `class SessionMediaBatchSender implements MediaBatchSender` built from `Ref`: converts each asset with `convertAssetEntity` (an asset that throws or has no origin file is logged and left out), starts a background session with a fresh uuid, `createChecksums: false`, `onFileFinished: (f) => onSent(f.asset!.id)`; after it returns, if the session is still in `sendProvider` it reads `errorMessage ?? status.name` and calls `closeSession`. `cancel()` calls `cancelSession` on the running session id. `final mediaBatchSenderProvider = Provider<MediaBatchSender>((ref) => SessionMediaBatchSender(ref));`
  - `send_all_media_provider.dart`:
    - `const sendAllMediaBatchSize = 100;`
    - `enum SendAllMediaStatus { idle, loading, running, pausing, paused, done, error }`
    - `class SendAllMediaState { final SendAllMediaStatus status; final Device? target; final int total; final int sent; final int failedThisRun; final int batch; final String? errorMessage; final bool limitedAccess; copyWith(...) }` (hand-written, no codegen)
    - `final sendAllMediaProvider = NotifierProvider<SendAllMediaNotifier, SendAllMediaState>((ref) => SendAllMediaNotifier());`
    - `SendAllMediaNotifier`: `Future<void> start(Device target)` (no-op while `loading`/`running`/`pausing`), `void pause()`, `Future<void> resetHistory(Device target)`, `Future<int> sentCount(Device target)`.

Run algorithm (`start`):

```
status=loading; all = mediaLibrary.loadAll()        // MediaPermissionException → error
sent = history.load(fp); skipped = {}
total = all.length; sent count = |all ∩ sent|; status=running
loop:
  if pause requested → status=paused; return
  next = first sendAllMediaBatchSize assets in `all` order whose id ∉ sent ∪ skipped
  if next empty → status=done; return
  batch++; confirmed = {}
  error = sender.send(target, next, onSent: id → confirmed.add(id); sent.add(id); history.markSent(fp,id); state.sent++)
  skipped.addAll(next.ids − confirmed); failedThisRun = |skipped|
  if pause requested → status=paused; return
  if confirmed empty → status=error, errorMessage = error ?? 'ส่งไม่สำเร็จ'; return
```

`pause()`: sets the request flag, `status=pausing`, calls `sender.cancel()`.

- [ ] **Step 1: Write the failing tests** with a `_FakeLibrary` (fixed list of `AssetEntity(id: '$i', typeInt: 1, width: 1, height: 1)`), an in-memory `_FakeHistory extends SendHistoryStore` (or a temp dir), and a `_FakeSender` that records batches and confirms per a rule; override the three providers in a `RefenaContainer`:
  - `sends everything in batches of 100, oldest first` → 250 assets, sender confirms all: batches have sizes `[100, 100, 50]`, ids in library order, final `status == done`, `sent == 250`, history holds 250 ids.
  - `resumes after the already sent ids` → history pre-filled with ids `0..149` of 250: first batch starts at id `'150'`, total batches 1, `sent == 250`.
  - `does not retry failed ids in the same run` → sender never confirms id `'5'`: run ends `done`, id `'5'` sent to the sender exactly once, `failedThisRun == 1`, history lacks `'5'`.
  - `stops with the error when a batch confirms nothing` → sender confirms none and returns `'declined'`: `status == error`, `errorMessage == 'declined'`, sender called once.
  - `pause cancels the running batch and keeps confirmed ids` → sender confirms ids `0..9` of the first batch, then awaits a completer; call `pause()`: `sender.cancelCalled`, completing the batch ends with `status == paused`, history holds exactly `0..9`, no second batch.
  - `start while running is ignored` → two `start` calls before the first batch completes: sender sees one first batch.
  - `permission denied` → library throws `MediaPermissionException`: `status == error`.
- [ ] **Step 2:** `fvm flutter test test/unit/provider/send_all_media/send_all_media_provider_test.dart` → FAIL.
- [ ] **Step 3:** Implement `media_library.dart`, `media_batch_sender.dart`, `send_all_media_provider.dart`.
- [ ] **Step 4:** Same command → PASS.
- [ ] **Step 5:** Commit `feat(send-all-media): batch runner with resume and pause`.

### Task 4: Page and entry button

**Files:**
- Create: `app/lib/pages/send_all_media_page.dart`
- Modify: `app/lib/pages/tabs/send_tab.dart` (add one `BigButton` after the picker buttons in the empty-selection branch)

**Interfaces:**
- Consumes: `sendAllMediaProvider` and its methods (Task 3); `nearbyDevicesProvider`, `favoritesProvider`, `DeviceListTile`.

Page (`SendAllMediaPage`, `StatefulWidget`):
- Title "ส่งมีเดียทั้งหมด".
- When status is `idle`, `done`, `paused` or `error`: a hint "เปิด Quick Save บนเครื่องปลายทางก่อน และปิดการประหยัดแบตของแอปนี้"; the error/limited-access message if any; the list of nearby devices (`DeviceListTile`, tap → `start(device)`); for the last target a "ล้างประวัติ" `TextButton` with a confirm dialog → `resetHistory`.
- When `loading`/`running`/`pausing`: target alias, `LinearProgressIndicator(value: sent/total)`, text "ส่งแล้ว {sent} / {total} · ชุดที่ {batch}" and "ไม่สำเร็จรอบนี้ {failedThisRun}" when > 0, and a "หยุดชั่วคราว" button → `pause()`.
- `WakelockPlus.enable()` while `running`, `disable()` otherwise and in `dispose`.

Entry: in `send_tab.dart`, when `defaultTargetPlatform == TargetPlatform.android`, add `BigButton(icon: Icons.perm_media, label: 'ส่งมีเดียทั้งหมด', filled: false, onTap: () => context.push(() => const SendAllMediaPage()))` to the same `ResponsiveWrapView`.

- [ ] **Step 1:** Implement the page and the button.
- [ ] **Step 2:** `fvm dart format lib test` then `fvm flutter analyze`. Expected: no new issues.
- [ ] **Step 3:** `fvm flutter test`. Expected: whole suite passes.
- [ ] **Step 4:** Commit `feat(send-all-media): page and Send tab entry`.

### Task 5: Manual check (user, on device)

Building the APK needs the Android SDK and the Rust toolchain, which this container does not have. The user builds and runs:

- [ ] `fvm flutter build apk --release` (from `app/`), install, PC has Quick Save on.
- [ ] Start a run; after a few batches, kill the app; reopen, start again: the count continues and the PC does not receive duplicates of finished files.
- [ ] Pause and resume; turn PC Wi-Fi off mid-run: the run stops with an error, and starting again continues.
