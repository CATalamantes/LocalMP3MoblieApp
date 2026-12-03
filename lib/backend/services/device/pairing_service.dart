import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../../models/device_models.dart';
import 'device_contracts.dart';
import 'json_http_client.dart';
import 'wifi_enrollment.dart';

/// Coordinates platform enrollment and commits credentials only after verification.
class PairingService {
  PairingService.production({
    required this.settings,
    required this.credentials,
    this.disconnect,
    this.wifiEnrollment,
    this.wifiTransport,
    BondingProvisioningAdapter? bondingAdapter,
    IdentityAuthorizationVerifier? identityVerifier,
    DeviceDiscoveryAdapter? discoveryAdapter,
  }) : _bonding = bondingAdapter,
       _verifier = identityVerifier,
       _discovery = discoveryAdapter,
       _clock = DateTime.now,
       testOnly = false;

  PairingService.forTesting({
    required this.settings,
    required this.credentials,
    this.disconnect,
    this.wifiEnrollment,
    this.wifiTransport,
    required BondingProvisioningAdapter bondingAdapter,
    required IdentityAuthorizationVerifier identityVerifier,
    DeviceDiscoveryAdapter? discoveryAdapter,
    DateTime Function()? clock,
  }) : _bonding = bondingAdapter,
       _verifier = identityVerifier,
       _discovery = discoveryAdapter,
       _clock = clock ?? DateTime.now,
       testOnly = true;

  final WifiEnrollmentAdapter? wifiEnrollment;
  final DeviceTransport? wifiTransport;
  final DeviceSettingsStore settings;
  final CredentialStore credentials;
  final BondingProvisioningAdapter? _bonding;
  final IdentityAuthorizationVerifier? _verifier;
  final DeviceDiscoveryAdapter? _discovery;
  final DateTime Function() _clock;
  final bool testOnly;
  final Future<void> Function()? disconnect;
  RequestCancellation? _operation;
  int _generation = 0;
  bool _disposed = false, _busy = false;
  Future<void> _writes = Future.value();
  Future<void>? _closing;

  void _check(int generation) {
    if (_disposed ||
        generation != _generation ||
        (_operation?.isCancelled ?? false)) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
  }

  Future<T> _await<T>(Future<T> work, RequestCancellation cancellation) =>
      Future.any([
        work,
        cancellation.cancelled.then<T>(
          (_) => throw const DeviceFailure(DeviceFailureKind.cancelled),
        ),
      ]);

  void cancel() {
    ++_generation;
    _operation?.cancel();
    _operation = null;
  }

  Future<TrustedDeviceSummary?> loadSavedDevice() async {
    if (_disposed) throw const DeviceFailure(DeviceFailureKind.cancelled);
    final generation = _generation;
    try {
      await _writes;
      final saved = await settings.read();
      final secret = await credentials.read();
      if (_disposed || generation != _generation) {
        throw const DeviceFailure(DeviceFailureKind.cancelled);
      }
      if (saved == null && secret == null) return null;
      if (saved == null ||
          secret == null ||
          saved.deviceId.isEmpty ||
          saved.deviceId != secret.deviceId ||
          secret.credential.isEmpty ||
          secret.pinnedIdentity.isEmpty ||
          saved.baseUri.scheme != 'https') {
        throw const DeviceFailure(DeviceFailureKind.untrusted);
      }
      HttpConfiguration(baseUri: saved.baseUri);
      return TrustedDeviceSummary(
        deviceId: saved.deviceId,
        baseUri: saved.baseUri,
        autoReconnect: saved.autoReconnect,
        testOnly: testOnly,
      );
    } on DeviceFailure {
      rethrow;
    } catch (_) {
      throw const DeviceFailure(DeviceFailureKind.storage);
    }
  }

  Future<List<NearbyDevice>> discover() async {
    if (_disposed) throw const DeviceFailure(DeviceFailureKind.cancelled);
    if (_discovery == null || _busy) {
      throw const DeviceFailure(DeviceFailureKind.unavailable);
    }
    cancel();
    final generation = _generation;
    final cancellation = _operation = RequestCancellation();
    final found = await _await(_discovery.discover(cancellation), cancellation);
    _check(generation);
    return List.unmodifiable(found);
  }

  Future<void> pair(String deviceId, String passkey) async {
    if (_disposed) throw const DeviceFailure(DeviceFailureKind.cancelled);
    if (_bonding == null || _verifier == null || _busy) {
      throw const DeviceFailure(DeviceFailureKind.unavailable);
    }
    cancel();
    final generation = _generation;
    final cancellation = _operation = RequestCancellation();
    _busy = true;
    try {
      await _writes;
      _check(generation);
      if (await settings.read() != null || await credentials.read() != null) {
        throw const DeviceFailure(DeviceFailureKind.untrusted);
      }
      _check(generation);
      if (deviceId.isEmpty ||
          (testOnly && !RegExp(r'^\d{6}$').hasMatch(passkey))) {
        throw const DeviceFailure(DeviceFailureKind.authorization);
      }
      final window = !testOnly
          ? null
          : await _await(
              _bonding.inspectPairingWindow(deviceId, cancellation),
              cancellation,
            );
      _check(generation);
      if (testOnly && (window == null || !window.isOpenAt(_clock()))) {
        throw const DeviceFailure(DeviceFailureKind.unavailable);
      }
      final result = await _await(
        _bonding.provision(
          deviceId: deviceId,
          passkey: passkey,
          cancellation: cancellation,
        ),
        cancellation,
      );
      _check(generation);
      if (testOnly && !window!.isOpenAt(_clock())) {
        throw const DeviceFailure(DeviceFailureKind.unavailable);
      }
      if ((testOnly && result.deviceId != deviceId) ||
          result.credential.isEmpty ||
          result.pinnedIdentity.isEmpty ||
          result.baseUri.scheme != 'https') {
        throw const DeviceFailure(DeviceFailureKind.identity);
      }
      HttpConfiguration(baseUri: result.baseUri);
      await _await(
        _verifier.verifyProvisioning(result, cancellation: cancellation),
        cancellation,
      );
      _check(generation);
      final commit = _writes.then((_) async {
        _check(generation);
        if (testOnly && !window!.isOpenAt(_clock())) {
          throw const DeviceFailure(DeviceFailureKind.unavailable);
        }
        try {
          // Writes cannot be abandoned: forget/close drain them before clearing.
          await credentials.write(
            DeviceCredentials(
              deviceId: result.deviceId,
              credential: result.credential,
              pinnedIdentity: result.pinnedIdentity,
              tlsServerName: result.baseUri.host,
            ),
          );
          _check(generation);
          await settings.write(
            DeviceSettings(
              deviceId: result.deviceId,
              baseUri: result.baseUri,
              bleDiscoveryId: testOnly ? null : deviceId,
            ),
          );
          _check(generation);
        } catch (error) {
          var cleanupFailed = false;
          try {
            await settings.clear();
          } catch (_) {
            cleanupFailed = true;
          }
          try {
            await credentials.clear();
          } catch (_) {
            cleanupFailed = true;
          }
          if (!cleanupFailed && error is DeviceFailure) rethrow;
          throw const DeviceFailure(DeviceFailureKind.storage);
        }
      });
      _writes = commit.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      await commit;
      _check(generation);
    } on DeviceFailure {
      rethrow;
    } catch (_) {
      throw const DeviceFailure(DeviceFailureKind.storage);
    } finally {
      _busy = false;
    }
  }

  Future<void> pairWifi(
    String bundleText,
    Uri? endpoint, {
    bool resume = false,
  }) async {
    if (_disposed || _busy) {
      throw const DeviceFailure(DeviceFailureKind.unavailable);
    }
    final store = credentials;
    final adapter = wifiEnrollment, transport = wifiTransport;
    if (store is! PendingEnrollmentStore ||
        adapter == null ||
        transport == null) {
      throw const DeviceFailure(DeviceFailureKind.unsupported);
    }
    final pendingStore = store as PendingEnrollmentStore;
    cancel();
    final generation = _generation;
    final cancellation = _operation = RequestCancellation();
    _busy = true;
    try {
      await _writes;
      _check(generation);
      Map<String, Object?> pending;
      final staged = await pendingStore.readPendingEnrollment();
      if (resume) {
        if (staged == null) {
          throw const DeviceFailure(
            DeviceFailureKind.unavailable,
            diagnostic: 'There is no pending Wi-Fi enrollment.',
          );
        }
        pending = Map<String, Object?>.from(jsonDecode(staged) as Map);
      } else {
        if (staged == null &&
            (await settings.read() != null ||
                await credentials.read() != null)) {
          throw const DeviceFailure(
            DeviceFailureKind.untrusted,
            diagnostic: 'A device is already saved. Reconnect using its existing trust.',
          );
        }
        final bundle = validateWifiBundle(
          Map<String, Object?>.from(jsonDecode(bundleText) as Map),
        );
        final target = endpoint ?? Uri.parse(bundle['endpoint'] as String);
        HttpConfiguration(baseUri: target);
        final random = Random.secure();
        String hex(int length) => List.generate(
          length,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        final previous = staged == null
            ? null
            : Map<String, Object?>.from(jsonDecode(staged) as Map);
        final candidate = previous == null
            ? DeviceCredentials(
                deviceId: bundle['device_id'] as String,
                credential: hex(32),
                pinnedIdentity: bundle['certificate_pem'] as String,
                tlsServerName: bundle['tls_server_name'] as String,
              )
            : DeviceCredentials.fromMap(
                Map<String, Object?>.from(previous['credentials'] as Map),
              );
        if (candidate.deviceId != bundle['device_id'] ||
            candidate.tlsServerName != bundle['tls_server_name'] ||
            certificateFingerprint(candidate.pinnedIdentity) !=
                bundle['certificate_sha256']) {
          throw const DeviceFailure(
            DeviceFailureKind.identity,
            diagnostic:
                'A replacement bundle must identify the same pending device.',
          );
        }
        // Verify TLS before staging an unusable certificate. This status probe
        // cannot authorize a token; durable staging still precedes redemption.
        try {
          await transport.authenticate(
            DeviceSettings(deviceId: candidate.deviceId, baseUri: target),
            candidate,
            cancellation,
          );
        } on DeviceFailure catch (error) {
          if (error.kind != DeviceFailureKind.authentication) rethrow;
        } finally {
          await transport.disconnect();
        }
        _check(generation);
        pending = {
          'bundle': bundle,
          'endpoint': target.toString(),
          'credentials': candidate.toMap(),
          'companionId': previous?['companionId'] ?? hex(16),
        };
        final write = _writes.then((_) async {
          _check(generation);
          await pendingStore.writePendingEnrollment(jsonEncode(pending));
        });
        _writes = write.then<void>((_) {}, onError: (Object _) {});
        await write;
      }
      _check(generation);
      final bundle = validateWifiBundle(
        Map<String, Object?>.from(pending['bundle'] as Map),
        allowExpired: true,
      );
      final candidate = DeviceCredentials.fromMap(
        Map<String, Object?>.from(pending['credentials'] as Map),
      );
      final target = endpoint ?? Uri.parse(pending['endpoint'] as String);
      final deviceSettings = DeviceSettings(
        deviceId: candidate.deviceId,
        baseUri: target,
      );
      bool authenticated = false;
      try {
        await transport.authenticate(deviceSettings, candidate, cancellation);
        authenticated = true;
      } on DeviceFailure catch (error) {
        if (error.kind != DeviceFailureKind.authentication) rethrow;
      } finally {
        await transport.disconnect();
      }
      _check(generation);
      if (!authenticated) {
        await adapter.enrollWifi(
          bundle,
          target,
          candidate,
          pending['companionId'] as String,
          cancellation,
        );
        _check(generation);
        try {
          await transport.authenticate(deviceSettings, candidate, cancellation);
        } finally {
          await transport.disconnect();
        }
      }
      _check(generation);
      final commit = _writes.then((_) async {
        _check(generation);
        await credentials.write(candidate);
        await settings.write(deviceSettings);
        _check(generation);
        await pendingStore.clearPendingEnrollment();
      });
      _writes = commit.then<void>((_) {}, onError: (Object _) {});
      await commit;
    } on DeviceFailure {
      rethrow;
    } on FormatException {
      throw const DeviceFailure(
        DeviceFailureKind.invalidInput,
        diagnostic: 'Paste the complete administrator enrollment JSON.',
      );
    } catch (_) {
      throw const DeviceFailure(
        DeviceFailureKind.storage,
        diagnostic: 'Enrollment did not finish. Its protected pending record can be resumed.',
      );
    } finally {
      _busy = false;
    }
  }

  /// Local cleanup only; neither OS bond removal nor remote revocation is claimed.
  Future<void> forget() {
    if (_disposed) {
      return Future.error(const DeviceFailure(DeviceFailureKind.cancelled));
    }
    cancel();
    final cleanup = _writes.then((_) async {
      var failed = false;
      try {
        await disconnect?.call();
      } catch (_) {
        failed = true;
      }
      try {
        await settings.clear();
      } catch (_) {
        failed = true;
      }
      try {
        await credentials.clear();
      } catch (_) {
        failed = true;
      }
      if (failed) throw const DeviceFailure(DeviceFailureKind.storage);
    });
    _writes = cleanup.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return cleanup;
  }

  Future<void> updateSettings(DeviceSettings updated) {
    if (_disposed) {
      return Future.error(const DeviceFailure(DeviceFailureKind.cancelled));
    }
    cancel();
    final generation = _generation;
    final update = _writes.then((_) async {
      _check(generation);
      await disconnect?.call();
      final saved = await settings.read();
      final secret = await credentials.read();
      if (saved == null ||
          secret == null ||
          saved.deviceId != updated.deviceId ||
          secret.deviceId != updated.deviceId ||
          secret.credential.isEmpty ||
          secret.pinnedIdentity.isEmpty ||
          updated.baseUri.scheme != 'https') {
        throw const DeviceFailure(DeviceFailureKind.untrusted);
      }
      HttpConfiguration(baseUri: updated.baseUri);
      _check(generation);
      await settings.write(
        DeviceSettings(
          deviceId: updated.deviceId,
          baseUri: updated.baseUri,
          autoReconnect: updated.autoReconnect,
          bleDiscoveryId: updated.bleDiscoveryId,
          userDisconnected: saved.userDisconnected,
        ),
      );
    });
    _writes = update.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return update;
  }

  void dispose() {
    if (!_disposed) {
      cancel();
      _disposed = true;
    }
  }

  Future<void> close() => _closing ??= () async {
    dispose();
    await _writes;
  }();
}
