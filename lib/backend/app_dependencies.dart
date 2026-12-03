import 'controllers/wifi_controller.dart';
import 'controllers/device_controller.dart';
import 'services/device/device_contracts.dart';
import 'services/device/platform_device.dart';
import 'services/device/platform_device_adapters.dart';
import 'services/device/device_music_service.dart';

import 'package:flutter/foundation.dart';

import 'controllers/library_controller.dart';
import 'controllers/playlist_controller.dart';
import 'controllers/lyrics_controller.dart';
import 'controllers/statistics_controller.dart';
import 'controllers/playback_controller.dart';

import 'services/database/local_music_repository.dart';
import 'services/audio/audio_service.dart';
import 'services/audio/local_audio_service.dart';
import 'services/audio/development_audio_registration.dart';
import 'services/database/music_database.dart';
import 'services/database/platform_database.dart';
import 'services/device/connection_manager.dart';
import 'services/device/json_http_client.dart';
import 'services/device/mobile_trust_storage.dart';
import 'services/device/pairing_service.dart';
import 'services/device/radxa_client.dart';
import 'services/artwork/artwork_service.dart';

/// Composition root. Network absence never prevents opening the local library.
class AppDependencies {
  AppDependencies._(
    this.database,
    this.music,
    this.connections,
    this.pairing,
    this.http,
    this.audio,
    this.developmentAudio, [
    this._providedDevice,
    ArtworkService? artworkService,
  ]) : artwork = artworkService ?? ArtworkService();

  final MusicDatabase database;
  final LocalMusicRepository music;
  final ConnectionManager connections;
  final PairingService pairing;
  final JsonHttpClient? http;
  final AudioService? audio;
  final DevelopmentAudioRegistration developmentAudio;
  final ArtworkService artwork;
  PlatformDeviceAdapters? adapters;
  late final DeviceMusicService? deviceMusic = adapters == null
      ? null
      : DeviceMusicService(radxa, connections, music);
  late final wifi = deviceMusic == null ? null : WifiController(deviceMusic!);
  late final library = LibraryController(
    music,
    artwork: artwork,
    remote: deviceMusic,
  );
  late final PlaylistController playlists = deviceMusic == null
      ? PlaylistController(music)
      : PlaylistController(music);
  late final lyrics = LyricsController(music, remote: deviceMusic);
  late final statistics = StatisticsController(music);
  late final playback = PlaybackController(
    music,
    audio: audio,
    remote: deviceMusic,
  );
  late final radxa =
      _providedDevice?.client ?? RadxaClient.production(connections);
  final DeviceController? _providedDevice;
  late final device =
      _providedDevice ??
      DeviceController(
        connections: connections,
        pairing: pairing,
        client: radxa,
      );

  /// Explicit composition seam; adapters are supplied by tests, never discovered
  /// or activated by a production flag. All controllers share the same database.
  @visibleForTesting
  static AppDependencies forTesting({
    required MusicDatabase database,
    required LocalMusicRepository music,
    required DeviceController device,
    AudioService? audio,
    ArtworkService? artwork,
  }) {
    return AppDependencies._(
      database,
      music,
      device.connections,
      device.pairing,
      null,
      audio,
      DevelopmentAudioRegistration(),
      device,
      artwork,
    );
  }

  static Future<AppDependencies> create({
    MusicDatabase? database,
    HttpConfiguration? httpConfiguration,
    AudioService? audioService,
    ArtworkService? artworkService,
    bool enableLocalPlayback = true,
    bool developmentAudioEnabled = const bool.fromEnvironment(
      'ENABLE_DEVELOPMENT_AUDIO',
    ),
  }) async {
    final local = database ?? await createPlatformDatabase();
    final repository = LocalMusicRepository(await local.open());
    final nativeWindows =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
    final platformAdapters = kIsWeb ? null : createDeviceAdapters();
    final registration = await DevelopmentAudioRegistrar(repository)
        .register(enabled: developmentAudioEnabled && !nativeWindows);
    final settings = nativeWindows
        ? WindowsDeviceSettingsStore()
        : MobileDeviceSettingsStore();
    final CredentialStore credentials = nativeWindows
        ? WindowsCredentialStore()
        : MobileCredentialStore();
    final connections = ConnectionManager.production(
      settings: settings,
      credentials: credentials,
      wifiTransport: platformAdapters?.wifi,
      bleTransport: platformAdapters?.ble,
      discoverEndpoints: platformAdapters?.discoverWifi,
    );
    // Only platform adapters establish device sessions; a dev HTTP probe grants no trust.
    final dependencies = AppDependencies._(
      local,
      repository,
      connections,
      PairingService.production(
        settings: settings,
        credentials: credentials,
        disconnect: connections.disconnect,
        wifiEnrollment: platformAdapters is WifiEnrollmentAdapter
            ? platformAdapters as WifiEnrollmentAdapter
            : null,
        wifiTransport: platformAdapters?.wifi,
        bondingAdapter: platformAdapters?.bonding,
        discoveryAdapter: platformAdapters?.discovery,
        identityVerifier: platformAdapters?.verifier,
      ),
      httpConfiguration == null
          ? null
          : JsonHttpClient(configuration: httpConfiguration),
      enableLocalPlayback && !nativeWindows
          ? audioService ?? LocalAudioService()
          : null,
      registration,
      null,
      artworkService,
    );
    dependencies.adapters = platformAdapters;
    // Device/storage availability never prevents the offline application opening.
    try {
      await dependencies.device.loadSavedDevice();
    } catch (_) {
      /* State retains the typed failure. */
    }
    await dependencies.deviceMusic?.initialize();
    try {
      await dependencies.wifi?.restore();
    } catch (_) {
      // Network recovery storage must not prevent opening the offline library.
    }
    return dependencies;
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    library.dispose();
    playlists.dispose();
    lyrics.dispose();
    statistics.dispose();
    wifi?.dispose();
    await device.close();
    await playback.close();
    await deviceMusic?.close();
    await adapters?.close();
    await artwork.pendingOperations;
    artwork.dispose();
    http?.close();
    await database.close();
  }
}
