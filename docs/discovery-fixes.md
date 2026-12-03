# Windows discovery correction - December 1, 2026

The app now waits for the Windows BLE adapter, performs service-aware fallback scanning, requests authenticated OS LE pairing from Enroll, displays safe diagnostics, checks discovered Wi-Fi endpoints without authentication, and connects using saved device trust. TCP address selection prefers IPv4 while preserving certificate hostname verification. The custom HttpClient factory supplies a TLS socket for both HTTPS and WSS. No Windows setting change or extra package is required.

Use the updated release executable. In Connections, discover BLE and choose Enroll while the owner has opened the Radxa enrollment terminal. Enter its code in the Windows OS prompt and wait for trust saving. Wi-Fi discovery and Check connection work before enrollment; protected operations require the saved credential and certificate identity.

Local verification: Flutter analysis and 289 regression tests passed (two optional tests skipped in the default run); live Windows mDNS/TCP and Windows Dart pinned HTTPS/WSS against the disposable local C++ backend were exercised separately. Windows release and Web builds passed. Actual radio pairing/enrollment on Windows/Radxa is still pending. Tests remain ignored; there was no SSH, device deployment, commit or push.

The separate hardware repository contains the complete root-cause report, exact modified-file list, evidence and owner-run update commands in docs/discovery-fixes.md. Preserve the existing private Radxa configuration and identity when installing that revision. No initial configuration script needs rerunning.

## Physical BLE lifecycle follow-up

The owner verified Wi-Fi discovery on the Radxa but reported missing BLE advertisements and BlueZ Busy errors. This increment changes only native BLE scanning in the app: UUID value matching, scan-response aggregation, serialized scans, bounded start/stop, readiness-listener cleanup and diagnostics distinguishing zero packets from missing service UUIDs. Explicit Windows authenticated pairing is preserved. Existing uncommitted Wi-Fi/HTTPS/runner changes remain in the working tree from the previous increment; they were not reimplemented here.

The separate hardware repository documents the backend lifecycle correction, verification results, exact Git outputs and owner-run deployment/testing instructions in `docs/ble-lifecycle-fixes.md`. Physical radio pairing remains unverified for this revision.
