# Increment 1: queue repair

Implemented December 3, 2026. Flutter and hardware changes are local; nothing has been deployed to the physical Radxa. Increments 2–5 have not been implemented. Stop here until the owner physically tests and approves Increment 1.

## Agreed behavior

- Show only Now Playing and Up Next. Previous entries stay in hardware memory for existing navigation but are hidden in the queue UI. Listening History remains Increment 5 work.
- Keep the current occurrence fixed. Only upcoming entries can be removed, dragged, moved with accessible buttons, or selected for immediate playback.
- Play Next inserts immediately after current; another Play Next becomes the first upcoming entry. Add to Queue appends after every existing entry.
- Preserve source, playing/paused state, and position when inserting, removing, or reordering upcoming entries. Adding to an empty queue prepares the first track without autoplay.
- Selecting an upcoming entry starts that exact occurrence, even while paused. Earlier entries become hidden. Duplicates retain distinct occurrence IDs.
- Hardware advances on EOS, including with Flutter disconnected, and stops at the final entry. Local development playback now also stops at the end by default; explicitly requested local looping remains supported.
- No bulk-clear control, following the owner's clarification. The existing internal full-clear method remains for other application workflows.

## Root causes and repairs

1. **Malformed hardware insertion:** `nlohmann::json::insert` selected the initializer-list overload, inserting separate arrays instead of one occurrence object. Explicitly construct `Json{...}` before insertion. The expanded C++ test reproduced the malformed-entry exception before this fix and passes afterward.
2. **Wrong insertion order:** both controllers treated manual additions as a priority block before ordinary source tracks. Add to Queue now uses the full queue length as its insertion position.
3. **Paused queue selection:** the UI called index selection with existing playback intent. Upcoming selection now sends occurrence identity, revision, and `play: true`. Legacy index navigation retains its existing intent behavior.
4. **Previous entries shown:** the list rendered the entire hardware queue. The current entry is now separate and fixed, and Up Next renders only later entries. Drag callbacks translate visible positions to final absolute hardware positions.
5. **Snapshot races:** asynchronous database lookups could finish out of order and overwrite more recent state. Hardware snapshots now include a monotonic `state_sequence`; Flutter also guards asynchronous decoding and authenticated connection generations. Command results, reads, and events share the confirmed-state update path.
6. **Event recovery gap:** the service did not handle a completed event stream, and suppressed polling whenever a subscription object existed, including failed subscriptions. It now detects stream completion, rebinds on connection changes, polls after failures, and publishes refreshed playback after automatic recovery.
7. **Misleading errors and uncertain outcomes:** device failures inherited generic local-storage messages. Queue/connection errors now describe refresh/reconnect recovery. Failed writes trigger a state fetch; if it fails, another write must first refresh. No uncertain mutation is replayed automatically.
8. **Remote metadata refresh:** preserve read-only/truncation flags when refreshing song labels so a partial queue remains protected.

## Files changed

Flutter implementation, paths relative to `cta2000/`:

- `lib/backend/controllers/playback_controller.dart`
- `lib/backend/services/device/device_music_service.dart`
- `lib/frontend/widgets/queue_sheet.dart`

Hardware implementation, paths relative to `Hardward/`:

- `src/controllers/device.cpp`
- `src/controllers/device.hpp`

Documentation:

- `cta2000/doc/device-protocol.md`
- `cta2000/doc/queue-increment-1.md` (this report)
- `Hardward/docs/protocol.md`

Automated tests, retained locally under the repositories' existing ignore rules:

- `cta2000/test/queue_remote_test.dart` (new)
- `cta2000/test/increment71_controllers_test.dart`
- `cta2000/test/increment71_frontend_test.dart`
- `cta2000/test/playback_audio_controller_test.dart`
- `Hardward/tests/core_test.cpp`

Tests are ignored by Git in both existing repositories; a fresh checkout will not contain these test sources. No ignore rules, commits, or pushes were changed. Preserve/copy these test files separately when reproducing the developer checks on another computer.

## API and database changes

- Keep protocol version 1 and the existing authenticated HTTPS/WSS transport. No authentication, credential, enrollment, Wi-Fi configuration, or recovery hotspot changes.
- Add optional response field `state_sequence` to playback snapshots. It increases per snapshot within the running hardware process; Flutter resets ordering for a new authenticated connection session.
- Extend `selectQueue` with `occurrence_id`, required matching `revision`, and explicit `play`. This occurrence form permits only upcoming entries. Legacy `index` selection remains supported.
- Keep `queueInsert(song_id, next)`, `queueRemove(occurrence_id, revision)`, and `queueMove(occurrence_id, revision, index)`. Move index is the final absolute hardware queue position after removal. Insert/remove/move return authoritative playback snapshots.
- Stale revisions and occurrences that became current/past are rejected without mutation. Flutter retrieves current state and reports the error rather than retrying the edit automatically.
- No database schema changes, migrations, new tables, or listening-history writes. Queue state remains in hardware memory, as before. App reconnection restores it; restarting the hardware service begins idle.
- Deploy the updated hardware backend before the updated Flutter application: older hardware does not support the new occurrence-selection payload.

## Automated verification

- Flutter analysis: **passed, no issues**.
- Full Flutter regression suite: **312 passed, 3 optional integration checks skipped**. The skipped checks require explicitly enabled LAN discovery or disposable local backend/Wi-Fi fixtures; no physical hardware result is inferred from them.
- C++ Debug build with tests enabled: **passed** in local Debian x86-64 WSL.
- CTest: **3/3 passed** (`core`, NetworkManager mock D-Bus, BlueZ mock D-Bus).
- Queue regressions cover append/Play Next order, duplicate identity, removal, movement in both directions, fixed current/past entries, unchanged audio loads/stops/position during edits, immediate paused selection, single EOS advancement, stopping at the end, stale revisions, delayed snapshots, reconnect sequence resets, unknown-outcome write recovery, hidden previous entries, and remote queue restrictions after metadata refresh.
- UI tests also cover the queue at 320/390/430 pixel widths and 1x/2x text scaling. Drag destination translation is tested through Flutter's reorder callback; physical touch/mouse dragging still needs the acceptance check below.

Reproduce from the respective repositories:

```powershell
# cta2000/
flutter analyze --no-pub
flutter test --no-pub
```

```sh
# Hardward/ on a Linux development machine with the local test sources
cmake -S . -B build-queue -DCMAKE_BUILD_TYPE=Debug -DBUILD_TESTING=ON
cmake --build build-queue -j2
ctest --test-dir build-queue --output-on-failure
```

The sandboxed Flutter batch launcher stalled before starting Dart. Verification used the installed `flutter_tools.snapshot` directly with the installed Dart executable and Flutter package configuration. The normal commands above invoke the same test/analyzer tooling. No SDK or system configuration was changed.

## Physical Radxa acceptance — not yet performed

Use expendable queue arrangements of existing songs A, B, C, D. These checks do not require deleting any music files.

1. Update the backend and app as below. Connect through the existing trusted Wi-Fi flow. Start `[A, B, C]` at A; confirm audible playback and advancing position.
2. From a song's three-dot menu, Add to Queue D. Expect Up Next `[B, C, D]`. Add A again; expect `[B, C, D, A]`. Playback of the original A must continue without a position jump.
3. Play Next C; expect `[C, B, C, D, A]`. Play Next D; expect `[D, C, B, C, D, A]`. Confirm actual audible playback follows this order, not just the displayed order.
4. Drag an upcoming entry down and back up, including after playback has advanced beyond index zero. Verify that only the chosen occurrence moves and the current song/position remains unchanged. Check accessible move buttons too.
5. Remove one of the duplicated C or A entries. Confirm the other remains in the correct position. Remove all upcoming entries individually; current playback must continue. Confirm no bulk-clear control exists.
6. Recreate several upcoming entries. Pause, then tap a specific duplicate in Up Next. It must start immediately, become Now Playing, and hide all entries before it. There must be no current-entry drag/removal control.
7. Let a short song finish naturally. It must disappear from Up Next, the next entry must become Now Playing, and playback must advance exactly once. At the final track, playback must finish without wrapping to old entries.
8. Close Flutter while the hardware is playing with upcoming entries. Wait through a track boundary and listen for the hardware advancing independently. Reopen/reconnect; verify current song, position, exact upcoming order, and duplicates match the hardware.
9. Disconnect/reconnect the companion without stopping the service. Verify queue restoration without replaying an addition or removal. Interrupt Wi-Fi near an edit if practical; inspect refreshed state before retrying any uncertain action.
10. Try an edit near a track boundary. If the entry became current/past, expect a refreshed queue and an error, not removal or movement of another occurrence.
11. Starting from idle with an empty queue, Add to Queue a song. It should prepare without autoplay. Explicit play should start it.
12. Confirm normal pause/resume/seek/next/previous still work and trusted Wi-Fi authentication remains intact. Existing explicit previous/next navigation can still revisit retained entries; they stay hidden unless made current.

Do not treat old entries retained in hardware memory as Listening History. Hardware listening records and their Statistics presentation are Increment 5 work.

## Owner-run deployment

Make the reviewed hardware source changes available in the existing Radxa checkout using the normal source-transfer process. From that checkout, use the existing configured service and private identity; do not rerun initial provisioning, replace the startup script/service, reset trust, or change NetworkManager profiles.

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
cmake --build build -j2
```

After a successful build (use `-j1` if memory is tight):

```sh
systemctl --user stop cta2000.service
sudo cmake --install build
systemctl --user start cta2000.service
systemctl --user status cta2000.service --no-pager
journalctl --user -u cta2000.service -b
```

The intentional service stop clears the in-memory playback queue. Recreate the acceptance queue after the update. Existing databases, private config, certificate, and companion credentials are preserved.

Rebuild the Flutter app on Windows from `cta2000/`:

```powershell
flutter build windows --release --no-pub
```

Only after a successful build, launch the resulting application:

```powershell
& .\build\windows\x64\runner\Release\cta2000.exe
```

## Remaining limits

No SSH session, Radxa deployment, ARM64 build, physical radio test, audible speaker test, or native app release build was performed for this increment. The Linux tests use a fake audio engine for queue transitions and mock platform services. Automated UI checks do not establish physical drag behavior. Queue survival across hardware-service restart is not implemented. The next increment remains gated on owner acceptance of this one.
