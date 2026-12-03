import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/device_models.dart';
import '../services/device/device_contracts.dart';
import '../services/device/device_music_service.dart';
import '../services/device/device_protocol.dart';
import 'controller_state.dart' show newMusicIdentifier;

enum WifiSecurity { open, wpa2, wpa3, unsupported }

class WifiNetwork {
  WifiNetwork(this.ssid, this.bytes, this.strength, this.security);
  final String ssid;
  final List<int> bytes;
  final int strength;
  final WifiSecurity security;
  factory WifiNetwork.fromMap(Map<String, Object?> row) {
    final bits =
        ((row['rsn_flags'] as int?) ?? 0) | ((row['wpa_flags'] as int?) ?? 0);
    final privacy = (((row['flags'] as int?) ?? 0) & 1) != 0;
    final security = (bits & 512) != 0
        ? WifiSecurity.unsupported
        : (bits & 1024) != 0
        ? WifiSecurity.wpa3
        : (bits & 256) != 0
        ? WifiSecurity.wpa2
        : bits == 0 && !privacy
        ? WifiSecurity.open
        : WifiSecurity.unsupported;
    return WifiNetwork(
      row['ssid'] as String? ?? '(Hidden network)',
      (row['ssid_bytes'] as List? ?? []).cast<int>(),
      (row['strength'] as int?) ?? 0,
      security,
    );
  }
}

class WifiController extends ChangeNotifier {
  WifiController(this.remote) {
    remote.connections.addListener(_connection);
    _networkSubscription = remote.networkEvents.listen((value) {
      status = {...?status, ...value};
      _notify();
    });
  }
  StreamSubscription<Map<String, Object?>>? _networkSubscription;
  final DeviceMusicService remote;
  List<WifiNetwork> networks = [];
  List<Map<String, Object?>> saved = [];
  Map<String, Object?>? status;
  bool busy = false, switching = false, _closed = false, _recovering = false;
  String? error, message, _clientOperation, _boundDevice;
  Timer? _timer;
  int _generation = 0;
  DateTime? _startedAt;
  bool get hasPendingOperation => _clientOperation != null;
  String get _key =>
      'cta.wifi.operation.${_boundDevice ?? remote.connections.connectedDeviceId ?? remote.repository.syncOwner}';
  void _notify() {
    if (!_closed) notifyListeners();
  }

  Future<Map<String, Object?>> _command(
    DeviceOperation op, [
    Map<String, Object?> payload = const {},
  ]) async => DeviceProtocol.object(await remote.command(op, payload));
  Future<void> restore() async {
    final prefs = await SharedPreferences.getInstance();
    if (_closed) return;
    _boundDevice = (await remote.connections.settings.read())?.deviceId;
    final stored = prefs.getString(_key);
    if (stored != null) {
      try {
        final value = jsonDecode(stored) as Map;
        _clientOperation = value['id'] as String;
        _startedAt = DateTime.fromMillisecondsSinceEpoch(
          value['started'] as int,
        );
      } catch (_) {
        await prefs.remove(_key);
        message = 'Previous recovery information was invalid. Reconnect to check the current player network.';
      }
    }
    if (_clientOperation != null) {
      switching = true;
      _watch();
    }
    if (remote.connections.snapshot.transport == TransportKind.wifi) {
      await refresh();
    }
  }

  void _connection() {
    if (_closed) return;
    _notify();
    if (remote.connections.snapshot.hardwareAuthenticated && !switching) {
      unawaited(refresh(scan: false));
    }
  }

  Future<void> refresh({bool scan = true}) async {
    if (busy || _closed) return;
    busy = true;
    error = null;
    _notify();
    try {
      status = await _command(DeviceOperation.wifiStatus);
      saved = ((await _command(DeviceOperation.wifiSaved))['networks'] as List)
          .map(DeviceProtocol.object)
          .toList();
      if (scan) {
        final result = await _command(DeviceOperation.wifiScan);
        networks =
            (result['networks'] as List)
                .map((e) => WifiNetwork.fromMap(DeviceProtocol.object(e)))
                .toList()
              ..sort((a, b) => b.strength.compareTo(a.strength));
        if (result['scan_available'] == false) message = 'Showing cached networks while the player’s recovery hotspot is active.';
      }
    } catch (_) {
      error = 'Could not read the player’s Wi-Fi networks. Reconnect to CT-A2000 and try again.';
    } finally {
      busy = false;
      _notify();
    }
  }

  static String? validate(String ssid, WifiSecurity security, String password) {
    final length = utf8.encode(ssid).length;
    if (length < 1 || length > 32) {
      return 'Network name must contain 1–32 UTF-8 bytes.';
    }
    if (security == WifiSecurity.unsupported) {
      return 'This network requires an unsupported authentication method.';
    }
    if (security != WifiSecurity.open &&
        (utf8.encode(password).length < 8 ||
            utf8.encode(password).length > 63)) {
      return 'Password must contain 8–63 UTF-8 bytes.';
    }
    return null;
  }

  Future<void> join({
    required String ssid,
    required WifiSecurity security,
    String password = '',
    bool hidden = false,
    List<int>? ssidBytes,
    String? uuid,
  }) async {
    if (busy || switching) return;
    if (uuid == null) {
      final invalid = validate(ssid, security, password);
      if (invalid != null) {
        error = invalid;
        _notify();
        return;
      }
    }
    final settings = await remote.connections.settings.read();
    if (settings == null ||
        remote.connections.snapshot.phase != ConnectionPhase.authenticated ||
        remote.connections.snapshot.transport != TransportKind.wifi) {
      error = 'Connect to CT-A2000 over Wi-Fi before changing its network.';
      _notify();
      return;
    }
    _boundDevice = settings.deviceId;
    if (settings.userDisconnected == true) {
      error = 'Reconnect to CT-A2000 before changing its network.';
      _notify();
      return;
    }
    _clientOperation = newMusicIdentifier();
    _startedAt = DateTime.now();
    await (await SharedPreferences.getInstance()).setString(
      _key,
      jsonEncode({
        'id': _clientOperation,
        'started': _startedAt!.millisecondsSinceEpoch,
      }),
    );
    busy = true;
    switching = true;
    error = null;
    message =
        'Switching the player’s network. Your phone or computer may need to join $ssid.';
    _notify();
    try {
      await _command(DeviceOperation.wifiConnect, {
        'client_operation_id': _clientOperation,
        'uuid': ?uuid,
        if (uuid == null) ...{
          'ssid': ssid,
          'ssid_bytes': ssidBytes ?? utf8.encode(ssid),
          'hidden': hidden,
          'security': switch (security) {
            WifiSecurity.open => 'open',
            WifiSecurity.wpa3 => 'sae',
            _ => 'wpa-psk',
          },
          if (security != WifiSecurity.open) 'password': password,
        },
      });
      await remote.connections.disconnect();
    } catch (e) {
      if (e is DeviceFailure && e.kind == DeviceFailureKind.invalidInput) {
        error = 'The player rejected this network configuration.';
        await _finish();
        return;
      }
      message = 'The switch response was lost. Looking for the trusted player; do not submit the password again.';
    } finally {
      busy = false;
      _notify();
    }
    _watch();
  }

  void _watch() {
    if (_closed) return;
    _timer?.cancel();
    final generation = ++_generation;
    _timer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => recover(generation: generation),
    );
    unawaited(recover(generation: generation));
  }

  Future<void> recover({int? generation}) async {
    if (_closed ||
        _recovering ||
        !switching ||
        generation != null && generation != _generation) {
      return;
    }
    if (_startedAt != null &&
        DateTime.now().difference(_startedAt!) > const Duration(minutes: 3)) {
      _timer?.cancel();
      switching = false;
      message = 'Could not rediscover CT-A2000. Join its previous network or recovery hotspot, reconnect, then resume recovery.';
      _notify();
      return;
    }
    _recovering = true;
    try {
      final settings = await remote.connections.settings.read();
      if (_boundDevice != null && settings?.deviceId != _boundDevice) {
        _timer?.cancel();
        switching = false;
        error = 'This network change belongs to a different saved player.';
        return;
      }
      if (settings?.userDisconnected == true) {
        _timer?.cancel();
        return;
      }
      if (remote.connections.snapshot.transport != TransportKind.wifi) {
        await remote.connections.reconnect(
          operation: 'wifiStatus',
          largeTransfer: true,
          automatic: true,
        );
        await remote.client.requestStatus();
      }
      if (_closed || generation != null && generation != _generation) return;
      status = await _command(DeviceOperation.wifiStatus);
      if (_closed || generation != null && generation != _generation) return;
      final operation = status?['operation'];
      if (operation is Map &&
          operation['client_operation_id'] == _clientOperation) {
        final phase = operation['phase'];
        if (phase == 'awaiting_confirmation') {
          await _command(DeviceOperation.wifiConfirm, {
            'operation_id': operation['id'],
          });
          message = 'Player connected. Its new network is confirmed.';
          await remote.synchronize();
          await _finish();
          await refresh();
        } else if ([
          'rolled_back',
          'hotspot_restored',
          'recovery_failed',
        ].contains(phase)) {
          message = switch (phase) {
            'rolled_back' => 'The previous network was restored. Check the network and password.',
            'hotspot_restored' => 'Recovery hotspot restored. Join it on this computer or phone, then reconnect.',
            _ => 'Network recovery failed. Check the player locally.',
          };
          await _finish();
        } else {
          message = 'The player is switching networks. Join its target network on this computer or phone if needed.';
        }
      } else {
        // No matching operation after service restart or a never-delivered request.
        message = 'Player reachable. No matching network switch is active; its current network is shown.';
        await _finish();
      }
    } catch (failure) {
      if (failure is DeviceFailure &&
          [
            DeviceFailureKind.identity,
            DeviceFailureKind.authentication,
            DeviceFailureKind.authorization,
          ].contains(failure.kind)) {
        _timer?.cancel();
        switching = false;
        error = 'The player could not be authenticated. Automatic recovery stopped; saved trust was not replaced.';
      } else {
        if (failure is DeviceFailure &&
            [
              DeviceFailureKind.transient,
              DeviceFailureKind.unavailable,
              DeviceFailureKind.cancelled,
            ].contains(failure.kind)) {
          await remote.connections.disconnect();
        }
        message = 'Waiting for CT-A2000. Unconfirmed changes roll back automatically; reconnect on the previous network or recovery hotspot.';
      }
    } finally {
      _recovering = false;
      _notify();
    }
  }

  void resumeRecovery() {
    _startedAt = DateTime.now();
    switching = true;
    _watch();
    _notify();
  }

  Future<void> _finish() async {
    switching = false;
    _timer?.cancel();
    ++_generation;
    await (await SharedPreferences.getInstance()).remove(_key);
    _clientOperation = null;
  }

  Future<void> forget(String uuid) async {
    try {
      await _command(DeviceOperation.wifiForget, {'uuid': uuid});
      await refresh(scan: false);
    } catch (_) {
      error = 'Could not forget this network. The active network and recovery hotspot are protected.';
      _notify();
    }
  }

  @override
  void dispose() {
    _closed = true;
    unawaited(_networkSubscription?.cancel());
    _timer?.cancel();
    ++_generation;
    remote.connections.removeListener(_connection);
    super.dispose();
  }
}
