# Send all media (Android): design

Personal build, not intended for upstream.

## Intent

Send every photo and video on the Android phone to one chosen device (the owner's Windows PC running LocalSend with
Quick Save on), oldest first, with a single tap: no picking, no 999 limit. Remember which files are already sent so that,
after a crash, a disconnect or a pause, tapping again continues with the files that are left.

## Goals

- One button on the Send tab (Android only): "Send all media" → pick target device → runs to the end on its own.
- Files are sent in batches of 100 (one LocalSend session per batch), each batch starting as soon as the previous one ends.
- Progress is remembered per file, per target device, and survives app restarts.
- A progress view: sent / total, current batch, pause (stop after cancelling the current batch) and "reset history".

## Non-goals

- No change to the receiver, the protocol or the Rust core.
- No resuming of a half-sent file: a file that did not finish is sent again from the start.
- iOS and desktop are out of scope.
- Not suitable for upstream (LocalSend does not accept AI-generated features).

## Anti-goals

- A file must never be marked as sent unless the receiver confirmed it (`HttpUploadFileFinishedEvent`).
- Must not need the receiver to tap "accept" per batch (relies on Quick Save on the PC).

## Constraints

- The receiver handles one session at a time, so batches run strictly one after another.
- `startSession` hashes every file before asking the receiver; in this mode checksums are skipped so a batch starts
  immediately.
- Android may kill a long-running app; the existing foreground service and wakelock stay in use, and the user is advised
  to disable battery optimisation for the app.

## Approaches

- **A. Enumerate media with PhotoManager, send in batches (chosen).** No picker, no limit, per-file resume. Needs new
  enumeration and batch-control code; reuses the existing send pipeline.
- B. Drive the existing asset picker to select 999 at a time. The picker cannot be driven from code, so it needs the same
  enumeration as A plus opening the picker each batch. Rejected.
- C. One session with every file. Long wait before the first byte (convert + hash thousands of files), and one failure
  ends the whole run. Rejected.

Batch size 100 chosen over 999: resume is per file regardless, and smaller batches start sooner and use less memory.
It is a single constant.

## The design

- **Enumeration:** `PhotoManager` (already a dependency) lists all images and videos across all albums ("all" path),
  ordered by creation date ascending; deduplicated by `AssetEntity.id`.
- **History store:** a JSON file in the app support directory, keyed by target fingerprint, holding the set of sent asset
  ids. Written after every finished file (debounced/atomic write so a crash cannot corrupt it).
- **Batch runner:** a new provider that loops: take the next 100 unsent assets → convert to `CrossFile` → call
  `SendNotifier.startSession(..., background: true)` with checksums off → listen to per-file finished events and record
  each id → when the session ends, continue with the next batch. Stops when nothing is left, on pause, or when a batch
  fails entirely (then shows the error; tapping again resumes).
- Files that fail inside a batch are not recorded and are retried on the next run, not in a loop within the same run.
- **UI:** button on the Send tab → device picker (nearby devices / favorites) → progress page.

## Left to the builder

- Exact hook for per-file success (extend `SendNotifier` with an optional callback, or read `fileTransferProvider`
  statuses when the session ends).
- Strings may be hard-coded in Thai/English (personal build), no i18n required.
