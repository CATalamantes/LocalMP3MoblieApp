import 'wifi_settings_page.dart';

import 'package:flutter/material.dart';

import '../../backend/services/device/device_contracts.dart';
import '../../backend/models/device_models.dart';
import '../routes/app_screen.dart';
import '../widgets/application_binding.dart';
import '../widgets/design_widgets.dart';
import '../widgets/hardware_device_panel.dart';

class ConsumerConnectionsPage extends StatefulWidget {
  const ConsumerConnectionsPage({super.key});
  @override
  State<ConsumerConnectionsPage> createState() =>
      _ConsumerConnectionsPageState();
}

class _ConsumerConnectionsPageState extends State<ConsumerConnectionsPage> {
  bool busy = false;
  String? error, network;
  bool _started = false;
  FrontendActions get actions => ApplicationScope.of(context)!;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _network();
      });
    }
  }

  Future<void> _network() async {
    if (actions.dependencies.connections.snapshot.transport !=
        TransportKind.wifi) {
      return;
    }
    try {
      final raw = await actions.dependencies.deviceMusic!.command(
        DeviceOperation.wifiStatus,
      );
      if (mounted && raw is Map) {
        setState(() => network = raw['ssid'] as String?);
      }
    } catch (_) {
      /* Last known network stays explicitly labeled. */
    }
  }

  Future<void> run(Future<void> Function() work) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) setState(() => error = actionError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> connect() async {
    await actions.dependencies.device.connect();
    await actions.dependencies.device.refreshDeviceInfo();
    await actions.dependencies.deviceMusic!.synchronize();
    await actions.dependencies.playback.refreshRemote();
    await _network();
  }

  Future<void> forget() async {
    final connected =
        actions.dependencies.connections.snapshot.hardwareAuthenticated;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Forget CT-A2000?'),
        content: Text(
          connected
              ? 'Remove this player’s companion authorization? Your local library and pending changes will be kept.'
              : 'Forget saved access on this app? The unreachable player’s authorization cannot be revoked. Your local library and pending changes will be kept.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Forget Device'),
          ),
        ],
      ),
    );
    if (yes != true) return;
    if (connected) {
      await actions.dependencies.deviceMusic!.command(
        DeviceOperation.revokeTrust,
      );
    }
    await actions.dependencies.device.forgetDevice();
  }

  void advanced() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => const Scaffold(
        appBar: null,
        body: SafeArea(child: AdvancedConnectionsPage()),
      ),
    ),
  );
  void wifi() => Navigator.of(context)
      .push(MaterialPageRoute<void>(builder: (_) => const WifiSettingsPage()));
  @override
  Widget build(BuildContext context) {
    final d = actions.dependencies;
    return AnimatedBuilder(
      animation: Listenable.merge([
        d.connections,
        d.device,
        d.library,
        d.playlists,
        if (d.wifi != null) d.wifi!,
      ]),
      builder: (context, _) {
        final s = d.connections.snapshot;
        final playerNetwork = d.wifi?.status?['ssid'] as String? ?? network;
        final remembered = d.device.state.data.trustedDevice != null;
        final connected = s.hardwareAuthenticated;
        final wifiReachable =
            connected &&
            s.transport == TransportKind.wifi &&
            d.wifi?.status?['available'] != false;
        final status = connected
            ? s.transport == TransportKind.wifi
                  ? 'Connected'
                  : 'Connected (limited access)'
            : switch (s.phase.name) {
                'connecting' => 'Connecting…',
                'reconnecting' => 'Reconnecting…',
                'failed' => 'Connection failed',
                _ => remembered ? 'Saved · Not connected' : 'No saved device',
              };
        return PageBody(
          screen: AppScreen.connections,
          children: [
            SurfaceCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('CT-A2000', style: headingStyle),
                  const SizedBox(height: 8),
                  Text(status, style: titleStyle),
                  Text(
                    playerNetwork == null
                        ? 'Player Wi-Fi network unavailable'
                        : wifiReachable
                        ? 'Wi-Fi: $playerNetwork'
                        : 'Last known Wi-Fi: $playerNetwork',
                    style: mutedStyle,
                  ),
                  if (busy) const LinearProgressIndicator(),
                  if (error != null) Text(error!),
                ],
              ),
            ),
            SurfaceCard(
              child: Column(
                children: [
                  ListTile(
                    leading: Icon(connected ? Icons.link_off : Icons.link),
                    title: Text(
                      connected
                          ? 'Disconnect'
                          : remembered
                          ? 'Reconnect'
                          : 'Connect',
                    ),
                    onTap: busy
                        ? null
                        : () => run(connected ? d.device.disconnect : connect),
                  ),
                  ListTile(
                    leading: const Icon(Icons.wifi),
                    title: const Text('Wi-Fi Settings'),
                    onTap: wifi,
                  ),
                  ListTile(
                    leading: const Icon(Icons.tune),
                    title: const Text('Advanced Settings'),
                    onTap: advanced,
                  ),
                  if (remembered)
                    ListTile(
                      leading: const Icon(
                        Icons.delete_outline,
                        color: Colors.redAccent,
                      ),
                      title: const Text('Forget Device'),
                      onTap: busy ? null : () => run(forget),
                    ),
                ],
              ),
            ),
            FutureBuilder<int>(
              future: d.music.pendingCount(),
              builder: (context, snapshot) => Text(
                (snapshot.data ?? 0) > 0
                    ? '${snapshot.data} local changes pending synchronization'
                    : 'Library available offline',
                style: mutedStyle,
              ),
            ),
            if (d.deviceMusic?.syncError != null)
              Text(d.deviceMusic!.syncError!, style: mutedStyle),
          ],
        );
      },
    );
  }
}

class AdvancedConnectionsPage extends StatelessWidget {
  const AdvancedConnectionsPage({super.key});
  @override
  Widget build(BuildContext context) => Column(
    children: [
      AppBar(title: const Text('Advanced Settings')),
      const Expanded(child: HardwareDevicePanel(screen: AppScreen.connections)),
    ],
  );
}
