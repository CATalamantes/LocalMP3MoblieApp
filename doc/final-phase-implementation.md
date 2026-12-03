# Final phase: Increments 3–5

Completed locally December 3, 2026, in `cta2000` and `Hardward`. This report supersedes the Increment 2 report's instruction to wait before Increment 3: the owner explicitly approved all remaining increments, offline editing, and additive technical migrations. No SSH, Radxa connection, deployment, publishing, commit, or push was performed. No deployment or publishing procedure is required by this phase. No new hardware components are required.

## Delivered behavior

### Increment 3: Connections and persistent editing

Connections now presents CT-A2000 with one connection state, its current or explicitly last-known player network, Connect/Reconnect, Disconnect, Wi-Fi Settings, Advanced Settings, and Forget Device. A remembered player is distinguished from an authenticated reachable player. Technical identity, host, discovery and enrollment controls live in Advanced; visible BLE connection controls were removed while the existing underlying transport remains available. The established dark blue/red theme and MVC organization are retained.

Intentional Disconnect is saved in the existing device settings and survives application restart. Automatic reconnection honors it until explicit Connect/Reconnect. Unreachable devices can be forgotten locally with an explanation that remote authorization cannot be revoked; reachable forgetting first requests hardware revocation. Cached library data and pending edits are retained.

Song title/artist, manual lyrics, custom artwork/removal and ordinary playlists can be edited offline. Favorites remain ordinary playlists. Edits immediately update local views and enter a durable SQLite outbox in the same transaction. Pending status and synchronization errors are visible. Playback and queue commands still require hardware confirmation; offline edits never synthesize playback or listening activity.

Reconnection uses a confirmed baseline, local desired value and current hardware value. Local-only fields are sent, hardware-only fields are pulled, independent fields merge, and simultaneous changes to the same field use the hardware value automatically. Playlist name and description are separate fields; the ordered entry list is one content field. Stable entry IDs preserve duplicate song occurrences. Hardware song deletion wins over a stale local edit; playlist references to removed hardware songs are filtered.

Requests are serialized, submitted payloads are persisted before transmission, and hardware receipts resolve uncertain responses. Acknowledgment removes only the matching queued edit. Later edits made during synchronization remain pending. Artwork uses the existing picker, validation, preview, immutable storage and transfer API. Confirmed upload identities are carried into subsequent queued edits, including after a lost response, so changing a local reference to a hardware reference cannot discard a later replacement.

### Increment 4: Player Wi-Fi

A dedicated Player Wi-Fi page displays the current network, Radxa scan results, signal indicators, security locks, saved profiles, refresh and Other Network. Join dialogs support open, personal WPA/WPA2-compatible and WPA3 networks, hidden SSIDs, password visibility, validation, Join and Cancel. Enterprise/unsupported security is identified and cannot be submitted. Active profiles and the protected recovery hotspot cannot be forgotten.

SSID validation uses 1–32 UTF-8 bytes; personal passwords use 8–63 UTF-8 bytes. Whitespace is preserved. Passwords are transient dialog/request data and are never written to recovery preferences or displayed in diagnostics. Hidden settings survive profile credential changes, and an open request cannot silently reuse a secured saved profile.

Network changes retain the existing hardware NetworkManager checkpoint, rollback, confirmation and hotspot recovery. The app persists only a per-player operation nonce and start time, restores recovery on startup, rediscovers and authenticates the same player, and confirms only a matching operation. It does not resubmit a password after an uncertain response. Recovery explains when the phone/computer must join the player's network. After a bounded three-minute search, it retains recovery context and offers Resume. Hardware rollback remains independent of the app.

### Increment 5: Actual listening statistics

GStreamer now supplies actual monotonic playing intervals, excluding paused, buffering and seeking intervals. Media position is never used to infer listening time. The hardware records activity with Flutter closed or disconnected. Pause/resume retains one session; selecting/restarting a source creates a new session. Queue reordering, artwork edits and reconnecting do not create sessions.

Each session counts once after the shorter of 30 seconds or half a positive known duration; unknown duration uses 30 seconds. Cumulative milliseconds and the counted flag update the same existing history row periodically (about five seconds), at boundaries and at threshold crossings. Existing history IDs prevent synchronization duplicates. Backend restart preserves saved history and retains the existing idle-on-restart playback behavior.

Statistics now show database-backed total listening time, counted plays, unique tracks, unique artists, top tracks/artists by play count, per-song counts, recently played tracks, and newest-first history with artwork, dates and partial/counted status. History supports Load More; totals and rankings include all matching stored rows, independently of the visible history limit. Empty states use real zero totals. Hardware history revision events and reconnect refresh these views, while cached statistics remain available offline.

## Root causes

- The original Connections panel combined consumer actions with identity, BLE, discovery and provisioning details. Disconnect was only transient, so recovery could undo an intentional disconnect.
- Metadata/lyrics/playlist flows used immediate remote writes and snapshot replacement, with no durable local baseline, mutation journal, conflict policy or committed-operation receipts. Interrupted writes therefore lacked safe persistent reconciliation.
- Artwork references change when local bytes are uploaded. Without identity normalization, a later queued replacement could look like a simultaneous hardware edit. This integration edge case is now covered by normal and lost-confirmation tests.
- The previous manual SSID/password dialogs created text controllers outside the dialog and disposed them after `await showDialog`. That future resolves before the reverse route animation has removed its text fields. Rebuilding on keyboard-inset change during dismissal reproduced `TextEditingController used after being disposed`. The new StatefulWidget owns controllers until its actual disposal and returns immutable input before starting network work. `manual_ssid_regression_test.dart` verifies dismissal with an inset change; `test/reproductions/manual_ssid_legacy.dart` retains the isolated old-code reproduction outside the default suite.
- Network switching could lose its response and endpoint without an app-persisted correlation token. The app could not safely distinguish its own checkpoint from other network state. Nonce-based recovery fixes that without retaining or replaying credentials.
- Hardware playback did not populate real listening history. Existing Flutter aggregation could read history, but the screen lacked complete unique-artist/track, artist-ranking and detailed history presentations.
- New receipt regression tests exposed a C++ single-JSON-argument binding ambiguity. Receipt lookups now explicitly build SQL parameter arrays; SQL binding rejects non-array arguments, and the related legacy playlist deletion binding is corrected. Artwork receipts also bind the exact operation name.

## Database, API and dependencies

Both databases migrate from version 1 to 2 additively. `SONG`, `PLAYLIST`, `PLAYLIST_ENTRY`, `LISTENING_HISTORY`, their data and existing relationships are retained. No domain column is removed or rewritten by migration. Custom artwork still uses `SONG.artwork_path`; audio files/tags are not modified.

| Location | Added technical table | Purpose |
| --- | --- | --- |
| Flutter | `SYNC_BASE(device_id,kind,entity_id,value)` | Confirmed editable baselines and persisted cache ownership |
| Flutter | `SYNC_OUTBOX(sequence,operation_id,device_id,kind,entity_id,base,desired,submitted,artwork_submitted)` | Ordered durable edits, deletion tombstones and uncertain submissions |
| Hardware | `SYNC_RECEIPT(operation_id,request_hash,result)` | Atomic mutation results for safe retries and recovery |

The existing authenticated Wi-Fi endpoint, protocol version 1, certificate/identity checks and trusted enrollment are retained. Capability-gated `syncApply` adds transactional compare-and-set for editable song fields and playlists; `syncReceipt` retrieves prior committed results. Exact repeats return the original result; changed-payload ID reuse is rejected. Optional `operation_id` on artwork commit/removal stores a receipt atomically with the song reference. The Wi-Fi API adds hidden-profile intent, a client operation nonce, current profile identity and SSID bytes. Events add non-secret network state and a history revision. Full payloads and failure semantics are in [the hardware protocol](../../Hardward/docs/protocol.md) and [Flutter contract update](device-protocol.md#final-phase-current-synchronization-and-network-contract).

No new package, database engine, service or system dependency was added. Existing SQLite, SharedPreferences, GStreamer, NetworkManager/GIO, authenticated transports and artwork services are reused.

## File inventory

Paths below are relative to each repository. The Flutter working tree already contained the approved Increment 2 work; its artwork/report changes are preserved alongside these integrations.

| Repository/area | Files |
| --- | --- |
| Flutter composition | `lib/backend/app_dependencies.dart` |
| Controllers | `lib/backend/controllers/device_controller.dart`, `library_controller.dart`, `lyrics_controller.dart`, new `wifi_controller.dart` |
| Models | `lib/backend/models/device_models.dart`, `listening_statistics.dart` |
| Database/synchronization | `lib/backend/services/database/music_database.dart`, `local_music_repository.dart`; `lib/backend/services/device/connection_manager.dart`, `device_contracts.dart`, `device_music_service.dart`, `pairing_service.dart` |
| Artwork integration/preserved Increment 2 | `lib/backend/services/artwork/device_artwork_service.dart`, `artwork_service.dart`, `native_artwork_store.dart` |
| Pages | `lib/frontend/pages/connection_pages.dart`, `wifi_settings_page.dart`, `device_pages.dart`, `library_pages.dart`, `statistics_page.dart` |
| View orchestration/editing | `lib/frontend/widgets/application_binding.dart`, `hardware_device_panel.dart`, `song_editors.dart`, `design_widgets.dart` |
| Flutter documentation | `doc/device-protocol.md`, this report; existing `doc/artwork-increment-2.md` preserved |
| Hardware controller | `src/controllers/device.cpp`, `device.hpp` |
| Hardware network | `src/platform/linux.cpp`, `linux.hpp` |
| Hardware services | `src/services/library.cpp`, `library.hpp`, `artwork.cpp`, `artwork.hpp`, `playback.cpp`, `playback.hpp`, new `listening_clock.hpp` |
| Hardware build/documentation | `CMakeLists.txt`, `docs/protocol.md` |

New Flutter verification files: `test/offline_sync_test.dart`, `offline_restart_test.dart`, `connections_consumer_test.dart`, `wifi_settings_test.dart`, `manual_ssid_regression_test.dart`, `final_statistics_test.dart`, and the isolated legacy reproduction. Existing database/device-sync/artwork/frontend expectations and the lifecycle/integrated fixtures were updated for the additive schema and new statistics. New hardware tests: `tests/sync_test.cpp`, `listening_test.cpp`; artwork and NetworkManager tests were extended. Existing queue/core, authentication, BlueZ and artwork regressions remain in the suites. Both repositories already ignore their test directories and generated logs; that policy was preserved, so these verification files remain local.

## Automated verification

The increments were implemented sequentially with regression checkpoints before proceeding:

| Checkpoint | Flutter | Hardware |
| --- | --- | --- |
| Increment 3 | 328 passed, 3 optional skips | Existing 4/4 CTest suites passed |
| Increment 4 | 333 passed, 3 optional skips | Existing 4/4 CTest suites passed |
| Final Increments 3–5 | **341 passed, 3 optional skips**; analysis **no issues** | **6/6 CTest suites passed**; application built successfully |

Final CTest suites: synchronization, listening, artwork, core, NetworkManager mock D-Bus, BlueZ mock D-Bus. The listening suite includes deterministic clock/threshold/buffering/seek/session/restart tests and real local clocked GStreamer WAV playback through `fakesink`, including pause/resume and a forward seek. This is not speaker or Radxa verification. Migration/restart tests preserve song/artwork/playlist/history data; retry tests cover receipt replay, changed-payload rejection, lost confirmations, duplicate playlist occurrences and sequential artwork replacements. The full Flutter suite includes the existing queue/artwork regressions and 17-screen responsive/text-scale integration checks.

The three skips are existing opt-in checks: live LAN DNS-SD reachability, disposable local backend protocol fixture, and disposable local Wi-Fi enrollment fixture. Their required external fixtures were not started. No physical tests are represented by these skips or the passing doubles. Test logs are `final-regression.log`, `final-focused.log`, `analysis-final-phase.log` in Flutter; hardware build log is `build-queue/final-build.log`.

Local verification uses the existing SDK and existing `Hardward/build-queue` CMake cache. No clean/reconfiguration/dependency reinstall was performed for the final run. From each repository, the equivalent standard commands are:

```powershell
# cta2000: installed Flutter SDK, existing packages
flutter analyze --no-pub
flutter test --no-pub

# Hardward: local WSL Debian only, existing incremental test build
wsl -d Debian -- bash -lc 'cd /mnt/c/Users/crist/Moblie_Appication/CT-A2000/Hardward && cmake --build build-queue -j2 && ctest --test-dir build-queue --output-on-failure'
```

The Windows Flutter batch launcher stalled in this execution environment. The completed runs invoked its installed Dart executable and `flutter_tools.snapshot` directly, with the same `analyze/test --no-pub` arguments. `git diff --check` passed in both working trees. No release/ARM64 build is claimed.

## Combined physical testing checklist (not performed)

1. Verify the migrated hardware/app retain existing songs, duplicate playlist entries, artwork and history. Confirm original audio checksums are unchanged. Check library, Now Playing, mini-player, queue and song statistics artwork.
2. Connect to remembered hardware, make it unreachable, and inspect saved/disconnected/reconnecting/error states. Disconnect intentionally, restart the app, and confirm it stays disconnected until Reconnect. Check Advanced host/discovery/enrollment and reachable/offline Forget explanations.
3. Offline, edit song information/lyrics/artwork and playlists/favorites; restart the app and confirm changes/pending status remain. Reconnect and verify synchronization without duplicate occurrences. Repeat with two successive artwork replacements and removal.
4. While disconnected, edit different fields on the hardware and app, then the same field on both. Confirm independent changes merge and simultaneous same-field/ordered-content conflicts resolve to hardware. Interrupt transfer/confirmation and restart each side; pending data should remain and receipts should prevent duplicate application.
5. On the player Wi-Fi page, scan and inspect current/available/saved networks, signal and security. Test open, personal and hidden networks, password visibility, cancellation, invalid names/passwords, and repeated dialog opening/closing while the software keyboard changes.
6. Switch networks, move the companion onto the matching network, and verify authenticated rediscovery/confirmation. Lose the response or close/reopen the app during switching. Try wrong passwords/unavailable networks, allow rollback, and verify previous-network/hotspot recovery and Resume. Check that active/hotspot profiles cannot be forgotten and passwords do not enter persistent recovery data or logs.
7. Play with Flutter closed. Pause/resume, buffer if reproducible, seek forward/backward, skip, repeat a track and allow automatic advancement. Check actual listened time rather than seek position; threshold count should occur once per session and a new source session should count separately.
8. Reorder only upcoming queue entries and change artwork during playback. Confirm current occurrence, playback position, approved next-track behavior and listening session remain intact.
9. Restart the app/hardware, synchronize repeatedly and inspect totals, unique tracks/artists, rankings, song counts, recents and newest-first history/Load More. Check empty history, offline cached statistics and persistence around checkpoint boundaries.
10. Repeat image selection and network-dialog checks on supported native desktop/phone builds. Perform actual radio interruption, audio-output and abrupt power-loss checks separately from these local automated results.

## Remaining limitations

- No physical Radxa access, real NetworkManager/radio switch, speaker output, native Windows release, ARM64 build, or phone-device test was performed. Local D-Bus doubles cannot prove driver/password/hotspot behavior on the installed Radxa image.
- Listening measures GStreamer's actual playing state, not acoustic output or whether a listener hears it. Abrupt termination can lose the last unflushed interval (normally about five seconds); synchronous I/O can delay checkpoint persistence. Accurate calendar dates require the hardware clock to be correct.
- Recovery searches for three minutes, then needs Resume and potentially a companion network change. Enterprise Wi-Fi, WEP, 64-hex raw PSKs and provisioning from an unsupported platform are outside the new join UI. Existing browser hardware restrictions and missing platform scaffolding remain unchanged.
- Offline edits synchronize only to their bound player. Pending data for another player blocks synchronization instead of being silently uploaded elsewhere. Forget does not discard it. No multi-player cache-switching or pending-edit discard UI is added.
- Conflicts resolve automatically to hardware; there is no conflict history/undo UI. Playlist membership/order is deliberately one conflict field. Four consecutive compare-and-set conflicts defer the operation for a later retry.
- Receipts/outbox history and old image caches have no new aggressive garbage collection; committed outbox rows are removed, but hardware receipts are retained. Artwork transfer progress remains indeterminate and interrupted uploads restart rather than resume.
- Statistics use the existing database's session-start date filtering; sessions spanning a date boundary are not split into separate calendar rows. Artist names group by SQLite lowercase/trim, without an external artist identity catalog. The recent-song list shows the newest 20 distinct tracks; history can load additional rows.
- Existing test directories/logs remain ignored by Git. No commit or push includes these changes automatically. Physical acceptance remains the owner's task; this phase stops with local implementation and testing of Increments 3–5.
