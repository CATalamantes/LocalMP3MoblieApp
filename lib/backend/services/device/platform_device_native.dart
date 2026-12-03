import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

import 'native_network_discovery.dart';
import 'wifi_identity.dart';
import 'wifi_enrollment.dart';
export 'native_network_discovery.dart' show discoverWifiDevices;

import '../../models/device_models.dart';
import 'device_contracts.dart';
import 'device_protocol.dart';
import 'json_http_client.dart';
import 'platform_device_adapters.dart';

PlatformDeviceAdapters? createDeviceAdapters() =>
    ((Platform.isWindows && defaultTargetPlatform == TargetPlatform.windows) ||
        (Platform.isAndroid &&
            defaultTargetPlatform == TargetPlatform.android) ||
        (Platform.isIOS && defaultTargetPlatform == TargetPlatform.iOS))
    ? NativeDeviceAdapters()
    : null;

/// Aggregates advertisements and scan responses; names never establish a match.
class BleScanObservations {
  BleScanObservations(this.service);
  final UUID service;
  int advertisements = 0;
  final matching = <String>{};
  final observedServices = <UUID>{};
  bool observe(String id, Iterable<UUID> services) {
    advertisements++;
    final values = services.toSet();
    if (observedServices.length < 32) observedServices.addAll(values.take(32));
    if (values.contains(service)) matching.add(id);
    return matching.contains(id);
  }

  String get emptyDiagnostic => advertisements == 0
      ? 'Windows received no BLE advertisements. Check the radio and backend BLE readiness.'
      : 'Windows received $advertisements BLE advertisements, but none advertised the CT-A2000 service UUID. Check backend GATT and advertisement registration.';
}

class NativeDeviceAdapters
    implements
        PlatformDeviceAdapters,
        DeviceDiscoveryAdapter,
        BondingProvisioningAdapter,
        IdentityAuthorizationVerifier,
        WifiEnrollmentAdapter {
  NativeDeviceAdapters([this._central]);
  CentralManager? _central;
  StreamSubscription<PeripheralConnectionStateChangedEventArgs>?
  _connectionSubscription;
  CentralManager get central {
    if (_central == null) {
      _central = CentralManager();
      _connectionSubscription = _central!.connectionStateChanged.listen((
        event,
      ) {
        if (event.state == ConnectionState.disconnected &&
            event.peripheral.uuid == _peer?.uuid) {
          _peer = null;
          _characteristics = [];
        }
      });
    }
    return _central!;
  }

  final _peers = <String, Peripheral>{};
  Peripheral? _peer;
  List<GATTCharacteristic> _characteristics = [];
  ProvisioningResult? _provisioned;
  Future<void> _serial = Future.value();
  Future<void> _scanSerial = Future.value();
  @override
  late final DeviceTransport wifi = _WifiTransport();
  @override
  late final DeviceTransport ble = _BleTransport(this);
  @override
  DeviceDiscoveryAdapter get discovery => this;
  @override
  BondingProvisioningAdapter get bonding => this;
  @override
  IdentityAuthorizationVerifier get verifier => this;
  @override
  Future<List<Uri>> discoverWifi() => discoverWifiDevices();
  @override
  Future<void> probeWifi(Uri endpoint) => probeDeviceEndpoint(endpoint);
  @override
  Future<void> enrollWifi(
    Map<String, Object?> bundle,
    Uri endpoint,
    DeviceCredentials candidate,
    String companionId,
    RequestCancellation cancellation,
  ) async {
    validateWifiBundle(bundle);
    final client = pinnedWifiClient(candidate, endpoint);
    try {
      if (cancellation.isCancelled) {
        throw const DeviceFailure(DeviceFailureKind.cancelled);
      }
      final request = await client.postUrl(
        endpoint.resolve('/v1/enrollment/wifi'),
      );
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'session_id': bundle['session_id'],
          'enrollment_secret': bundle['enrollment_secret'],
          'device_id': candidate.deviceId,
          'companion_id': companionId,
          'credential': candidate.credential,
        }),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 4));
      if (response.statusCode != 200) {
        throw DeviceFailure(
          response.statusCode >= 500
              ? DeviceFailureKind.transient
              : response.statusCode == 403
              ? DeviceFailureKind.authorization
              : DeviceFailureKind.protocol,
          diagnostic: response.statusCode >= 500
              ? 'Enrollment could not finish. Resume the protected pending enrollment.'
              : 'Wi-Fi enrollment was rejected. It may be expired, consumed, or a companion is already authorized.',
        );
      }
      final value = DeviceProtocol.object(jsonDecode(text));
      if (value['device_id'] != candidate.deviceId ||
          value['accepted'] != true) {
        throw const DeviceFailure(DeviceFailureKind.identity);
      }
    } on HandshakeException {
      throw const DeviceFailure(
        DeviceFailureKind.identity,
        diagnostic: 'The device certificate or TLS identity did not match the enrollment bundle.',
      );
    } on SocketException {
      throw const DeviceFailure(DeviceFailureKind.transient);
    } on TimeoutException {
      throw const DeviceFailure(
        DeviceFailureKind.transient,
        diagnostic: 'Enrollment reply was interrupted. Resume the pending enrollment before opening another window.',
      );
    } finally {
      client.close(force: true);
    }
  }

  static const service = '672ba7a0-28b1-4ab8-b94f-0551354fce00';
  Future<void> _ready(RequestCancellation cancellation) async {
    if (cancellation.isCancelled) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    if (central.state == BluetoothLowEnergyState.unknown) {
      final initialized = Completer<void>();
      final subscription = central.stateChanged.listen((event) {
        if (event.state != BluetoothLowEnergyState.unknown &&
            !initialized.isCompleted) {
          initialized.complete();
        }
      });
      try {
        if (central.state != BluetoothLowEnergyState.unknown &&
            !initialized.isCompleted) {
          initialized.complete();
        }
        await Future.any([
          initialized.future,
          cancellation.cancelled.then(
            (_) => throw const DeviceFailure(DeviceFailureKind.cancelled),
          ),
        ]).timeout(
          const Duration(seconds: 8),
          onTimeout: () => throw const DeviceFailure(
            DeviceFailureKind.unavailable,
            diagnostic: 'Windows Bluetooth adapter initialization timed out.',
          ),
        );
      } finally {
        await subscription.cancel();
      }
    }
    if (cancellation.isCancelled) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    if (central.state != BluetoothLowEnergyState.poweredOn) {
      throw DeviceFailure(
        DeviceFailureKind.unavailable,
        diagnostic: 'Windows Bluetooth adapter is ${central.state.name}.',
      );
    }
  }

  @override
  Future<List<NearbyDevice>> discover(RequestCancellation cancellation) {
    final result = _scanSerial.then((_) => _discover(cancellation));
    _scanSerial = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<List<NearbyDevice>> _discover(RequestCancellation cancellation) async {
    await _ready(cancellation);
    _peers.clear();
    final observations = BleScanObservations(UUID.fromString(service));
    final subscription = central.discovered.listen((event) {
      final id = event.peripheral.uuid.toString();
      final services = [
        ...event.advertisement.serviceUUIDs,
        ...event.advertisement.serviceData.keys,
      ];
      if (observations.observe(id, services)) _peers[id] = event.peripheral;
      if (observations.advertisements <= 12) {
        debugPrint(
          'CT-A2000 BLE advertisement ${observations.advertisements}: UUIDs=${services.join(',')}, RSSI=${event.rssi}',
        );
      }
    });
    try {
      for (final useFilter in [true, false]) {
        debugPrint(
          'CT-A2000 BLE scan: ${useFilter ? 'service filter' : 'local UUID matching'}',
        );
        var scanning = false;
        try {
          scanning = true;
          await central
              .startDiscovery(
                serviceUUIDs: useFilter ? [UUID.fromString(service)] : [],
              )
              .timeout(const Duration(seconds: 8));
          await Future.any([
            Future<void>.delayed(const Duration(seconds: 5)),
            cancellation.cancelled,
          ]);
        } finally {
          if (scanning) {
            try {
              await central.stopDiscovery().timeout(const Duration(seconds: 5));
            } catch (_) {
              throw const DeviceFailure(
                DeviceFailureKind.unavailable,
                diagnostic: 'Windows BLE scan could not stop within its deadline. Check the Bluetooth adapter before scanning again.',
              );
            }
          }
        }
        if (cancellation.isCancelled) {
          throw const DeviceFailure(DeviceFailureKind.cancelled);
        }
        if (_peers.isNotEmpty) break;
      }
    } on DeviceFailure {
      rethrow;
    } on TimeoutException {
      throw const DeviceFailure(
        DeviceFailureKind.unavailable,
        diagnostic:
            'Windows BLE scanning did not start or finish within its deadline.',
      );
    } on PlatformException catch (error) {
      throw DeviceFailure(
        DeviceFailureKind.unavailable,
        diagnostic:
            'Windows BLE scan failed (${error.code}). Check the Bluetooth adapter diagnostics.',
      );
    } finally {
      await subscription.cancel();
    }
    debugPrint(
      'CT-A2000 BLE scan completed: ${observations.advertisements} advertisement(s), ${_peers.length} candidate(s), UUIDs=${observations.observedServices.join(',')}',
    );
    if (_peers.isEmpty) {
      throw DeviceFailure(
        DeviceFailureKind.unavailable,
        diagnostic: observations.emptyDiagnostic,
      );
    }
    return _peers.keys
        .map(
          (id) => NearbyDevice(
            discoveryId: id,
            displayName: 'CT-A2000 (unverified)',
          ),
        )
        .toList();
  }

  Future<void> _connect(
    String? discoveryId,
    RequestCancellation cancellation,
  ) async {
    if (_peer != null &&
        (discoveryId == null || _peer!.uuid.toString() == discoveryId)) {
      return;
    }
    if (_peer != null) {
      await central.disconnect(_peer!);
      _peer = null;
    }
    if (discoveryId == null || !_peers.containsKey(discoveryId)) {
      await discover(cancellation);
    }
    final peers = discoveryId == null
        ? _peers.values.toList()
        : [_peers[discoveryId]].whereType<Peripheral>().toList();
    if (peers.isEmpty) throw const DeviceFailure(DeviceFailureKind.unavailable);
    // Each candidate is authenticated by the protected GATT request, never its name.
    final peer = peers.first;
    await _ready(cancellation);
    try {
      await central.connect(peer).timeout(const Duration(seconds: 10));
    } on PlatformException catch (error) {
      throw DeviceFailure(
        DeviceFailureKind.transient,
        diagnostic:
            'Windows GATT connection failed (${error.code}). Verify LE discovery and the enrollment window.',
      );
    } on TimeoutException {
      throw const DeviceFailure(
        DeviceFailureKind.transient,
        diagnostic:
            'Windows GATT connection timed out before service discovery.',
      );
    }
    try {
      final services = await central.discoverGATT(peer);
      _characteristics = services
          .where((s) => s.uuid.toString() == service)
          .expand((s) => s.characteristics)
          .toList();
      if (_characteristics.length < 3) {
        throw const DeviceFailure(DeviceFailureKind.protocol);
      }
      _peer = peer;
    } catch (_) {
      await central.disconnect(peer);
      rethrow;
    }
  }

  GATTCharacteristic _characteristic(String suffix) =>
      _characteristics.firstWhere(
        (c) => c.uuid.toString() == '672ba7a0-28b1-4ab8-b94f-0551354fce$suffix',
      );
  @override
  Future<PairingWindow?> inspectPairingWindow(
    String deviceId,
    RequestCancellation cancellation,
  ) async => null;
  @override
  Future<ProvisioningResult> provision({
    required String deviceId,
    required String passkey,
    RequestCancellation? cancellation,
  }) async {
    if (!Platform.isWindows) {
      throw const DeviceFailure(
        DeviceFailureKind.unsupported,
        diagnostic: 'Use Wi-Fi enrollment on this platform.',
      );
    }
    final cancel = cancellation ?? RequestCancellation();
    await _ready(cancel);
    if (!_peers.containsKey(deviceId)) await discover(cancel);
    final peer = _peers[deviceId];
    if (peer == null) {
      throw const DeviceFailure(
        DeviceFailureKind.unavailable,
        diagnostic: 'The selected BLE device is no longer visible. Scan again.',
      );
    }
    final address = peer.uuid.value
        .skip(10)
        .fold<int>(0, (value, byte) => (value << 8) | byte);
    debugPrint('CT-A2000 requesting authenticated Windows LE pairing');
    try {
      await const MethodChannel('cta2000/windows_pairing')
          .invokeMethod<int>('pair', address)
          .timeout(const Duration(seconds: 110));
    } on PlatformException catch (error) {
      throw DeviceFailure(
        DeviceFailureKind.authentication,
        diagnostic:
            'Windows pairing failed (${error.code}). Keep the Radxa enrollment terminal open and complete its passkey dialog.',
      );
    } on TimeoutException {
      throw const DeviceFailure(
        DeviceFailureKind.authentication,
        diagnostic: 'Windows pairing timed out. Reopen enrollment and complete the Windows passkey prompt.',
      );
    }
    if (cancel.isCancelled) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    await _connect(deviceId, cancel);
    try {
      await central.writeCharacteristic(
        _peer!,
        _characteristic('03'),
        value: Uint8List.fromList([0]),
        type: GATTCharacteristicWriteType.withResponse,
      );
    } on PlatformException catch (error) {
      throw DeviceFailure(
        DeviceFailureKind.authorization,
        diagnostic:
            'Secure BLE enrollment could not start (${error.code}). Check the enrollment window and authenticated bond.',
      );
    }
    // BlueZ requires authenticated Secure Connections for this read. Complete
    // Windows OS passkey pairing using the code displayed in the SSH terminal.
    final bytes = await _readPages('03', cancel);
    final map = DeviceProtocol.object(jsonDecode(utf8.decode(bytes)));
    final result = ProvisioningResult(
      deviceId: DeviceProtocol.text(map, 'device_id'),
      baseUri: Uri.parse(DeviceProtocol.text(map, 'base_uri')),
      credential: DeviceProtocol.text(map, 'credential'),
      pinnedIdentity: DeviceProtocol.text(map, 'pinned_identity'),
    );
    if (cancel.isCancelled) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    _provisioned = result;
    return result;
  }

  @override
  Future<void> verifyProvisioning(
    ProvisioningResult result, {
    RequestCancellation? cancellation,
  }) async {
    if (!identical(result, _provisioned) ||
        result.baseUri.scheme != 'https' ||
        result.credential.length != 64 ||
        !result.pinnedIdentity.contains('BEGIN CERTIFICATE')) {
      throw const DeviceFailure(DeviceFailureKind.identity);
    }
    // Corroborate identity over the same OS-authenticated BLE connection.
    final raw = DeviceProtocol.object(
      await exchange({
        'protocol_version': 1,
        'request_id': 'enrollment-verify',
        'operation': 'status',
        'payload': <String, Object?>{},
      }, cancellation ?? RequestCancellation()),
    );
    final status = DeviceProtocol.object(
      DeviceProtocol.response(raw, 'enrollment-verify'),
    );
    if (status['device_id'] != result.deviceId) {
      throw const DeviceFailure(DeviceFailureKind.identity);
    }
  }

  Future<List<int>> _readPages(
    String suffix,
    RequestCancellation cancel,
  ) async {
    final bytes = <int>[];
    for (var page = 0; page < 900; page++) {
      if (cancel.isCancelled) {
        throw const DeviceFailure(DeviceFailureKind.cancelled);
      }
      late Uint8List fragment;
      try {
        fragment = await central
            .readCharacteristic(_peer!, _characteristic(suffix))
            .timeout(const Duration(seconds: 8));
      } on PlatformException catch (error) {
        throw DeviceFailure(
          DeviceFailureKind.authorization,
          diagnostic:
              'Secure BLE read failed (${error.code}). Check the enrollment terminal and authenticated pairing.',
        );
      } on TimeoutException {
        throw const DeviceFailure(
          DeviceFailureKind.transient,
          diagnostic: 'BLE credential/status transfer timed out. Retry enrollment on the same bonded device.',
        );
      }
      if (fragment.length < 2 || fragment.length > 20 || fragment[0] > 1) {
        throw const DeviceFailure(DeviceFailureKind.protocol);
      }
      bytes.addAll(fragment.skip(1));
      if (fragment[0] == 1) return bytes;
    }
    throw const DeviceFailure(DeviceFailureKind.protocol);
  }

  Future<Object?> exchange(
    Map<String, Object?> request,
    RequestCancellation cancel,
  ) {
    final task = _serial.then((_) async {
      if (cancel.isCancelled) {
        throw const DeviceFailure(DeviceFailureKind.cancelled);
      }
      await _connect(null, cancel);
      final bytes = utf8.encode(jsonEncode(request));
      if (bytes.length > 16384) {
        throw const DeviceFailure(DeviceFailureKind.invalidInput);
      }
      final limit = await central.getMaximumWriteLength(
        _peer!,
        type: GATTCharacteristicWriteType.withResponse,
      );
      final size = (limit - 2).clamp(1, 510);
      for (var offset = 0; offset < bytes.length; offset += size) {
        if (cancel.isCancelled) {
          throw const DeviceFailure(DeviceFailureKind.cancelled);
        }
        final end = (offset + size).clamp(0, bytes.length);
        await central.writeCharacteristic(
          _peer!,
          _characteristic('01'),
          value: Uint8List.fromList([
            offset == 0 ? 0 : 1,
            end == bytes.length ? 1 : 0,
            ...bytes.sublist(offset, end),
          ]),
          type: GATTCharacteristicWriteType.withResponse,
        );
      }
      return jsonDecode(utf8.decode(await _readPages('02', cancel)));
    });
    _serial = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  @override
  Future<void> close() async {
    await wifi.disconnect();
    await _connectionSubscription?.cancel();
    await _serial;
    if (_peer != null) await central.disconnect(_peer!);
    _peer = null;
    _characteristics = [];
  }
}

class _BleTransport implements DeviceTransport {
  _BleTransport(this.owner);
  final NativeDeviceAdapters owner;
  String? _id;
  @override
  TransportKind get kind => TransportKind.ble;
  @override
  bool supports(String operation) => {
    'revokeTrust',
    'status',
    'capabilities',
    'playbackState',
    'play',
    'pause',
    'resume',
    'stop',
    'next',
    'previous',
    'seek',
    'setVolume',
    'wifiScan',
    'wifiSaved',
    'wifiStatus',
    'wifiConnect',
    'wifiForget',
    'audioScan',
    'audioDevices',
    'audioPair',
    'audioConnect',
    'audioDisconnect',
    'audioSelect',
  }.contains(operation);
  @override
  Future<void> authenticate(
    DeviceSettings settings,
    DeviceCredentials credentials,
    RequestCancellation cancellation,
  ) async {
    await owner._connect(settings.bleDiscoveryId, cancellation);
    final raw = await owner.exchange({
      'protocol_version': 1,
      'request_id': 'ble-auth',
      'operation': 'status',
      'payload': <String, Object?>{},
    }, cancellation);
    final value = DeviceProtocol.object(
      DeviceProtocol.response(raw, 'ble-auth'),
    );
    if (value['device_id'] != settings.deviceId) {
      throw const DeviceFailure(DeviceFailureKind.identity);
    }
    _id = settings.deviceId;
  }

  @override
  Future<Object?> send(
    String operation,
    Object? payload,
    RequestCancellation cancellation,
  ) async {
    if (_id == null) {
      throw const DeviceFailure(DeviceFailureKind.authentication);
    }
    return owner.exchange(DeviceProtocol.object(payload), cancellation);
  }

  @override
  Future<void> disconnect() async {
    _id = null;
  }
}

class _WifiTransport implements DeviceTransport, DeviceEventTransport {
  WebSocket? _socket;
  int _generation = 0;
  final _events = StreamController<Object?>.broadcast();
  @override
  Stream<Object?> get deviceEvents => _events.stream;
  HttpClient? _client;
  DeviceSettings? _settings;
  DeviceCredentials? _credentials;
  @override
  TransportKind get kind => TransportKind.wifi;
  @override
  bool supports(String operation) =>
      DeviceOperation.values.any((o) => o.name == operation);
  @override
  Future<void> authenticate(
    DeviceSettings settings,
    DeviceCredentials credentials,
    RequestCancellation cancellation,
  ) async {
    await disconnect();
    try {
      _client = pinnedWifiClient(credentials, settings.baseUri);
      _settings = settings;
      _credentials = credentials;
      final value = await _request({
        'protocol_version': 1,
        'request_id': 'wifi-auth',
        'operation': 'status',
        'payload': <String, Object?>{},
      }, cancellation);
      final status = DeviceProtocol.object(
        DeviceProtocol.response(value, 'wifi-auth'),
      );
      if (status['device_id'] != settings.deviceId) {
        throw const DeviceFailure(DeviceFailureKind.identity);
      }
      final eventUri = settings.baseUri
          .resolve('/v1/events')
          .replace(scheme: 'wss');
      _socket = await WebSocket.connect(
        eventUri.toString(),
        headers: {
          HttpHeaders.authorizationHeader: 'Bearer ${credentials.credential}',
        },
        customClient: _client,
      ).timeout(const Duration(seconds: 5));
      final generation = _generation;
      _socket!.listen(
        (raw) {
          if (generation != _generation) return;
          try {
            _events.add(jsonDecode(raw as String));
          } catch (_) {
            _events.addError(const DeviceFailure(DeviceFailureKind.protocol));
          }
        },
        onError: (Object error) {
          if (generation != _generation) return;
          _events.addError(const DeviceFailure(DeviceFailureKind.transient));
        },
        onDone: () {
          if (generation != _generation) return;
          _events.addError(const DeviceFailure(DeviceFailureKind.transient));
        },
      );
    } on HandshakeException {
      await disconnect();
      throw const DeviceFailure(
        DeviceFailureKind.identity,
        diagnostic: 'Device TLS certificate or hostname validation failed. Trust was not changed.',
      );
    } on SocketException {
      await disconnect();
      throw const DeviceFailure(DeviceFailureKind.transient);
    } on HttpException {
      await disconnect();
      throw const DeviceFailure(DeviceFailureKind.transient);
    } on WebSocketException {
      await disconnect();
      throw const DeviceFailure(DeviceFailureKind.transient);
    } on DeviceFailure {
      await disconnect();
      rethrow;
    }
  }

  Future<Object?> _request(
    Map<String, Object?> body,
    RequestCancellation cancellation,
  ) async {
    if (cancellation.isCancelled) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    final request = await _client!.postUrl(
      _settings!.baseUri.resolve('/v1/commands'),
    );
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${_credentials!.credential}',
    );
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
    final ended = Completer<void>();
    unawaited(
      Future.any([cancellation.cancelled, ended.future]).then((_) {
        if (!ended.isCompleted) request.abort();
      }),
    );
    try {
      final response = await request.close();
      if (response.statusCode != 200) {
        await response.drain<void>();
        throw DeviceFailure(
          response.statusCode == 401
              ? DeviceFailureKind.authentication
              : response.statusCode == 403
              ? DeviceFailureKind.authorization
              : DeviceFailureKind.protocol,
        );
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length > 16 * 1024 * 1024) {
          throw const DeviceFailure(DeviceFailureKind.protocol);
        }
      }
      return jsonDecode(utf8.decode(bytes));
    } on SocketException {
      throw const DeviceFailure(DeviceFailureKind.transient);
    } on HttpException {
      throw const DeviceFailure(DeviceFailureKind.transient);
    } finally {
      ended.complete();
    }
  }

  @override
  Future<Object?> send(
    String operation,
    Object? payload,
    RequestCancellation cancellation,
  ) => _request(DeviceProtocol.object(payload), cancellation);
  @override
  Future<void> disconnect() async {
    ++_generation;
    await _socket?.close();
    _socket = null;
    _client?.close(force: true);
    _client = null;
    _settings = null;
    _credentials = null;
  }
}
