import 'package:flutter/material.dart';

import '../../backend/controllers/wifi_controller.dart';
import '../widgets/application_binding.dart';
import '../widgets/design_widgets.dart';

class WifiSettingsPage extends StatefulWidget {
  const WifiSettingsPage({super.key});
  @override
  State<WifiSettingsPage> createState() => _WifiSettingsPageState();
}

class _WifiSettingsPageState extends State<WifiSettingsPage> {
  bool _started = false;
  WifiController get controller =>
      ApplicationScope.of(context)!.dependencies.wifi!;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (mounted) await controller.restore();
      });
    }
  }

  Future<void> join([WifiNetwork? network]) async {
    final request = await showDialog<WifiJoinRequest>(
      context: context,
      builder: (_) => WifiJoinDialog(network: network),
    );
    if (request == null || !mounted) return;
    await controller.join(
      ssid: request.ssid,
      security: request.security,
      password: request.password,
      hidden: network == null,
      ssidBytes: network?.bytes,
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Player Wi-Fi'),
      actions: [
        IconButton(
          tooltip: 'Refresh player networks',
          icon: const Icon(Icons.refresh),
          onPressed: () => controller.refresh(),
        ),
      ],
    ),
    body: AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final c = controller;
        final current = c.status?['ssid'] as String?;
        final online =
            c.status?['state'] == 100 &&
            ApplicationScope.of(context)!
                .dependencies
                .connections
                .snapshot
                .hardwareAuthenticated;
        final seen = <String>{};
        final available = c.networks.where(
          (n) => n.ssid != current && seen.add('${n.bytes}:${n.security}'),
        );
        return ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const Text(
              'Manage the CT-A2000 player’s Wi-Fi. These settings do not change this phone or computer’s network.',
              style: mutedStyle,
            ),
            if (c.busy || c.switching) const LinearProgressIndicator(),
            if (c.error != null)
              Padding(padding: const EdgeInsets.all(8), child: Text(c.error!)),
            if (c.message != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(c.message!),
              ),
            if (c.hasPendingOperation && !c.switching)
              TextButton(
                onPressed: c.resumeRecovery,
                child: const Text('Resume network recovery'),
              ),
            const SectionTitle('Current Network'),
            SurfaceCard(
              child: ListTile(
                leading: Icon(online ? Icons.check : Icons.wifi_off),
                title: Text(current ?? 'Not connected'),
                subtitle: Text(
                  c.status?['mode'] == 'hotspot'
                      ? 'Player recovery hotspot'
                      : 'Player network',
                ),
              ),
            ),
            const SectionTitle('Available Networks'),
            if (available.isEmpty)
              const Text(
                'No networks available. Refresh while connected to the player.',
                style: mutedStyle,
              ),
            for (final n in available)
              ListTile(
                leading: Icon(
                  n.strength > 66
                      ? Icons.wifi
                      : n.strength > 33
                      ? Icons.wifi_2_bar
                      : Icons.wifi_1_bar,
                ),
                title: Text(n.ssid),
                subtitle: n.security == WifiSecurity.unsupported
                    ? const Text('Unsupported security')
                    : null,
                trailing: n.security == WifiSecurity.open
                    ? null
                    : const Icon(Icons.lock_outline),
                onTap: c.busy || c.switching ? null : () => join(n),
              ),
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('Other Network'),
              onTap: c.busy || c.switching ? null : () => join(),
            ),
            const SectionTitle('Saved Networks'),
            if (c.saved.isEmpty)
              const Text('No saved networks available.', style: mutedStyle),
            for (final n in c.saved)
              ListTile(
                title: Text(n['name'] as String? ?? 'Saved network'),
                subtitle: Text(
                  n['hotspot'] == true
                      ? 'Protected recovery hotspot'
                      : 'Saved on the player',
                ),
                onTap: c.busy || c.switching || n['hotspot'] == true
                    ? null
                    : () => c.join(
                        ssid: n['name'] as String,
                        security: WifiSecurity.open,
                        uuid: n['uuid'] as String,
                      ),
                trailing: IconButton(
                  tooltip: 'Forget saved network',
                  icon: const Icon(Icons.delete_outline),
                  onPressed:
                      c.busy ||
                          c.switching ||
                          n['hotspot'] == true ||
                          n['uuid'] == c.status?['profile_uuid']
                      ? null
                      : () async {
                          final yes = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('Forget network?'),
                              content: const Text(
                                'The player will stop automatically joining this network.',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('Cancel'),
                                ),
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('Forget'),
                                ),
                              ],
                            ),
                          );
                          if (yes == true) await c.forget(n['uuid'] as String);
                        },
                ),
              ),
          ],
        );
      },
    ),
  );
}

class WifiJoinRequest {
  const WifiJoinRequest(this.ssid, this.security, this.password);
  final String ssid, password;
  final WifiSecurity security;
}

class WifiJoinDialog extends StatefulWidget {
  const WifiJoinDialog({super.key, this.network});
  final WifiNetwork? network;
  @override
  State<WifiJoinDialog> createState() => _WifiJoinDialogState();
}

class _WifiJoinDialogState extends State<WifiJoinDialog> {
  late final _ssid = TextEditingController(text: widget.network?.ssid ?? '');
  final _password = TextEditingController();
  late WifiSecurity _security = widget.network?.security ?? WifiSecurity.wpa2;
  bool _show = false;
  String? _error;
  void submit() {
    final error = WifiController.validate(
      _ssid.text,
      _security,
      _password.text,
    );
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(
      context,
      WifiJoinRequest(_ssid.text, _security, _password.text),
    );
  }

  @override
  void dispose() {
    _ssid.dispose();
    _password.clear();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(
      widget.network == null ? 'Other Network' : 'Join ${widget.network!.ssid}',
    ),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.network == null)
          TextField(
            key: const ValueKey('wifi-ssid'),
            controller: _ssid,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'Network name'),
          ),
        if (widget.network == null)
          DropdownButtonFormField<WifiSecurity>(
            initialValue: _security,
            items: const [
              DropdownMenuItem(value: WifiSecurity.open, child: Text('Open')),
              DropdownMenuItem(
                value: WifiSecurity.wpa2,
                child: Text('WPA2 Personal'),
              ),
              DropdownMenuItem(
                value: WifiSecurity.wpa3,
                child: Text('WPA3 Personal'),
              ),
            ],
            onChanged: (value) => setState(() => _security = value!),
          ),
        if (_security == WifiSecurity.unsupported)
          const Text(
            'This network requires an unsupported authentication method.',
          ),
        if (_security != WifiSecurity.open &&
            _security != WifiSecurity.unsupported)
          TextField(
            key: const ValueKey('wifi-password'),
            controller: _password,
            obscureText: !_show,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Password',
              suffixIcon: IconButton(
                tooltip: _show ? 'Hide password' : 'Show password',
                onPressed: () => setState(() => _show = !_show),
                icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
              ),
            ),
          ),
        if (_error != null) Text(_error!),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: _security == WifiSecurity.unsupported ? null : submit,
        child: const Text('Join'),
      ),
    ],
  );
}
