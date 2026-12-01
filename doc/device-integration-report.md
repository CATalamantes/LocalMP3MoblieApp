# Native Windows device integration — December 1, 2026

The Windows application retains the existing Flutter MVC structure and screens. The Radxa owns songs, playlists, the playback queue and actual playback state. Windows uses a separate four-table device cache; Web's existing development library is untouched. No laptop songs are imported.

Implemented production platform seams cover BLE discovery/enrollment, protected Windows credentials, pinned HTTPS with bearer authentication, WSS playback updates, BLE basic-control fallback, reconnection and Wi-Fi discovery. Existing PairingService, ConnectionManager, RadxaClient and controller cancellation/provenance protections are retained. Test-only sessions remain test-only.

Library/playlist/textual metadata mutations go to the backend first, followed by transactional cache replacement. Remote playback delegates queue advancement to the backend, including when the app closes. Song deletion now has an explicit physical-file confirmation in device mode; local development retains its original metadata-only removal behavior. NetworkManager Wi-Fi profiles and Bluetooth audio devices are exposed through native device settings. Uploads/downloads and device artwork transfers remain disabled.

See the hardware repository's [protocol](../../Hardward/docs/protocol.md), [deployment guide](../../Hardward/docs/deployment.md), and [verification report](../../Hardward/docs/verification.md).

Tests are retained locally but excluded from Git. The recorded results below remain historical verification; test commands require the local test files.

## Checks

- `flutter analyze --no-pub`: no issues.
- `flutter test --no-pub`: 287 passed, one optional live-fixture test skipped.
- Optional Windows-to-C++ live-fixture test: passed separately, including WSS and hostname rejection.
- Native Windows debug build and Web release build: passed.
- Native executable startup smoke: remained running five seconds with no console errors; no visual or physical acceptance claim.
- Existing Flutter tests retained. Four new cases cover cache replacement/duplicate occurrences, transaction rollback on invalid references, rejection of Linux paths as local sources, and remote-state restoration/disposal without stopping the device.

The backend also passes three C++ suites (core plus mocked NetworkManager and BlueZ), and a real HTTPS/GStreamer WAV test using disposable copies and fakesink. These establish local software behavior, not physical hardware verification.

## Windows setup details

The standard Flutter Windows template is used. `flutter create --platforms=windows --project-name cta2000 .` first failed during generated plugin linking. A minimal Dart link test reproduced Windows error 1314 independently of plugins. The generated dependency order reached bluetooth_low_energy_windows first, while existing file_selector_windows and flutter_secure_storage_windows use the same mechanism. `tool/prepare_windows_plugins.ps1` creates junctions in the ignored generated directory, avoiding system changes. This workaround was used successfully for the build.

Visual Studio's installed MSVC 14.51 rejects the BLE plugin's experimental coroutine header. The Windows CMake file applies Microsoft's compatibility define only to that plugin target. No Windows OpenSSL bridge, native helper application or new compiler installation was introduced.

Web/iOS platform migration records are retained alongside Windows. No iOS build or physical BLE test was performed. Device enrollment, Bluetooth audio routing, real network changes, MP3 playback and reboot without SSH await the owner-approved Radxa test session.

No commit, push or device deployment was performed.
