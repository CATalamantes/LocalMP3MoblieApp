import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'dart:async';

import '../../models/device_models.dart';
import '../../models/music_models.dart';
import '../database/local_music_repository.dart';
import 'connection_manager.dart';
import 'device_contracts.dart';
import 'device_protocol.dart';
import 'radxa_client.dart';

class DeviceCleanupPending implements Exception {
  const DeviceCleanupPending();
}

/// Durable local edits reconcile against confirmed hardware baselines.
class DeviceMusicService {
  DeviceMusicService(this.client, this.connections, this.repository);
  final RadxaClient client;
  final ConnectionManager connections;
  final LocalMusicRepository repository;
  final _networkEventsController =
      StreamController<Map<String, Object?>>.broadcast();
  Stream<Map<String, Object?>> get networkEvents =>
      _networkEventsController.stream;
  final _libraryEvents = StreamController<void>.broadcast();
  Stream<void> get libraryEvents => _libraryEvents.stream;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  Stream<Map<String, Object?>> get playbackEvents => _events.stream;
  Timer? _timer;
  bool _polling = false, _closed = false, _recovering = false;
  StreamSubscription<Object?>? _networkEvents;
  int _session = -1;
  int? _historyRevision;
  Timer? _syncRetry;
  bool _eventFailed = false;
  DateTime _lastRecovery = DateTime.fromMillisecondsSinceEpoch(0);
  int _commands = 0;
  int _cacheGeneration = 0;
  Future<void>? _synchronizing;
  Future<String?> Function(
    Map<String, Object?> row,
    Map<String, Object?> hardware,
  )?
  synchronizeArtwork;
  String? syncError;
  Future<void> initialize() async {
    await repository.restoreSyncOwner();
    final saved = await connections.settings.read();
    if (saved != null &&
        (repository.syncOwner == null ||
            repository.syncOwner == saved.deviceId ||
            await repository.pendingCount() == 0)) {
      await repository.bindSyncOwner(saved.deviceId);
    }
    if (repository.syncOwner == null) {
      await repository.bindSyncOwner('_unassigned');
    }
    repository.onLocalChange = _scheduleSync;
  }

  void _scheduleSync() {
    if (_closed ||
        connections.snapshot.transport != TransportKind.wifi ||
        !(client.capabilities?.supports(DeviceOperation.syncApply) ?? false)) {
      return;
    }
    scheduleMicrotask(() async {
      try {
        await synchronize();
      } catch (_) {
        /* Pending edits remain durable. */
      }
    });
  }

  static Object? mergeEditable(Object? base, Object? local, Object? hardware) {
    if (deepEquals(local, base)) return hardware;
    if (deepEquals(hardware, base)) return local;
    if (local is! Map || hardware is! Map || base is! Map) return hardware;
    return {
      for (final key in hardware.keys)
        key:
            !deepEquals(local[key], base[key]) &&
                deepEquals(hardware[key], base[key])
            ? local[key]
            : hardware[key],
    };
  }

  static bool deepEquals(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && deepEquals(a[k], b[k]));
    }
    if (a is List && b is List) {
      return listEquals(a, b) ||
          a.length == b.length &&
              List.generate(
                a.length,
                (i) => i,
              ).every((i) => deepEquals(a[i], b[i]));
    }
    return a == b;
  }

  Map<String, Object?>? _entity(
    Map<String, Object?> snapshot,
    String kind,
    String id,
  ) {
    final table = kind == 'song' ? 'SONG' : 'PLAYLIST';
    final key = kind == 'song' ? 'song_id' : 'playlist_id';
    final row = (snapshot[table] as List)
        .cast<Map>()
        .where((r) => r[key] == id)
        .firstOrNull;
    if (row == null) return null;
    if (kind == 'song') {
      return {
        for (final k in ['title', 'artist_name', 'lyrics_text', 'artwork_path'])
          k: row[k],
      };
    }
    final entries =
        (snapshot['PLAYLIST_ENTRY'] as List)
            .cast<Map>()
            .where((r) => r['playlist_id'] == id)
            .map((r) => Map<String, Object?>.from(r))
            .toList()
          ..sort(
            (a, b) => (a['position'] as int).compareTo(b['position'] as int),
          );
    return {
      'name': row['name'],
      'description': row['description'],
      'entries': entries,
    };
  }

  Future<Map<String, Object?>> _librarySnapshot() async =>
      DeviceProtocol.object(await command(DeviceOperation.library));
  Future<void> _normalizeArtwork(
    Map<String, Object?> row,
    String local,
    String? confirmed,
  ) => repository.transaction((tx) async {
    // An upload changes the reference, not the user's image. Carry that
    // identity forward so a later queued replacement is not a false conflict.
    final queued = await tx.executor.query(
      'SYNC_OUTBOX',
      where: 'device_id=? AND kind=? AND entity_id=? AND sequence>=?',
      whereArgs: [row['device_id'], 'song', row['entity_id'], row['sequence']],
    );
    for (final pending in queued) {
      final changes = <String, Object?>{};
      for (final field in ['base', 'desired']) {
        final entity = jsonDecode(pending[field] as String);
        if (entity is Map && entity['artwork_path'] == local) {
          entity['artwork_path'] = confirmed;
          changes[field] = jsonEncode(entity);
        }
      }
      if (changes.isNotEmpty) {
        await tx.executor.update(
          'SYNC_OUTBOX',
          changes,
          where: 'operation_id=?',
          whereArgs: [pending['operation_id']],
        );
      }
    }
    await tx.executor.update(
      'SONG',
      {'artwork_path': confirmed},
      where: 'song_id=? AND artwork_path=?',
      whereArgs: [row['entity_id'], local],
    );
  }, track: false);
  Future<void> _acknowledge(Map<String, Object?> row, Object? entity) =>
      repository.transaction((tx) async {
        final where = 'device_id=? AND kind=? AND entity_id=?';
        final args = [row['device_id'], row['kind'], row['entity_id']];
        await tx.executor.delete('SYNC_BASE', where: where, whereArgs: args);
        await tx.executor.insert('SYNC_BASE', {
          'device_id': row['device_id'],
          'kind': row['kind'],
          'entity_id': row['entity_id'],
          'value': jsonEncode(entity),
        });
        await tx.executor.delete(
          'SYNC_OUTBOX',
          where: 'operation_id=?',
          whereArgs: [row['operation_id']],
        );
      }, track: false);
  Future<void> _syncLibrary() async {
    final owner = (await connections.settings.read())?.deviceId;
    if (owner == null) throw const DeviceFailure(DeviceFailureKind.untrusted);
    if (repository.syncOwner == null) await repository.bindSyncOwner(owner);
    if (repository.syncOwner == '_unassigned') {
      await repository.executor.update(
        'SYNC_OUTBOX',
        {'device_id': owner},
        where: 'device_id=?',
        whereArgs: ['_unassigned'],
      );
      await repository.bindSyncOwner(owner);
    }
    if (repository.syncOwner != owner && await repository.pendingCount() > 0) {
      throw const DeviceFailure(
        DeviceFailureKind.invalidInput,
        diagnostic: 'Pending changes belong to a different player.',
      );
    }
    await repository.bindSyncOwner(owner);
    final cacheGeneration = _cacheGeneration;
    var snapshot = await _librarySnapshot();
    final db = repository.executor;
    final pending = await db.query(
      'SYNC_OUTBOX',
      where: 'device_id=?',
      whereArgs: [owner],
      orderBy: 'sequence',
    );
    if (pending.isNotEmpty &&
        !(client.capabilities?.supports(DeviceOperation.syncApply) ?? false)) {
      throw const DeviceFailure(DeviceFailureKind.unsupported);
    }
    for (final original in pending) {
      var row = (await db.query(
        'SYNC_OUTBOX',
        where: 'operation_id=?',
        whereArgs: [original['operation_id']],
      )).single;
      final id = row['entity_id'] as String, kind = row['kind'] as String;
      final op = row['operation_id'] as String;
      for (var attempt = 0; attempt < 4; attempt++) {
        if (row['submitted'] != null || attempt > 0) {
          final receipt = DeviceProtocol.object(
            await command(DeviceOperation.syncReceipt, {'operation_id': op}),
          );
          if (receipt['found'] == true) {
            await _acknowledge(
              row,
              DeviceProtocol.object(receipt['result'])['entity'],
            );
            snapshot = await _librarySnapshot();
            break;
          }
        }
        if (kind == 'song' && row['artwork_submitted'] != null) {
          final artReceipt = DeviceProtocol.object(
            await command(DeviceOperation.syncReceipt, {
              'operation_id': '$op-artwork',
            }),
          );
          if (artReceipt['found'] == true) {
            final local = DeviceProtocol.object(
              jsonDecode(row['desired'] as String),
            )['artwork_path'];
            if (local is String) {
              final confirmed =
                  DeviceProtocol.object(
                        DeviceProtocol.object(artReceipt['result'])['song'],
                      )['artwork_path']
                      as String?;
              await _normalizeArtwork(row, local, confirmed);
              row = (await db.query(
                'SYNC_OUTBOX',
                where: 'operation_id=?',
                whereArgs: [op],
              )).single;
            }
          }
        }
        final h = _entity(snapshot, kind, id);
        final base = jsonDecode(row['base'] as String);
        var desired = jsonDecode(row['desired'] as String);
        final merged = mergeEditable(base, desired, h);
        if (deepEquals(merged, h)) {
          await _acknowledge(row, h);
          break;
        }
        var value = merged == null
            ? null
            : Map<String, Object?>.from(merged as Map);
        if (kind == 'song' &&
            value != null &&
            value['artwork_path'] != h?['artwork_path']) {
          if (synchronizeArtwork == null) {
            throw const DeviceFailure(DeviceFailureKind.unsupported);
          }
          final target = value['artwork_path'] as String?;
          final confirmed = await synchronizeArtwork!(row, {
            ...h!,
            'song_id': id,
            'target_artwork': value['artwork_path'],
          });
          if (target != null) {
            await _normalizeArtwork(row, target, confirmed);
            row = (await db.query(
              'SYNC_OUTBOX',
              where: 'operation_id=?',
              whereArgs: [op],
            )).single;
            desired = jsonDecode(row['desired'] as String);
          }
          snapshot = await _librarySnapshot();
          value = Map<String, Object?>.from(
            mergeEditable(base, desired, _entity(snapshot, kind, id)) as Map,
          );
          value['artwork_path'] = _entity(snapshot, kind, id)?['artwork_path'];
        }
        final expected = _entity(snapshot, kind, id);
        if (kind == 'playlist' && value != null) {
          final available = (snapshot['SONG'] as List)
              .cast<Map>()
              .map((s) => s['song_id'])
              .toSet();
          final entries = (value['entries'] as List)
              .cast<Map>()
              .where((e) => available.contains(e['song_id']))
              .toList();
          value['entries'] = [
            for (var i = 0; i < entries.length; i++)
              {...entries[i], 'position': i},
          ];
        }
        final payload = {
          'operation_id': op,
          'kind': kind,
          'entity_id': id,
          'expected': expected,
          'desired': value,
        };
        final submitted = row['submitted'];
        final request = attempt == 0 && submitted != null
            ? DeviceProtocol.object(jsonDecode(submitted as String))
            : payload;
        await db.update(
          'SYNC_OUTBOX',
          {'submitted': jsonEncode(request)},
          where: 'operation_id=?',
          whereArgs: [op],
        );
        final result = DeviceProtocol.object(
          await command(DeviceOperation.syncApply, request),
        );
        if (result['accepted'] == true) {
          await _acknowledge(row, result['entity']);
          snapshot = await _librarySnapshot();
          break;
        }
        if (result['conflict'] != true || attempt == 3) {
          throw const DeviceFailure(DeviceFailureKind.transient);
        }
        await db.update(
          'SYNC_OUTBOX',
          {'submitted': null},
          where: 'operation_id=?',
          whereArgs: [op],
        );
        snapshot = await _librarySnapshot();
      }
    }
    snapshot = await _librarySnapshot();
    if (cacheGeneration != _cacheGeneration) {
      snapshot = await _librarySnapshot();
    }
    if (_closed) return;
    await _installSnapshot(snapshot, owner);
  }

  Future<void> _installSnapshot(
    Map<String, Object?> snapshot,
    String owner,
  ) async {
    await repository.transaction((tx) async {
      // This transaction observes edits submitted while network requests ran.
      final remaining = await tx.executor.query(
        'SYNC_OUTBOX',
        where: 'device_id=?',
        whereArgs: [owner],
        orderBy: 'sequence',
      );
      final songs = (snapshot['SONG'] as List)
          .map((r) => Map<String, Object?>.from(r as Map))
          .toList();
      final playlists = (snapshot['PLAYLIST'] as List)
          .map((r) => Map<String, Object?>.from(r as Map))
          .toList();
      final entries = (snapshot['PLAYLIST_ENTRY'] as List)
          .map((r) => Map<String, Object?>.from(r as Map))
          .toList();
      for (final row in remaining) {
        final id = row['entity_id'];
        final desired = jsonDecode(row['desired'] as String);
        final base = jsonDecode(row['base'] as String);
        if (row['kind'] == 'song') {
          for (final song in songs.where((s) => s['song_id'] == id)) {
            if (desired is Map) {
              for (final key in desired.keys) {
                if (base is! Map || !deepEquals(base[key], desired[key])) {
                  song[key as String] = desired[key];
                }
              }
            }
          }
        } else {
          final existing = playlists
              .where((p) => p['playlist_id'] == id)
              .firstOrNull;
          if (desired == null) {
            playlists.removeWhere((p) => p['playlist_id'] == id);
            entries.removeWhere((e) => e['playlist_id'] == id);
          } else {
            final p =
                existing ??
                {
                  'playlist_id': id,
                  'created_at': DateTime.now().millisecondsSinceEpoch,
                  'updated_at': DateTime.now().millisecondsSinceEpoch,
                };
            for (final key in ['name', 'description']) {
              if (base is! Map || !deepEquals(base[key], desired[key])) {
                p[key] = desired[key];
              }
            }
            if (existing == null) playlists.add(p);
            if (base is! Map ||
                !deepEquals(base['entries'], desired['entries'])) {
              entries.removeWhere((e) => e['playlist_id'] == id);
              entries.addAll(
                (desired['entries'] as List).map(
                  (e) => Map<String, Object?>.from(e as Map),
                ),
              );
            }
          }
        }
      }
      await tx.executor.delete(
        'SYNC_BASE',
        where: 'device_id=? AND kind!=?',
        whereArgs: [owner, '_scope'],
      );
      for (final table in ['SONG', 'PLAYLIST']) {
        for (final raw in snapshot[table] as List) {
          final r = raw as Map;
          final kind = table == 'SONG' ? 'song' : 'playlist';
          final id = r[table == 'SONG' ? 'song_id' : 'playlist_id'] as String;
          await tx.executor.insert('SYNC_BASE', {
            'device_id': owner,
            'kind': kind,
            'entity_id': id,
            'value': jsonEncode(_entity(snapshot, kind, id)),
          });
        }
      }
      final songIds = songs.map((s) => s['song_id']).toSet();
      final playlistIds = playlists.map((p) => p['playlist_id']).toSet();
      for (final table in [
        'PLAYLIST_ENTRY',
        'LISTENING_HISTORY',
        'PLAYLIST',
        'SONG',
      ]) {
        await tx.executor.delete(table);
      }
      for (final row in songs) {
        await tx.executor.insert('SONG', row);
      }
      for (final row in playlists) {
        await tx.executor.insert('PLAYLIST', row);
      }
      for (final row in entries.where(
        (e) =>
            songIds.contains(e['song_id']) &&
            playlistIds.contains(e['playlist_id']),
      )) {
        await tx.executor.insert('PLAYLIST_ENTRY', row);
      }
      for (final row in snapshot['LISTENING_HISTORY'] as List) {
        await tx.executor.insert(
          'LISTENING_HISTORY',
          Map<String, Object?>.from(row as Map),
        );
      }
    }, track: false);
  }

  Future<void> _recover() async {
    if (connections.snapshot.phase == ConnectionPhase.connecting ||
        connections.snapshot.phase == ConnectionPhase.reconnecting ||
        !connections.automaticReconnectAllowed ||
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
    if (_session != connections.sessionGeneration) _historyRevision = null;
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
            if (value['network'] is Map) {
              _networkEventsController.add(
                DeviceProtocol.object(value['network']),
              );
            }
            final revision = value['history_revision'] as int?;
            if (revision != null && revision != _historyRevision) {
              final before = _historyRevision;
              _historyRevision = revision;
              if (before != null) _scheduleSync();
            }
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
    _scheduleSync();
  }

  Future<void> synchronize() {
    if (_synchronizing != null) return _synchronizing!;
    final task = () async {
      if (connections.snapshot.transport != TransportKind.wifi) {
        throw const DeviceFailure(DeviceFailureKind.unsupported);
      }
      try {
        await _syncLibrary();
        syncError = null;
        if (!_closed) _libraryEvents.add(null);
      } catch (e) {
        syncError = e is DeviceFailure && e.diagnostic != null
            ? e.diagnostic
            : e is DeviceFailure && e.kind == DeviceFailureKind.unsupported
            ? 'Player software needs an update before local changes can synchronize.'
            : 'Synchronization is unavailable. Local data and pending changes are preserved.';
        if (!_closed) _libraryEvents.add(null);
        rethrow;
      }
    }();
    _synchronizing = task;
    return task.whenComplete(() {
      _synchronizing = null;
      _syncRetry?.cancel();
      if (!_closed) {
        _syncRetry = Timer(const Duration(seconds: 5), () async {
          if (!_closed &&
              connections.automaticReconnectAllowed &&
              await repository.pendingCount() > 0) {
            _scheduleSync();
          }
        });
      }
    });
  }

  Future<void> mutate(DeviceOperation op, Map<String, Object?> payload) {
    final task = _writes.then((_) async {
      if (connections.snapshot.transport != TransportKind.wifi) {
        throw const DeviceFailure(DeviceFailureKind.unsupported);
      }
      try {
        await _synchronizing;
      } catch (_) {
        /* Preserve pending edits; this explicit operation still needs hardware confirmation. */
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

  Future<void> applyConfirmedSong(Song song) async {
    if (_closed) return;
    ++_cacheGeneration;
    await repository.transaction((tx) async {
      if (await tx.songs.find(song.songId) == null) {
        await tx.songs.insert(song);
      } else {
        await tx.songs.update(song);
      }
    }, track: false);
    if (!_closed) _libraryEvents.add(null);
  }

  Future<void> close() async {
    _closed = true;
    repository.onLocalChange = null;
    connections.removeListener(_connectionChanged);
    _timer?.cancel();
    _syncRetry?.cancel();
    await _writes;
    try {
      await _synchronizing;
    } catch (_) {}
    await _networkEvents?.cancel();
    await _events.close();
    await _networkEventsController.close();
    await _libraryEvents.close();
  }
}
