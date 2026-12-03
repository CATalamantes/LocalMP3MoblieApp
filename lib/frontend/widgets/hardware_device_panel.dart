import 'dart:async';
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
  String? error, notice;
  final _endpoint = TextEditingController();
  final _bundle = TextEditingController();
  Uri? endpoint() {
    final value = _endpoint.text.trim();
    if (value.isEmpty) return null;
    final uri = Uri.parse(value.contains('://') ? value : 'https://$value');
    return uri.hasPort ? uri : uri.replace(port: 8443);
  }

  Map<String, Object?>? wifi;
  List<Uri> wifiDevices = [];
  List<Map<String, Object?>> networks = [], saved = [], audio = [];
  Timer? _statusTimer;
  String? _networkOperation, _networkMessage;
  int? _networkDeadline;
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
    if (d.device.state.data.capabilities?.supports(
          DeviceOperation.wifiStatus,
        ) ==
        true) {
      await loadWifi();
    }
  }

  Future<void> loadWifi() async {
    wifi = await command(DeviceOperation.wifiStatus);
    saved = ((await command(DeviceOperation.wifiSaved))['networks'] as List)
        .map(DeviceProtocol.object)
        .toList();
    final operation = wifi?['operation'];
    if (operation is Map &&
        [
          'prepared',
          'connecting',
          'awaiting_confirmation',
        ].contains(operation['phase'])) {
      _networkOperation = operation['id'] as String?;
      _networkDeadline = operation['deadline'] as int?;
      if (_statusTimer?.isActive != true) _watchWifi();
    }
  }

  Future<void> scanWifi() async {
    final scan = await command(DeviceOperation.wifiScan);
    if (scan['scan_available'] == false) notice = 'Hotspot mode: showing cached results. Enter a network manually to avoid interrupting the hotspot.';
    networks = (scan['networks'] as List).map(DeviceProtocol.object).toList();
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
        final accepted = await command(DeviceOperation.wifiConnect, {
          'ssid': network['ssid'],
          'ssid_bytes': network['ssid_bytes'],
          'security': security,
          if (security != 'open') 'password': password.text,
        });
        await actions.dependencies.device.disconnect();
        _networkOperation = accepted['operation_id'] as String?;
        _networkDeadline = accepted['deadline'] as int?;
        _networkMessage = 'Switch requested. If needed, join the target network in OS Wi-Fi settings. Reconnecting with saved trust; changes are undone if not confirmed within 90 seconds.';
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
    _statusTimer = Timer.periodic(const Duration(seconds: 3), (timer) async {
      if (!mounted || attempts++ > 50) {
        timer.cancel();
        return;
      }
      if (busy) return;
      await run(() async {
        final d = actions.dependencies;
        if (!d.connections.snapshot.hardwareAuthenticated) {
          await d.device.connect(endpoint: endpoint());
        }
        try {
          await loadWifi();
        } on DeviceFailure catch (error) {
          if (error.kind == DeviceFailureKind.transient ||
              error.kind == DeviceFailureKind.unavailable) {
            await d.device.disconnect();
          }
          rethrow;
        }
        final operation = wifi?['operation'];
        if (operation is Map &&
            operation['phase'] == 'awaiting_confirmation' &&
            operation['id'] == _networkOperation) {
          await command(DeviceOperation.wifiConfirm, {
            'operation_id': _networkOperation,
          });
          await loadWifi();
          timer.cancel();
          _networkMessage =
              'Network confirmed. Existing companion trust was preserved.';
          _networkOperation = null;
          _networkDeadline = null;
        } else if (operation is Map &&
            [
              'rolled_back',
              'hotspot_restored',
              'recovery_failed',
            ].contains(operation['phase'])) {
          timer.cancel();
          _networkOperation = null;
          _networkDeadline = null;
          _networkMessage = switch (operation['phase']) {
            'hotspot_restored' => 'Hotspot restored. Join CT-A2000 in OS Wi-Fi settings, then reconnect.',
            'rolled_back' => 'The previous network was restored. Reconnect with your saved device trust.',
            _ => 'Network recovery did not finish. Check the Radxa network status in the administrator terminal.',
          };
        }
      });
    });
  }

  Future<void> enterNetwork() async {
    final ssid = TextEditingController();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Enter Wi-Fi network'),
        content: TextField(
          controller: ssid,
          decoration: const InputDecoration(labelText: 'SSID'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Next'),
          ),
        ],
      ),
    );
    try {
      if (accepted == true && ssid.text.isNotEmpty) {
        await configure({
          'ssid': ssid.text,
          'ssid_bytes': utf8.encode(ssid.text),
          'rsn_flags': 1,
        });
      }
    } finally {
      ssid.dispose();
    }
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
              if (_networkMessage != null)
                Text(_networkMessage!, style: mutedStyle),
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
          button('Discover via BLE', () async {
            await d.device.scanForDevices();
            if (d.device.state.data.nearby.isEmpty) notice = 'No CT-A2000 BLE advertisement found. Check that the device is powered on and enrollment is open.';
          }),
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
          for (final peer in d.device.state.data.nearby)
            button('Enroll ${peer.displayName ?? peer.discoveryId}', () async {
              await d.device.pairWithCode(peer.discoveryId, '');
              await connect();
            }),
          if (trust != null)
            button('Connect / reconnect', () => connect(target: endpoint())),
          if (_networkOperation != null)
            button('Resume network change / reconnect', () async {
              _watchWifi();
            }),
          if (_networkDeadline != null)
            Text(
              'Network change deadline: ${DateTime.fromMillisecondsSinceEpoch(_networkDeadline!).toLocal()}',
              style: mutedStyle,
            ),
          if (connected) ...[
            button('Disconnect companion', d.device.disconnect),
            button('Scan Wi-Fi networks', scanWifi),
            button('Enter Wi-Fi network manually', enterNetwork),
            button('Refresh Wi-Fi status', loadWifi),
            if (wifi != null)
              Text(
                'Wi-Fi: ${_wifiStatus(wifi?['state'])} - ${wifi?['mode'] ?? ''} ${wifi?['ssid'] ?? ''}',
                style: mutedStyle,
              ),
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
                              final accepted = await command(
                                DeviceOperation.wifiConnect,
                                {'uuid': network['uuid']},
                              );
                              await d.device.disconnect();
                              _networkOperation =
                                  accepted['operation_id'] as String?;
                              _networkDeadline = accepted['deadline'] as int?;
                              _watchWifi();
                            }),
                      icon: const Icon(Icons.wifi),
                    ),
                    IconButton(
                      tooltip: 'Forget saved network',
                      onPressed: busy || network['hotspot'] == true
                          ? null
                          : () => run(() async {
                              if (await confirm(
                                'Forget Wi-Fi network?',
                                'Connect another network before forgetting an active profile. The fallback hotspot is protected.',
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
