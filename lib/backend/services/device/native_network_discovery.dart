import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:multicast_dns/multicast_dns.dart';

import 'device_contracts.dart';
import 'json_http_client.dart';

/// One socket per interface: receiving on all adapters does not ensure that
/// multicast queries leave through the Wi-Fi adapter on a Windows/VPN host.
Future<List<Uri>> discoverWifiDevices() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
  );
  if (interfaces.isEmpty) {
    throw const DeviceFailure(
      DeviceFailureKind.unavailable,
      diagnostic: 'No IPv4 network interface is available for local discovery.',
    );
  }
  var started = 0;
  final candidates = <Uri>{};
  await Future.wait(
    interfaces.map((interface) async {
      final sockets = <RawDatagramSocket>[];
      final client = MDnsClient(
        rawDatagramSocketFactory:
            (
              host,
              port, {
              bool reuseAddress = true,
              bool reusePort = false,
              int ttl = 255,
            }) async {
              final socket = await RawDatagramSocket.bind(
                host,
                port,
                reuseAddress: reuseAddress,
                reusePort: Platform.isWindows ? false : reusePort,
                ttl: ttl,
              );
              sockets.add(socket);
              socket.setRawOption(
                RawSocketOption(
                  RawSocketOption.levelIPv4,
                  RawSocketOption.IPv4MulticastInterface,
                  interface.addresses.first.rawAddress,
                ),
              );
              return socket;
            },
      );
      Timer? deadline;
      try {
        await client.start(
          interfacesFactory: (_) async => [interface],
          onError: (Object error) {
            debugPrint(
              'CT-A2000 mDNS receive failed on ${interface.name}: ${error.runtimeType}',
            );
          },
        );
        ++started;
        debugPrint('CT-A2000 mDNS started on ${interface.name}');
        deadline = Timer(const Duration(seconds: 10), client.stop);
        final instances = <String>{};
        await for (final ptr in client.lookup<PtrResourceRecord>(
          ResourceRecordQuery.serverPointer('_cta2000._tcp.local'),
          timeout: const Duration(seconds: 4),
        )) {
          instances.add(ptr.domainName);
        }
        await Future.wait(
          instances.map((name) async {
            await for (final srv in client.lookup<SrvResourceRecord>(
              ResourceRecordQuery.service(name),
              timeout: const Duration(seconds: 3),
            )) {
              if (srv.port < 1 || srv.port > 65535) continue;
              candidates.add(
                Uri(
                  scheme: 'https',
                  host: srv.target.replaceAll(RegExp(r'\.$'), ''),
                  port: srv.port,
                ),
              );
            }
          }),
        );
      } catch (error) {
        debugPrint(
          'CT-A2000 mDNS interface ${interface.name} failed: ${error is SocketException ? error.osError?.errorCode : error.runtimeType}',
        );
      } finally {
        deadline?.cancel();
        client.stop();
        for (final socket in sockets) {
          socket.close();
        }
      }
    }),
  );
  if (started == 0) {
    throw const DeviceFailure(
      DeviceFailureKind.unavailable,
      diagnostic: 'Local discovery could not open a multicast socket on any network interface. See discovery diagnostics.',
    );
  }
  debugPrint(
    'CT-A2000 mDNS completed: ${candidates.length} candidate(s), $started interface(s)',
  );
  return candidates.toList();
}

Future<List<InternetAddress>> resolveDeviceAddresses(String host) async {
  try {
    final addresses = await InternetAddress.lookup(host)
        .timeout(const Duration(seconds: 4));
    addresses.sort(
      (a, b) => (a.type == InternetAddressType.IPv4 ? 0 : 1).compareTo(
        b.type == InternetAddressType.IPv4 ? 0 : 1,
      ),
    );
    return addresses;
  } catch (_) {
    throw DeviceFailure(
      DeviceFailureKind.transient,
      diagnostic:
          'Could not resolve $host. Check the device hostname and local network.',
    );
  }
}

/// TLS still receives the original URI hostname; only the TCP address changes.
Future<ConnectionTask<Socket>> connectDeviceSocket(Uri uri) async {
  for (final address in await resolveDeviceAddresses(uri.host)) {
    ConnectionTask<Socket>? task;
    try {
      task = await Socket.startConnect(address, uri.port);
      await task.socket.timeout(const Duration(seconds: 2));
      return task;
    } catch (_) {
      task?.cancel();
      debugPrint(
        'CT-A2000 TCP connection failed: ${address.type.name}, port ${uri.port}',
      );
    }
  }
  throw const DeviceFailure(
    DeviceFailureKind.transient,
    diagnostic: 'The device hostname resolved, but its API port could not be reached on any address.',
  );
}

Future<void> probeDeviceEndpoint(Uri uri) async {
  HttpConfiguration(baseUri: uri);
  final task = await connectDeviceSocket(uri);
  final socket = await task.socket;
  socket.destroy();
}
