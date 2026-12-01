import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart';
import 'package:multicast_dns/multicast_dns.dart';

import '../../models/device_models.dart';
import 'device_contracts.dart';
import 'device_protocol.dart';
import 'json_http_client.dart';
import 'platform_device_adapters.dart';

PlatformDeviceAdapters? createDeviceAdapters() =>
    Platform.isWindows ? NativeDeviceAdapters() : null;

class NativeDeviceAdapters
    implements
        PlatformDeviceAdapters,
        DeviceDiscoveryAdapter,
        BondingProvisioningAdapter,
        IdentityAuthorizationVerifier {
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
  static const service = '672ba7a0-28b1-4ab8-b94f-0551354fce00';
  @override
  Future<List<NearbyDevice>> discover(RequestCancellation cancellation) async {
    final subscription = central.discovered.listen((event) {
      _peers[event.peripheral.uuid.toString()] = event.peripheral;
    });
    try {
      await central.startDiscovery(serviceUUIDs: [UUID.fromString(service)]);
      await Future.any([
        Future<void>.delayed(const Duration(seconds: 5)),
        cancellation.cancelled,
      ]);
    } finally {
      await central.stopDiscovery();
      await subscription.cancel();
    }
    if (cancellation.isCancelled) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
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
    await central.connect(peer).timeout(const Duration(seconds: 10));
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
    final cancel = cancellation ?? RequestCancellation();
    await _connect(deviceId, cancel);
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
      final fragment = await central.readCharacteristic(
        _peer!,
        _characteristic(suffix),
      );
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
      final context = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(utf8.encode(credentials.pinnedIdentity));
      _client = HttpClient(context: context)
        ..connectionTimeout = const Duration(seconds: 4);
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
      throw const DeviceFailure(DeviceFailureKind.identity);
    } on SocketException {
      await disconnect();
      throw const DeviceFailure(DeviceFailureKind.transient);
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

/// DNS-SD supplies candidates only; certificate validation establishes trust.
Future<List<Uri>> discoverWifiDevices() async {
  final client = MDnsClient();
  final result = <Uri>[];
  try {
    await client.start();
    await for (final ptr in client.lookup<PtrResourceRecord>(
      ResourceRecordQuery.serverPointer('_cta2000._tcp.local'),
    )) {
      await for (final srv in client.lookup<SrvResourceRecord>(
        ResourceRecordQuery.service(ptr.domainName),
      )) {
        result.add(
          Uri(
            scheme: 'https',
            host: srv.target.replaceAll(RegExp(r'\.$'), ''),
            port: srv.port,
          ),
        );
      }
    }
  } finally {
    client.stop();
  }
  return result;
}
