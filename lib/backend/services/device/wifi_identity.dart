import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'device_contracts.dart';
import 'json_http_client.dart';
import 'native_network_discovery.dart';
import 'wifi_enrollment.dart';

/// TCP routing may change; the verified TLS hostname and exact certificate do not.
HttpClient pinnedWifiClient(DeviceCredentials credentials, Uri endpoint) {
  HttpConfiguration(baseUri: endpoint);
  final fingerprint = certificateFingerprint(credentials.pinnedIdentity);
  final context = SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(utf8.encode(credentials.pinnedIdentity));
  return HttpClient(context: context)
    ..connectionTimeout = const Duration(seconds: 4)
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, proxyHost, proxyPort) async {
      final task = await connectDeviceSocket(uri);
      final socket = await task.socket;
      try {
        final secure = await SecureSocket.secure(
          socket,
          host: credentials.tlsServerName ?? endpoint.host,
          context: context,
        ).timeout(const Duration(seconds: 4));
        final peer = secure.peerCertificate;
        if (peer == null ||
            sha256.convert(peer.der).toString() != fingerprint) {
          secure.destroy();
          throw const DeviceFailure(DeviceFailureKind.identity);
        }
        return ConnectionTask.fromSocket(
          Future<Socket>.value(secure),
          secure.destroy,
        );
      } catch (_) {
        socket.destroy();
        rethrow;
      }
    };
}
