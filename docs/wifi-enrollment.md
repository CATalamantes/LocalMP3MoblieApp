# Independent Wi-Fi enrollment

Wi-Fi enrollment now works independently of BLE. In Connections, discover or enter the device endpoint, paste the private JSON from the administrator's --enroll-wifi command, compare its fingerprint with the trusted Linux terminal, and enroll. The existing certificate and canonical TLS hostname remain the identity across home Wi-Fi, changing addresses and the existing hotspot gateway. No certificate-verification bypass or Windows Wi-Fi configuration bridge is used.

The app stages candidate credentials in existing protected storage before redemption. Resume Wi-Fi enrollment recovers a lost reply or storage interruption without replaying a consumed secret. An expired, unaccepted window can be replaced by another administrator bundle for the same pending device. Existing authorized companions are not silently replaced.

Network changes are acknowledged before activation, require authenticated reconnection/confirmation within the native 90-second checkpoint, and restore the previous network or existing hotspot on failure. Join the target network using normal OS settings when necessary. Hotspot scans return labelled cached results and manual entry instead of interrupting the AP.

The separate hardware repository's docs/wifi-enrollment.md contains the security/API design, exact modified files and Git outputs, local verification evidence, owner-run update/enrollment commands and physical acceptance instructions. docs/runtime-network-recovery-proposal.md is a separate proposal for extending the already-installed startup service; no installed script or service was replaced.

Windows release and Web builds and local tests passed; physical Radxa TLS enrollment, secure storage persistence and radio switching still require owner testing. Tests remain local-only and ignored. No SSH, deployment, commit or push was performed.
