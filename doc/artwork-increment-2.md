# Increment 2: Song Artwork

Implemented December 3, 2026. Changes are local to the Flutter and hardware repositories. No Radxa deployment or physical acceptance has been performed. Increment 1 remains approved; queue behavior is unchanged. Increments 3–5 are not implemented.

## Root causes

- The song-information editor explicitly disabled artwork selection/removal whenever a hardware service was present. The three-dot menu had no dedicated Change Artwork action.
- `LibraryController` rejected artwork updates for remote songs, even though local picking, validation, preview, and storage already existed.
- The hardware had no artwork upload, download, removal, or managed storage API. Its current-song projection also stripped the artwork reference over Wi-Fi.
- Flutter's image reader accessed only its local store. Reconnect synchronization copied database metadata but could not fetch image bytes.
- Library synchronization refreshed library/playlist controllers without refreshing all dependent song presentations. An older in-flight library snapshot could also overwrite a newer confirmed artwork receipt.

## Delivered behavior

**Flutter:** The song's three-dot menu now includes Change Artwork. The dialog offers Choose Image, preview, Remove Artwork, Save, and Cancel. Selection/removal stays a draft until Save; Cancel preserves existing artwork. The existing song-information editor uses the same functionality. The original theme, default artwork, picker, image preview, and MVC architecture are reused.

PNG/JPEG images must decode successfully, be no larger than 5 MiB, and have dimensions no greater than 4096 × 4096. Busy operations display an indeterminate progress indicator, disable duplicate submissions, and preserve drafts after failure. Selecting a file never uploads it before confirmation.

**Hardware:** Immutable images are stored in a private `artwork/` directory beside the configured database, normally under the existing application state directory. Files are separate from music. `SONG.artwork_path` contains `artwork:///` plus an opaque 32-character ID; removal sets it to null. No schema version change, migration, new table, additional database, audio-tag edit, or original audio-file modification occurs.

Uploads are staged separately, bounded to two active uploads, checked for complete length and SHA-256, checked for format/header dimensions, and decoded through the existing GStreamer PNG/JPEG elements with a five-second wait limit. Image validation and transfer do not hold the playback/database mutex. Short database callbacks check the expected existing artwork reference before changing it.

The image and its directory are synced before the database reference commits. Failed transfers and failed database updates retain the previous reference. Cleanup collects unreferenced managed images after successful commits/removal and on startup; staging expires after ten inactive minutes when another artwork request arrives and is removed on startup. Missing decoders reject the commit. If artwork storage cannot initialize securely, artwork capabilities remain unavailable while ordinary playback remains usable.

**Synchronization:** Uploads/downloads use bounded chunks on existing authenticated Wi-Fi. Successful saves update the local song cache and notify dependent views. Existing library, playlist, Now Playing, mini-player, queue, and statistics presentations refresh without reloading audio or changing queue entries. This adds no listening-activity collection.

Missing images download on demand into the existing persistent local artwork store. Concurrent reads for one image share a download, and downloads are serialized to avoid exhausting hardware connections. Only complete, validated images enter the cache; native cache files use unique temporary files before rename. Cached images remain usable offline. Reconnection retries image readers and synchronizes authoritative metadata through the existing workflow.

A lost commit/removal response is reconciled by reading the hardware library and comparing the reserved target reference. It is never automatically replayed. Confirmed hardware saves remain successful when optional local image caching fails, with a warning. A generation guard prevents an older in-flight library snapshot from replacing a subsequently confirmed song receipt.

## API contract

Protocol version, HTTPS/WSS authentication, certificate validation, request-body limits, enrollment, Wi-Fi settings, and recovery services are unchanged. The new commands are capability-gated and Wi-Fi only:

| Operation | Request | Response |
| --- | --- | --- |
| `artworkBegin` | `song_id`, `size`, `sha256`, `expected_artwork_path` | `upload_id`, reserved `artwork_path`, `chunk_size` |
| `artworkChunk` | `upload_id`, sequential `offset`, `data_base64` | `accepted`, next `offset` |
| `artworkCommit` | `upload_id` | `accepted`, confirmed `song` |
| `artworkAbort` | `upload_id` | `accepted`; no committed-image deletion |
| `artworkRead` | `artwork_id`, `offset` | `offset`, `size`, `data_base64`; first chunk also supplies `sha256` |
| `artworkRemove` | `song_id`, `expected_artwork_path` | `accepted`, confirmed `song` with null artwork |

Decoded chunks are at most 64 KiB. IDs and offsets are validated; reads are restricted to generated images referenced by a song. Files are opened without following symlinks. The API accepts no artwork filesystem path. Expected-reference conflicts, incomplete/expired uploads, checksum errors, invalid formats, and invalid dimensions are rejected. See [the hardware protocol](../../Hardward/docs/protocol.md#song-artwork-increment-2) for complete semantics.

## Files changed

Paths relative to `cta2000/`:

- `lib/backend/app_dependencies.dart`
- `lib/backend/controllers/library_controller.dart`
- `lib/backend/models/device_models.dart`
- `lib/backend/services/artwork/artwork_service.dart`
- `lib/backend/services/artwork/device_artwork_service.dart` — new
- `lib/backend/services/artwork/native_artwork_store.dart`
- `lib/backend/services/device/device_music_service.dart`
- `lib/frontend/widgets/application_binding.dart`
- `lib/frontend/widgets/design_widgets.dart`
- `lib/frontend/widgets/song_editors.dart`
- `doc/device-protocol.md`
- `doc/artwork-increment-2.md` — this report

Paths relative to `Hardward/`:

- `CMakeLists.txt`
- `src/services/artwork.hpp` and `src/services/artwork.cpp` — new
- `src/services/library.hpp` and `src/services/library.cpp`
- `src/controllers/device.hpp` and `src/controllers/device.cpp`
- `docs/dependencies.md`
- `docs/protocol.md`

Test sources retained locally under existing Git-ignore rules:

- `cta2000/test/device_artwork_test.dart` — new
- `cta2000/test/increment71_frontend_test.dart`
- `cta2000/test/support/integrated_fixture.dart`
- `Hardward/tests/artwork_test.cpp` — new

Both repositories already ignore their test directories. This increment does not change that policy, commit, or push anything. Preserve the local test sources separately when reproducing tests on another computer; a fresh checkout does not contain them.

## Automated verification

- Full Flutter suite: **325 passed; 3 optional integration checks skipped**. Skipped checks require opt-in LAN discovery or disposable local backend/Wi-Fi fixtures.
- Flutter analysis: **no issues**.
- Hardware build: **passed** using the existing Debian x86-64 WSL `build-queue/` test directory.
- CTest: **4/4 passed** — artwork, core, NetworkManager mock D-Bus, and BlueZ mock D-Bus.

Artwork tests cover valid PNG/JPEG decoding, multi-chunk upload/download, invalid data and dimensions, oversized input, incomplete uploads, bad offsets/base64/checksums, database-update failures, conflicting edits, expiry/abort, new service/database connection persistence, symlink rejection, and unavailable artwork storage without losing playback. Hardware checks confirm unchanged queue identities, playing state, position, and original audio bytes during replacement/removal. Image validation uses real local GStreamer decoders; playback assertions use a fake audio engine.

Flutter checks cover confirmed cache updates/removal, failed transfers, lost commit replies without replay, optional cache-write failures, deduplicated downloads, corrupt downloads, disconnected/unsupported hardware, native-cache persistence, and delayed pre-save library responses. UI checks exercise the new menu, preview/cancellation, save/removal, propagation to existing playback/statistics data and queue artwork, and unchanged audio commands. Existing queue and screen-layout regressions remain passing.

Reproduction commands from the Flutter repository:

```powershell
flutter analyze --no-pub
flutter test --no-pub
```

From the existing Linux test build, with the local test sources available:

```sh
cmake --build build-queue -j2
ctest --test-dir build-queue --output-on-failure
```

Local `build/` contained a partial cache without a Makefile and incomplete compiler include detection; configuration/build attempts there failed. Verification reused the already working `build-queue/` directory without cleaning it or creating another build directory. The Radxa commands below use its existing working `build/` directory and preserve its cached build type. Do not copy Windows/WSL build caches to the Radxa.

The sandboxed Flutter launcher has previously stalled before starting Dart; verification invoked the installed Flutter tooling snapshot with its installed Dart executable and package configuration. No SDK, OS packages, credentials, or Radxa configuration were changed.

## Exact incremental deployment

Deploy hardware before the Flutter app. First publish/transfer the reviewed source changes through the existing workflow. No commit, push, SSH connection, installation, or service restart was performed here.

On the Radxa, as the existing `radxa` user, use the checkout recorded in the existing deployment guide. If a command fails, stop and inspect its output:

```sh
cd /home/radxa/Projects/LocalMP3HardwareCode
git status --short
git pull --ff-only
gst-inspect-1.0 pngdec
gst-inspect-1.0 jpegdec
cmake --build build --target cta2000 -j2
```

Resolve local checkout changes/divergence before pulling; do not reset or clean them. The pull assumes the reviewed hardware revision has been committed and pushed first. If transferring sources directly, omit the pull. Check decoder availability before installation; no decoder packages are installed automatically. Use `-j1` if memory is constrained.

This reuses `build/`, builds only the application target, and lets CMake regenerate changed build rules automatically. Do not run a clean build, change the build type, remove the cache, or create a new build directory.

After the build succeeds:

```sh
systemctl --user stop cta2000.service
sudo cmake --install build
systemctl --user start cta2000.service
systemctl --user status cta2000.service --no-pager
journalctl --user -u cta2000.service -b -n 100 --no-pager
```

Do not rerun `configure.py`, replace startup/service/policy files, reset trust, regenerate certificates, modify NetworkManager profiles, or change the recovery hotspot. The service stop ends the existing in-memory playback session; recreate the listening/queue test setup afterward. Previously committed artwork and database records persist.

On Windows, from the Flutter repository:

```powershell
cd C:\Users\crist\Moblie_Appication\CT-A2000\cta2000
flutter build windows --release --no-pub
```

After a successful app build, launch it separately:

```powershell
& .\build\windows\x64\runner\Release\cta2000.exe
```

## Physical acceptance — pending

1. Connect using existing trusted Wi-Fi. Start an existing song and queue several upcoming entries, including a duplicate. Record the playing position and order.
2. Open that song's three-dot menu → Change Artwork → Choose Image. Select a PNG. Confirm that its preview appears, then Cancel. Verify existing artwork, playback, and queue order are unchanged.
3. Repeat and Save. Verify artwork immediately in the library, Now Playing, mini-player, queue duplicates, and any existing statistics entries for that song. Confirm the song does not restart or pause and the queue order remains intact.
4. Replace it with a JPEG and repeat the checks. Also exercise artwork selection through Edit Song Information.
5. Choose Remove Artwork, inspect the default preview, and Cancel. Confirm custom artwork remains. Repeat and Save; all requested screens should show their existing default artwork.
6. Save custom artwork again. Close/reopen Flutter and reconnect. Restart the hardware service and reconnect. Confirm the same artwork persists after both restarts. A cold device reboot should also preserve it.
7. Disconnect the app while keeping a song cached. Verify cached artwork remains visible. Attempt a change and confirm a clear error without a false success or damaged existing reference. Reconnect and retry.
8. Interrupt Wi-Fi during a larger image upload. Verify the previous artwork remains unless the hardware had already committed the new image. Reconnect/refresh before retrying an uncertain result; confirm no automatic duplicate operation occurs.
9. Try an unsupported file, a damaged image, an image over 5 MiB, and dimensions over 4096. Confirm rejection with existing artwork preserved. Cancelling the system file picker must also preserve it.
10. Remove artwork, restart both sides, and verify the default remains. Optionally clear only the app's image cache through a controlled test environment, reconnect, and verify custom images redownload from the Radxa when referenced.
11. Verify audio-file content/checksums remain unchanged after replacement/removal. Confirm normal approved queue selection, removal, ordering, and hardware-driven next-track playback still work.
12. On a supported phone build, repeat picker, preview, confirmation, cancellation, and restart checks using its system file picker. This increment does not add missing platform projects.

## Remaining limitations

- No physical Radxa operation, ARM64 build, audible playback test, radio interruption test, native Windows release build, or phone-device test was performed for this increment.
- PNG/JPEG only; no HEIC/WebP conversion or camera capture. The existing system file picker supplies image selection. Existing Android scaffolding/browser hardware limitations are unchanged.
- Missing/unreachable/invalid image data displays existing default artwork; cached valid images remain available offline. No offline artwork writes or automatic mutation replay is supported.
- Save-time transfer progress is indeterminate. Uploads restart after a failed transfer rather than resuming. Abandoned staging is cleaned on a later artwork request or backend startup.
- Old local cache entries are not aggressively garbage-collected by this increment. Hardware orphan collection is limited to managed generated filenames and never touches audio files.
- Filesystem/power-loss behavior is designed around durable rename-before-reference ordering and SQLite transactions; a real power-cut test and real disk-full test were not performed.
- Physical acceptance is required before Increment 3. Stop after Increment 2 and wait for owner testing and approval.
