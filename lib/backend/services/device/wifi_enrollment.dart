import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'device_contracts.dart';

String certificateFingerprint(String pem) {
  try {
    final body = pem
        .replaceAll('-----BEGIN CERTIFICATE-----', '')
        .replaceAll('-----END CERTIFICATE-----', '')
        .replaceAll(RegExp(r'\s'), '');
    return sha256.convert(base64Decode(body)).toString();
  } catch (_) {
    throw const DeviceFailure(
      DeviceFailureKind.invalidInput,
      diagnostic: 'Invalid enrollment certificate.',
    );
  }
}

Map<String, Object?> validateWifiBundle(
  Map<String, Object?> bundle, {
  bool allowExpired = false,
}) {
  final secret = bundle['enrollment_secret'];
  final name = bundle['tls_server_name'];
  if (bundle['version'] != 1 ||
      bundle['device_id'] is! String ||
      (bundle['device_id'] as String).isEmpty ||
      bundle['session_id'] is! String ||
      secret is! String ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(secret) ||
      name is! String ||
      !RegExp(r'^[A-Za-z0-9.-]+$').hasMatch(name) ||
      name.isEmpty ||
      bundle['certificate_pem'] is! String ||
      bundle['expires_at'] is! int) {
    throw const DeviceFailure(
      DeviceFailureKind.invalidInput,
      diagnostic: 'Invalid Wi-Fi enrollment bundle. Paste the complete administrator JSON.',
    );
  }
  if (!allowExpired &&
      (bundle['expires_at'] as int) <= DateTime.now().millisecondsSinceEpoch) {
    throw const DeviceFailure(
      DeviceFailureKind.authorization,
      diagnostic:
          'Wi-Fi enrollment has expired. Open a new administrator window.',
    );
  }
  if (certificateFingerprint(bundle['certificate_pem'] as String) !=
      bundle['certificate_sha256']) {
    throw const DeviceFailure(
      DeviceFailureKind.identity,
      diagnostic: 'The imported certificate does not match the administrator fingerprint.',
    );
  }
  return bundle;
}
