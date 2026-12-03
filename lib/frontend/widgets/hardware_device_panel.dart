import 'dart:convert';

import 'package:flutter/material.dart';

import '../../backend/models/device_models.dart';
import '../../backend/services/device/device_contracts.dart';
import '../../backend/services/device/device_protocol.dart';
import '../../backend/services/device/wifi_enrollment.dart';
import '../routes/app_screen.dart';
import 'application_binding.dart';
import 'design_widgets.dart';

/// Native device controls use the same application controllers and styling.
class HardwareDevicePanel extends StatefulWidget {
  const HardwareDevicePanel({super.key, required this.screen});
  final AppScreen screen;
  @override
  State<HardwareDevicePanel> createState() => _HardwareDevicePanelState();
}

class _HardwareDevicePanelState extends State<HardwareDevicePanel> {
  bool busy = false;
  String? error, notice;
  final _endpoint = TextEditingController();
  final _bundle = TextEditingController();
  Uri? endpoint() {
    final value = _endpoint.text.trim();
    if (value.isEmpty) return null;
    final uri = Uri.parse(value.contains('://') ? value : 'https://$value');
    return uri.hasPort ? uri : uri.replace(port: 8443);
  }

  List<Uri> wifiDevices = [];
  List<Map<String, Object?>> audio = [];
  FrontendActions get actions => ApplicationScope.of(context)!;
  Future<void> run(Future<void> Function() work) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
      notice = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is DeviceFailure
              ? e.diagnostic ?? 'Device operation failed (${e.kind.name}).'
              : actionError(e),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<Map<String, Object?>> command(
    DeviceOperation op, [
    Map<String, Object?> p = const {},
  ]) async => DeviceProtocol.object(
    await actions.dependencies.deviceMusic!.command(op, p),
  );
  Widget button(String text, Future<void> Function() work) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: FilledButton(
      onPressed: busy ? null : () => run(work),
      child: Text(text),
    ),
  );
  Future<void> connect({Uri? target}) async {
    final d = actions.dependencies;
    await d.device.connect(endpoint: target);
    if (!d.connections.snapshot.hardwareAuthenticated) {
      throw const DeviceFailure(DeviceFailureKind.unavailable);
    }
    await d.device.refreshDeviceInfo();
    if (d.connections.snapshot.transport == TransportKind.wifi) {
      await d.deviceMusic!.synchronize();
      await d.library.loadCachedSongs();
      await d.playlists.loadPlaylists();
    }
    await d.playback.refreshRemote();
  }

  Future<bool> confirm(String title, String description) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(description),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Confirm'),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> loadAudio() async {
    audio = ((await command(DeviceOperation.audioDevices))['devices'] as List)
        .map(DeviceProtocol.object)
        .toList();
  }

  @override
  void dispose() {
    _endpoint.dispose();
    _bundle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final d = actions.dependencies;
    final connection = d.connections.snapshot;
    final connected = connection.hardwareAuthenticated;
    final trust = d.device.state.data.trustedDevice;
    return PageBody(
      screen: widget.screen,
      children: [
        SurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('CT-A2000', style: headingStyle),
              Text(
                connected
                    ? 'Authenticated · ${connection.transport!.name}'
                    : 'Not connected',
                style: mutedStyle,
              ),
              if (trust != null) Text(trust.deviceId, style: mutedStyle),
              if (busy) const LinearProgressIndicator(),
              if (error != null) Text(error!, style: mutedStyle),
              if (notice != null) Text(notice!, style: mutedStyle),
            ],
          ),
        ),
        if (widget.screen == AppScreen.connections) ...[
          if (trust == null)
            const Text(
              'First setup: open Wi-Fi enrollment in the administrator terminal, then paste its private bundle below.',
              style: mutedStyle,
            ),
          TextField(
            controller: _endpoint,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: 'Device hostname or IP (optional port)',
            ),
          ),
          button('Use hotspot gateway', () async {
            _endpoint.text = 'https://10.42.0.1:8443';
            notice = 'Join the CT-A2000 hotspot in your operating system Wi-Fi settings, then check or connect here.';
          }),
          button('Check entered address', () async {
            final uri = endpoint();
            if (uri == null) {
              throw const DeviceFailure(DeviceFailureKind.invalidInput);
            }
            await d.adapters!.probeWifi(uri);
            notice =
                'API port reachable. Device identity has not been verified.';
          }),
          if (trust == null) ...[
            TextField(
              controller: _bundle,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: 'Private administrator enrollment JSON',
              ),
            ),
            button('Enroll through Wi-Fi', () async {
              final text = _bundle.text;
              final bundle = validateWifiBundle(
                DeviceProtocol.object(jsonDecode(text)),
              );
              if (!await confirm(
                'Verify device identity',
                'Compare this SHA-256 certificate fingerprint with your trusted Linux terminal before continuing.\n\n${bundle['certificate_sha256']}\n\nTLS name: ${bundle['tls_server_name']}\nDevice: ${bundle['device_id']}',
              )) {
                return;
              }
              _bundle.clear();
              await d.device.enrollWifi(text, endpoint());
              await connect();
              notice = 'Wi-Fi enrollment verified and trust saved.';
            }),
            button('Resume Wi-Fi enrollment', () async {
              await d.device.enrollWifi('', endpoint(), resume: true);
              await connect();
            }),
          ],
          button('Discover local Wi-Fi devices', () async {
            wifiDevices = await d.adapters!.discoverWifi();
            if (wifiDevices.isEmpty) notice = 'No CT-A2000 service advertisements received. Confirm the same local network and check multicast diagnostics.';
          }),
          for (final uri in wifiDevices)
            ListTile(
              title: Text('${uri.host}:${uri.port}'),
              subtitle: const Text(
                'Discovered service - identity not yet verified',
              ),
              trailing: TextButton(
                onPressed: busy
                    ? null
                    : () => run(() async {
                        await d.adapters!.probeWifi(uri);
                        if (trust == null) {
                          notice = 'Device API port is reachable. Paste the administrator bundle and enroll through Wi-Fi to establish trust.';
                          return;
                        }
                        await connect(target: uri);
                        notice =
                            'Connected with the enrolled device certificate.';
                      }),
                child: Text(trust == null ? 'Check connection' : 'Connect'),
              ),
            ),
          if (trust != null)
            button('Connect / reconnect', () => connect(target: endpoint())),
          if (connected) ...[
            button('Disconnect companion', d.device.disconnect),
            button('Revoke and forget companion', () async {
              if (!await confirm(
                'Revoke companion?',
                'This removes API and BLE authorization. A new enrollment will be required.',
              )) {
                return;
              }
              await command(DeviceOperation.revokeTrust);
              await d.device.forgetDevice();
            }),
          ],
        ],
        if (widget.screen == AppScreen.sync) ...[
          const Text(
            'Synchronize the device library, playlists and existing history into this app. Audio uploads and downloads are deferred.',
            style: mutedStyle,
          ),
          button('Synchronize device database', () async {
            await actions.refreshLibrary();
            await d.playback.refreshRemote();
          }),
        ],
        if (widget.screen == AppScreen.bluetoothAudio) ...[
          const Text(
            'Speakers and headphones connect directly to the Radxa. Companion BLE authorization is separate.',
            style: mutedStyle,
          ),
          button('Scan for audio devices', () async {
            await command(DeviceOperation.audioScan);
            await loadAudio();
          }),
          button('Refresh audio devices', loadAudio),
          for (final output in audio)
            SurfaceCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(output['name'] as String, style: titleStyle),
                  Text(
                    output['connected'] == true
                        ? 'Connected'
                        : output['paired'] == true
                        ? 'Paired'
                        : 'Available',
                    style: mutedStyle,
                  ),
                  for (final entry in <(String, DeviceOperation)>[
                    if (output['paired'] != true)
                      ('Pair', DeviceOperation.audioPair),
                    ('Connect', DeviceOperation.audioConnect),
                    ('Disconnect', DeviceOperation.audioDisconnect),
                    ('Use for playback', DeviceOperation.audioSelect),
                  ])
                    button(entry.$1, () async {
                      await command(entry.$2, {'path': output['path']});
                      await loadAudio();
                    }),
                ],
              ),
            ),
        ],
      ],
    );
  }
}
