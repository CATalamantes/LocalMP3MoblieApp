import 'dart:async';

import 'package:flutter/material.dart';

import '../../backend/models/device_models.dart';
import '../../backend/services/device/device_contracts.dart';
import '../../backend/services/device/device_protocol.dart';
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
  String _wifiStatus(Object? state) => switch (state) {
    100 => 'Connected',
    40 || 50 || 70 || 80 || 90 => 'Connecting',
    60 => 'Authentication required',
    110 => 'Disconnecting',
    120 => 'Connection failed - check password and network',
    30 => 'Disconnected',
    _ => 'Unavailable',
  };
  bool busy = false;
  String? error;
  Map<String, Object?>? wifi;
  List<Uri> wifiDevices = [];
  List<Map<String, Object?>> networks = [], saved = [], audio = [];
  Timer? _statusTimer;
  FrontendActions get actions => ApplicationScope.of(context)!;
  Future<void> run(Future<void> Function() work) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is DeviceFailure
              ? 'Device operation failed (${e.kind.name}).'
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
  Future<void> connect() async {
    final d = actions.dependencies;
    await d.device.connect();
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

  Future<void> loadWifi() async {
    wifi = await command(DeviceOperation.wifiStatus);
    saved = ((await command(DeviceOperation.wifiSaved))['networks'] as List)
        .map(DeviceProtocol.object)
        .toList();
  }

  Future<void> scanWifi() async {
    networks = ((await command(DeviceOperation.wifiScan))['networks'] as List)
        .map(DeviceProtocol.object)
        .toList();
    await loadWifi();
  }

  Future<void> configure(Map<String, Object?> network) async {
    final password = TextEditingController();
    String security =
        (network['rsn_flags'] as int? ?? 0) == 0 &&
            (network['wpa_flags'] as int? ?? 0) == 0
        ? 'open'
        : 'wpa-psk';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: Text('Connect to ${network['ssid']}'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: security,
                  items: const [
                    DropdownMenuItem(
                      value: 'wpa-psk',
                      child: Text('WPA2 Personal'),
                    ),
                    DropdownMenuItem(
                      value: 'sae',
                      child: Text('WPA3 Personal'),
                    ),
                    DropdownMenuItem(
                      value: 'open',
                      child: Text('Open network'),
                    ),
                  ],
                  onChanged: (v) => update(() => security = v!),
                ),
                TextField(
                  controller: password,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'Wi-Fi password',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Connect'),
            ),
          ],
        ),
      ),
    );
    try {
      if (accepted == true) {
        await command(DeviceOperation.wifiConnect, {
          'ssid': network['ssid'],
          'ssid_bytes': network['ssid_bytes'],
          'security': security,
          if (security != 'open') 'password': password.text,
        });
        _watchWifi();
      }
    } finally {
      password.clear();
      password.dispose();
    }
  }

  void _watchWifi() {
    _statusTimer?.cancel();
    var attempts = 0;
    _statusTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      if (!mounted || attempts++ > 50) {
        timer.cancel();
        return;
      }
      if (busy) return;
      await run(() async {
        await loadWifi();
        if (wifi?['state'] == 100 || wifi?['state'] == 120) timer.cancel();
      });
    });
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
    _statusTimer?.cancel();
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
            ],
          ),
        ),
        if (widget.screen == AppScreen.connections) ...[
          const Text(
            'First setup: open the short enrollment window on the Radxa and pair through Windows Bluetooth using the SSH-terminal passkey. Then discover and enroll below.',
            style: mutedStyle,
          ),
          button('Discover via BLE', d.device.scanForDevices),
          button('Discover local Wi-Fi devices', () async {
            wifiDevices = await d.adapters!.discoverWifi();
          }),
          for (final uri in wifiDevices)
            Text(
              '${uri.host}:${uri.port} ? discovery candidate; enrollment requires authenticated BLE',
              style: mutedStyle,
            ),
          for (final peer in d.device.state.data.nearby)
            button('Enroll ${peer.displayName ?? peer.discoveryId}', () async {
              await d.device.pairWithCode(peer.discoveryId, '');
              await connect();
            }),
          if (trust != null) button('Connect / reconnect', connect),
          if (connected) ...[
            button('Disconnect companion', d.device.disconnect),
            button('Scan Wi-Fi networks', scanWifi),
            button('Refresh Wi-Fi status', loadWifi),
            if (wifi != null)
              Text('Wi-Fi: ${_wifiStatus(wifi?['state'])}', style: mutedStyle),
            for (final network in networks)
              ListTile(
                title: Text(network['ssid'] as String? ?? '(hidden network)'),
                subtitle: Text('Signal ${network['strength']}%'),
                trailing: TextButton(
                  onPressed: busy ? null : () => run(() => configure(network)),
                  child: const Text('Connect'),
                ),
              ),
            const SectionTitle('SAVED WI-FI NETWORKS'),
            for (final network in saved)
              ListTile(
                title: Text(network['name'] as String),
                subtitle: Text(
                  network['autoconnect'] == true
                      ? 'Saved - connects automatically'
                      : 'Saved',
                ),
                trailing: Wrap(
                  children: [
                    IconButton(
                      tooltip: 'Connect saved network',
                      onPressed: busy
                          ? null
                          : () => run(() async {
                              await command(DeviceOperation.wifiConnect, {
                                'uuid': network['uuid'],
                              });
                              _watchWifi();
                            }),
                      icon: const Icon(Icons.wifi),
                    ),
                    IconButton(
                      tooltip: 'Forget saved network',
                      onPressed: busy
                          ? null
                          : () => run(() async {
                              if (await confirm(
                                'Forget Wi-Fi network?',
                                'If this network is active, Wi-Fi will disconnect. BLE remains available.',
                              )) {
                                await command(DeviceOperation.wifiForget, {
                                  'uuid': network['uuid'],
                                });
                                await loadWifi();
                              }
                            }),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ],
                ),
              ),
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
