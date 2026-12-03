import 'dart:async';

import '../../models/device_models.dart';
import '../database/local_music_repository.dart';
import 'connection_manager.dart';
import 'device_contracts.dart';
import 'device_protocol.dart';
import 'radxa_client.dart';

class DeviceCleanupPending implements Exception {
  const DeviceCleanupPending();
}

/// Device writes precede cache refreshes. No offline edits or mutation replay.
class DeviceMusicService {
  DeviceMusicService(this.client, this.connections, this.repository);
  final RadxaClient client;
  final ConnectionManager connections;
  final LocalMusicRepository repository;
  final _libraryEvents = StreamController<void>.broadcast();
  Stream<void> get libraryEvents => _libraryEvents.stream;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  Stream<Map<String, Object?>> get playbackEvents => _events.stream;
  Timer? _timer;
  bool _polling = false, _closed = false, _recovering = false;
  StreamSubscription<Object?>? _networkEvents;
  int _session = -1;
  bool _eventFailed = false;
  DateTime _lastRecovery = DateTime.fromMillisecondsSinceEpoch(0);
  int _commands = 0;
  Future<void> _recover() async {
    if (!connections.automaticReconnectAllowed ||
        _recovering ||
        _commands > 0 ||
        DateTime.now().difference(_lastRecovery) <
            const Duration(seconds: 10)) {
      return;
    }
    _recovering = true;
    _lastRecovery = DateTime.now();
    try {
      await connections.reconnect(operation: 'status');
      if (connections.snapshot.hardwareAuthenticated) {
        await client.requestStatus();
        if (connections.snapshot.transport == TransportKind.wifi) {
          await synchronize();
        }
        final value = await playback();
        if (!_closed) _events.add(value);
      }
    } finally {
      _recovering = false;
    }
  }

  void _listen() {
    if (_session == connections.sessionGeneration && _networkEvents != null) {
      return;
    }
    _session = connections.sessionGeneration;
    _eventFailed = false;
    unawaited(_networkEvents?.cancel());
    _networkEvents = null;
    final session = _session;
    final source = connections.deviceEvents;
    if (source != null) {
      _networkEvents = source.listen(
        (raw) {
          if (_closed || session != connections.sessionGeneration) return;
          try {
            final value = DeviceProtocol.object(raw);
            final playback = DeviceProtocol.object(value['playback']);
            _events.add({...playback, '_session_generation': session});
          } catch (error, stack) {
            if (!_closed) _events.addError(error, stack);
          }
        },
        onError: (Object error, StackTrace stack) {
          if (_closed || session != connections.sessionGeneration) return;
          _eventFailed = true;
          if (!_closed) _events.addError(error, stack);
        },
        onDone: () {
          if (_closed || session != connections.sessionGeneration) return;
          _eventFailed = true;
          _events.addError(const DeviceFailure(DeviceFailureKind.transient));
        },
      );
    }
  }

  Future<void> _writes = Future.value();
  Future<Object?> command(
    DeviceOperation op, [
    Map<String, Object?> payload = const {},
  ]) async {
    ++_commands;
    try {
      return await client.command(op, payload);
    } finally {
      --_commands;
    }
  }

  Future<Map<String, Object?>> playback() async =>
      DeviceProtocol.object(await command(DeviceOperation.playbackState));
  void start() {
    if (_timer != null) return;
    connections.addListener(_connectionChanged);
    _listen();
    _timer ??= Timer.periodic(const Duration(milliseconds: 500), (_) async {
      if (_closed || _polling || _recovering || connections.testOnly) return;
      _listen();
      if (connections.snapshot.phase == ConnectionPhase.failed &&
          connections.snapshot.failure != DeviceFailureKind.transient) {
        return;
      }
      if (!connections.snapshot.hardwareAuthenticated ||
          connections.snapshot.transport == TransportKind.ble ||
          _eventFailed) {
        try {
          await _recover();
        } catch (_) {
          /* Backoff and BLE recovery remain available. */
        }
      }
      if (_closed || _polling || !connections.snapshot.hardwareAuthenticated) {
        return;
      }
      _polling = true;
      try {
        if (connections.snapshot.transport == TransportKind.wifi &&
            _networkEvents != null &&
            !_eventFailed) {
          return;
        }
        final value = await playback();
        if (!_closed) _events.add(value);
      } catch (error, stack) {
        if (!_closed) _events.addError(error, stack);
      } finally {
        _polling = false;
      }
    });
  }

  void _connectionChanged() {
    if (_closed) return;
    _listen();
  }

  Future<void> synchronize() async {
    if (connections.snapshot.transport != TransportKind.wifi) {
      throw const DeviceFailure(DeviceFailureKind.unsupported);
    }
    final snapshot = DeviceProtocol.object(
      await command(DeviceOperation.library),
    );
    await repository.replaceDeviceSnapshot(snapshot);
    if (!_closed) _libraryEvents.add(null);
  }

  Future<void> mutate(DeviceOperation op, Map<String, Object?> payload) {
    final task = _writes.then((_) async {
      if (connections.snapshot.transport != TransportKind.wifi) {
        throw const DeviceFailure(DeviceFailureKind.unsupported);
      }
      final result = DeviceProtocol.object(await command(op, payload));
      if (result['accepted'] != true) {
        await synchronize();
        if (result['cleanup_pending'] == true) {
          throw const DeviceCleanupPending();
        }
        throw const DeviceFailure(DeviceFailureKind.storage);
      }
      await synchronize();
    });
    _writes = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  Future<void> savePlaylist(
    String id, {
    String? name,
    String? description,
    bool changeDescription = false,
    List<Map<String, Object?>>? entries,
  }) async {
    final old = await repository.playlists.find(id);
    await mutate(DeviceOperation.savePlaylist, {
      'playlist_id': id,
      'name': name ?? old?.name,
      'description': changeDescription ? description : old?.description,
      'entries':
          entries ??
          (await repository.getEntries(id)).map((e) => e.toMap()).toList(),
    });
  }

  Future<void> close() async {
    _closed = true;
    connections.removeListener(_connectionChanged);
    _timer?.cancel();
    await _writes;
    await _networkEvents?.cancel();
    await _events.close();
    await _libraryEvents.close();
  }
}
