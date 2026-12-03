import 'dart:async';

import '../services/device/device_music_service.dart';
import '../services/device/device_protocol.dart';
import '../services/device/device_contracts.dart';
import '../models/device_models.dart';

import '../models/music_models.dart';
import '../services/audio/audio_service.dart';
import '../services/database/local_music_repository.dart';
import 'controller_state.dart';

enum PlaybackCapability { unavailable, local, remote }

class QueueOccurrence {
  const QueueOccurrence(this.id, {this.manual = false});
  final String id;
  final bool manual;
}

class QueueEditFailure extends ControllerFailure {
  const QueueEditFailure(String message)
    : super(ControllerFailureKind.invalidInput, message);
}

class PlaybackFailure extends ControllerFailure {
  PlaybackFailure(this.audioFailure)
    : super(switch (audioFailure.audioKind) {
        AudioFailureKind.missingSource => ControllerFailureKind.notFound,
        AudioFailureKind.unsupportedSource ||
        AudioFailureKind.invalidPosition ||
        AudioFailureKind.invalidCatalog => ControllerFailureKind.invalidInput,
        AudioFailureKind.disposed => ControllerFailureKind.disposed,
        _ => ControllerFailureKind.unavailable,
      }, audioFailure.message);
  final AudioFailure audioFailure;
}

class PlaybackData {
  PlaybackData({
    Iterable<Song> queue = const [],
    this.queueIndex,
    this.audio = const AudioSnapshot(),
    this.playIntent = false,
    this.capability = PlaybackCapability.unavailable,
    Iterable<QueueOccurrence> occurrences = const [],
    this.revision = 0,
    this.queueTruncated = false,
    this.queueReadOnly = false,
  }) : queue = List.unmodifiable(queue),
       occurrences = List.unmodifiable(occurrences);
  final List<Song> queue;
  final List<QueueOccurrence> occurrences;
  final int revision;
  final bool queueTruncated, queueReadOnly;
  final int? queueIndex;
  Song? get selectedSong => queueIndex == null ? null : queue[queueIndex!];
  final AudioSnapshot audio;
  final bool playIntent;
  final PlaybackCapability capability;
  bool get isPlaying => audio.isPlaying;
  bool get isPaused => audio.isPaused;
  Duration get position => audio.position;
  Duration? get duration => audio.duration;
  AudioFailure? get audioError => audio.error;
}

class PlaybackController extends MusicController<PlaybackData> {
  PlaybackController(
    this.repository, {
    AudioService? audio,
    this.remote,
    this.continuousPlayback = false,
  }) : _audio = audio,
       super(
         PlaybackData(
           capability: audio == null
               ? PlaybackCapability.unavailable
               : PlaybackCapability.local,
         ),
       ) {
    _subscription = audio?.events.listen(_onAudio);
    if (remote != null) {
      _remoteSubscription = remote!.playbackEvents.listen(
        (value) async {
          try {
            await _acceptRemote(value);
          } catch (_) {
            /* Malformed updates do not replace the last confirmed state. */
          }
        },
        onError: (Object error) {
          if (!_audioDisposed) {
            publishEventData(
              _prepared,
              failure: const ControllerFailure(
                ControllerFailureKind.unavailable,
                'Device playback state unavailable; reconnect to refresh.',
              ),
            );
          }
        },
      );
      remote!.start();
    }
  }
  final LocalMusicRepository repository;
  final DeviceMusicService? remote;
  StreamSubscription<Map<String, Object?>>? _remoteSubscription;
  int _remoteEpoch = 0, _remoteSession = -1, _remoteSequence = -1;
  int _remoteCommands = 0;
  bool _remoteNeedsRefresh = false;

  Future<void> _acceptRemote(Map<String, Object?> value) async {
    final session = remote!.connections.sessionGeneration;
    if (value['_session_generation'] != null &&
        value['_session_generation'] != session) {
      return;
    }
    if (_remoteSession != session) {
      _remoteSession = session;
      _remoteSequence = -1;
    }
    final sequence = value['state_sequence'] as int?;
    if (sequence != null && sequence <= _remoteSequence) return;
    if (sequence != null) _remoteSequence = sequence;
    final epoch = ++_remoteEpoch;
    final data = await _remoteData(value);
    if (_audioDisposed ||
        epoch != _remoteEpoch ||
        session != remote!.connections.sessionGeneration) {
      return;
    }
    _prepared = data;
    if (_remoteCommands == 0 && !_remoteNeedsRefresh) {
      changeData(data);
    } else {
      publishEventData(data);
    }
  }

  Future<PlaybackData> _remoteData(Map<String, Object?> value) async {
    final queue = (value['queue'] as List)
        .map((v) => DeviceProtocol.object(v))
        .toList();
    final songs = await Future.wait(
      queue.map((v) async {
        final id = v['song_id'] as String;
        final cached = await repository.songs.find(id);
        if (cached != null) return cached;
        final current = value['current_song'];
        if (current is Map<String, Object?> && current['song_id'] == id) {
          return Song.fromMap(current);
        }
        return _song(id);
      }),
    );
    final index = value['queue_index'] as int?;
    final occurrenceIds = queue.map((v) => v['occurrence_id']).toList();
    if (occurrenceIds.any((id) => id is! String || id.isEmpty) ||
        occurrenceIds.toSet().length != queue.length) {
      DeviceProtocol.fail();
    }
    if (index != null && (index < 0 || index >= songs.length)) {
      DeviceProtocol.fail();
    }
    final phase = value['phase'] as String;
    return PlaybackData(
      queue: songs,
      queueIndex: index,
      occurrences: queue.map(
        (v) => QueueOccurrence(
          v['occurrence_id'] as String,
          manual: v['manual'] == true,
        ),
      ),
      revision: value['queue_revision'] as int,
      capability: PlaybackCapability.remote,
      queueTruncated: value['queue_truncated'] == true,
      queueReadOnly: value['queue_read_only'] == true,
      playIntent: phase == 'playing',
      audio: AudioSnapshot(
        songId: value['song_id'] as String?,
        phase: switch (phase) {
          'playing' || 'paused' || 'ready' => AudioPhase.ready,
          'loading' => AudioPhase.loading,
          'buffering' => AudioPhase.buffering,
          'completed' => AudioPhase.completed,
          'error' => AudioPhase.error,
          _ => AudioPhase.idle,
        },
        playing: phase == 'playing',
        position: Duration(milliseconds: (value['position_ms'] as int?) ?? 0),
        duration: value['duration_ms'] == null
            ? null
            : Duration(milliseconds: value['duration_ms'] as int),
        error: phase == 'error'
            ? const AudioFailure(
                AudioFailureKind.playback,
                'Device playback failed.',
              )
            : null,
      ),
    );
  }

  Future<void> _remoteAction(
    DeviceOperation op, [
    Map<String, Object?> payload = const {},
  ]) => execute(() async {
    ++_remoteCommands;
    try {
      if (_remoteNeedsRefresh) {
        await refreshRemote();
      }
      try {
        final session = remote!.connections.sessionGeneration;
        final result = await remote!.command(op, payload);
        if (session != remote!.connections.sessionGeneration) {
          throw const DeviceFailure(DeviceFailureKind.cancelled);
        }
        if (result is Map<String, Object?> && result['queue'] is List) {
          await _acceptRemote(result);
        } else {
          await _acceptRemote(await remote!.playback());
        }
      } catch (_) {
        _remoteNeedsRefresh = true;
        try {
          await refreshRemote();
        } catch (_) {
          // Do not replay uncertain writes. A later command must refresh first.
        }
        rethrow;
      }
      return ControllerResult(_prepared, null);
    } finally {
      --_remoteCommands;
    }
  }, mutation: true);
  Future<void> refreshRemote() async {
    if (remote == null) return;
    final session = remote!.connections.sessionGeneration;
    final value = await remote!.playback();
    if (session != remote!.connections.sessionGeneration) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    await _acceptRemote(value);
    if (session != remote!.connections.sessionGeneration) {
      throw const DeviceFailure(DeviceFailureKind.cancelled);
    }
    _remoteNeedsRefresh = false;
    if (!_audioDisposed && _remoteCommands == 0) changeData(_prepared);
  }

  final AudioService? _audio;
  final bool continuousPlayback;
  StreamSubscription<AudioSnapshot>? _subscription;
  bool _audioDisposed = false, _intent = false;
  int _sourceEpoch = 0;
  int? _completedEpoch;
  List<String> _desiredIds = [];
  int? _desiredIndex;
  List<QueueOccurrence> _occurrences = [];
  int _revision = 0;
  PlaybackData _prepared = PlaybackData();
  Future<void>? _shutdown;

  @override
  ControllerFailure mapFailure(Object error) {
    if (error is AudioFailure) return PlaybackFailure(error);
    if (error is DeviceFailure) {
      return ControllerFailure(
        error.kind == DeviceFailureKind.invalidInput
            ? ControllerFailureKind.invalidInput
            : ControllerFailureKind.unavailable,
        error is DeviceCommandFailure && error.outcomeUnknown
            ? 'The device may have applied this action. Refresh the queue before trying again.'
            : error.kind == DeviceFailureKind.invalidInput
            ? 'Queue changed or the song is unavailable. Review the refreshed queue and try again.'
            : 'Device playback is unavailable. Reconnect to refresh the queue.',
      );
    }
    return super.mapFailure(error);
  }

  @override
  PlaybackData prepareData(PlaybackData data) => remote != null
      ? _prepared
      : _audio == null
      ? data
      : _withAudio(data);
  @override
  ControllerFailure? failureForData(PlaybackData data) =>
      data.audioError == null ? null : PlaybackFailure(data.audioError!);
  @override
  PlaybackData prepareErrorData(PlaybackData data, ControllerFailure failure) {
    if (_audio == null) return data;
    if (failure.kind != ControllerFailureKind.invalidInput) _intent = false;
    return _withAudio(data);
  }

  PlaybackData _withAudio(PlaybackData data) {
    final actual = _audio!.current;
    return PlaybackData(
      queue: data.queue,
      queueIndex: data.queueIndex,
      occurrences: data.occurrences,
      revision: data.revision,
      playIntent: _intent,
      capability: PlaybackCapability.local,
      audio:
          actual.session == _sourceEpoch &&
              actual.songId == data.selectedSong?.songId
          ? actual
          : AudioSnapshot(
              session: _sourceEpoch,
              songId: data.selectedSong?.songId,
            ),
    );
  }

  void _onAudio(AudioSnapshot event) {
    if (_audioDisposed || event.session != _sourceEpoch) return;
    final selected = _prepared.selectedSong;
    if (event.songId != selected?.songId) return;
    if (event.error != null) _intent = false;
    publishEventData(
      _withAudio(_prepared),
      failure: event.error == null ? null : PlaybackFailure(event.error!),
    );
    if (event.phase != AudioPhase.completed ||
        !_intent ||
        selected == null ||
        _completedEpoch == event.session) {
      return;
    }
    _completedEpoch = event.session;
    final epoch = event.session;
    scheduleMicrotask(() async {
      if (_audioDisposed || epoch != _sourceEpoch || !_intent) return;
      try {
        if (!continuousPlayback && _desiredIndex == _desiredIds.length - 1) {
          _intent = false;
          publishEventData(_withAudio(_prepared));
        } else {
          await next();
        }
      } catch (_) {
        // execute() already publishes the typed failure. Never skip repeatedly.
        if (epoch == _sourceEpoch) _intent = false;
      }
    });
  }

  int _activate() {
    final epoch = ++_sourceEpoch;
    _completedEpoch = null;
    _audio!.activate(
      epoch,
      songId: _desiredIndex == null ? null : _desiredIds[_desiredIndex!],
    );
    return epoch;
  }

  void _checkEpoch(int epoch) {
    ensureActive();
    if (epoch != _sourceEpoch) {
      throw const AudioFailure(
        AudioFailureKind.cancelled,
        'Track selection was superseded',
      );
    }
  }

  Future<PlaybackData> _readDesired(List<String> ids, int? index) async =>
      PlaybackData(
        queue: await Future.wait(ids.map(_song)),
        queueIndex: index,
        capability: PlaybackCapability.local,
        occurrences: List.of(_occurrences),
        revision: _revision,
      );

  Future<Song?> _selectAudio(
    List<String> ids,
    int? index, {
    required bool resetIntent,
  }) {
    ensureActive();
    if (index != null && (index < 0 || index >= ids.length)) {
      return execute(
        () async => throw const ControllerFailure(
          ControllerFailureKind.invalidInput,
          'Invalid queue position',
        ),
      );
    }
    _desiredIds = List.of(ids);
    _desiredIndex = index;
    if (resetIntent) _intent = false;
    final epoch = _activate();
    return execute(() async {
      _checkEpoch(epoch);
      await _audio!.stop(epoch);
      _checkEpoch(epoch);
      final data = await _readDesired(ids, index);
      _checkEpoch(epoch);
      _prepared = data;
      final song = data.selectedSong;
      if (song != null) {
        await _audio.load(song, epoch);
        _checkEpoch(epoch);
        if (_intent) await _audio.play(epoch);
      }
      return ControllerResult(_withAudio(data), song);
    }, mutation: true);
  }

  @override
  bool isEmpty(PlaybackData data) => data.queue.isEmpty;

  Future<Song> _song(String id) async {
    requireIdentifier(id);
    final song = await repository.songs.find(id);
    if (song == null) throw MusicRecordNotFound('song', id);
    return song;
  }

  Future<void> setQueue(List<String> songIds, {int initialIndex = 0}) {
    if (remote?.connections.snapshot.transport == TransportKind.ble) {
      if (songIds.isEmpty) return _remoteAction(DeviceOperation.stop);
      if (initialIndex < 0 || initialIndex >= songIds.length) {
        return _unavailable();
      }
      return _remoteAction(DeviceOperation.play, {
        'song_id': songIds[initialIndex],
      });
    }
    if (remote != null) {
      return _remoteAction(DeviceOperation.setQueue, {
        'song_ids': songIds,
        'index': initialIndex,
        'play': false,
      });
    }
    if (initialIndex < 0 ||
        (songIds.isEmpty
            ? initialIndex != 0
            : initialIndex >= songIds.length)) {
      return execute<void>(
        () async => throw const QueueEditFailure('Invalid queue position'),
      );
    }
    if (initialIndex >= 0 &&
        (songIds.isEmpty ? initialIndex == 0 : initialIndex < songIds.length)) {
      _occurrences = [
        for (final _ in songIds) QueueOccurrence(newMusicIdentifier()),
      ];
      ++_revision;
    }
    if (_audio != null) {
      if (initialIndex < 0 ||
          (songIds.isEmpty
              ? initialIndex != 0
              : initialIndex >= songIds.length)) {
        return execute<void>(
          () async => throw const ControllerFailure(
            ControllerFailureKind.invalidInput,
            'Invalid queue position',
          ),
        );
      }
      return _selectAudio(
        List.of(songIds),
        songIds.isEmpty ? null : initialIndex,
        resetIntent: true,
      ).then<void>((_) {});
    }
    final ids = List<String>.of(songIds);
    _desiredIds = ids;
    _desiredIndex = ids.isEmpty ? null : initialIndex;
    ++_sourceEpoch;
    final epoch = _sourceEpoch;
    final revision = _revision;
    final occurrences = List.of(_occurrences);
    return execute(() async {
      if (initialIndex < 0 ||
          (ids.isEmpty ? initialIndex != 0 : initialIndex >= ids.length)) {
        throw const ControllerFailure(
          ControllerFailureKind.invalidInput,
          'Invalid queue position',
        );
      }
      final songs = await Future.wait(ids.map(_song));
      final data = PlaybackData(
        queue: songs,
        queueIndex: songs.isEmpty ? null : initialIndex,
        occurrences: occurrences,
        revision: revision,
      );
      if (!_audioDisposed && epoch == _sourceEpoch) _prepared = data;
      return ControllerResult(data, null);
    });
  }

  Future<void> selectSong(String songId) => setQueue([songId]);
  Future<void> clearQueue() {
    if (remote != null) {
      return _remoteAction(DeviceOperation.setQueue, {
        'song_ids': <String>[],
        'index': 0,
        'play': false,
      });
    }
    ensureActive();
    _occurrences = [];
    ++_revision;
    _desiredIds = [];
    _desiredIndex = null;
    if (_audio == null) {
      ++_sourceEpoch;
      _prepared = PlaybackData();
      changeData(_prepared);
      return Future.value();
    }
    _intent = false;
    _desiredIds = [];
    _desiredIndex = null;
    final epoch = _activate();
    _prepared = PlaybackData(capability: PlaybackCapability.local);
    changeData(_withAudio(_prepared));
    return _audio.stop(epoch).catchError((Object error) {
      if (!_audioDisposed && epoch == _sourceEpoch) {
        publishEventData(_withAudio(_prepared), failure: mapFailure(error));
      }
      throw mapFailure(error);
    });
  }

  Future<Song> selectAt(int index) {
    if (remote != null) {
      return _remoteAction(DeviceOperation.selectQueue, {
        'index': index,
        'play': state.data.isPlaying,
      }).then((_) => state.data.selectedSong!);
    }
    if (_audio != null) {
      return _selectAudio(
        List.of(_desiredIds),
        index,
        resetIntent: false,
      ).then((song) => song!);
    }
    final before = state.data;
    final epoch = ++_sourceEpoch;
    return execute(() async {
      if (index < 0 || index >= before.queue.length) {
        throw const ControllerFailure(
          ControllerFailureKind.invalidInput,
          'Invalid queue position',
        );
      }
      final selected = await _song(before.queue[index].songId);
      if (!_audioDisposed && epoch == _sourceEpoch) _desiredIndex = index;
      final songs = before.queue.toList()..[index] = selected;
      final data = PlaybackData(
        queue: songs,
        queueIndex: index,
        occurrences: before.occurrences,
        revision: before.revision,
      );
      if (!_audioDisposed && epoch == _sourceEpoch) _prepared = data;
      return ControllerResult(data, selected);
    });
  }

  /// Queue taps start a specific upcoming occurrence, including while paused.
  Future<void> selectOccurrence(String id, {required int revision}) {
    if (remote != null) {
      return _remoteAction(DeviceOperation.selectQueue, {
        'occurrence_id': id,
        'revision': revision,
        'play': true,
      });
    }
    final index = _occurrences.indexWhere((entry) => entry.id == id);
    if (revision != _revision || index <= (_desiredIndex ?? -1)) {
      return execute(
        () async => throw const QueueEditFailure(
          'Queue changed; select an upcoming song from the refreshed queue',
        ),
      );
    }
    if (_audio == null) return selectAt(index).then<void>((_) {});
    _intent = true;
    return _selectAudio(
      List.of(_desiredIds),
      index,
      resetIntent: false,
    ).then<void>((_) {});
  }

  Future<Song?> next() => _move(1);
  Future<Song?> previous() => _move(-1);
  Future<Song?> _move(int direction) {
    if (remote != null) {
      return _remoteAction(
        direction > 0 ? DeviceOperation.next : DeviceOperation.previous,
      ).then((_) => state.data.selectedSong);
    }
    ensureActive();
    if (_audio != null) {
      if (_desiredIds.isEmpty) return _selectAudio([], null, resetIntent: true);
      return _selectAudio(
        List.of(_desiredIds),
        (_desiredIndex! + direction) % _desiredIds.length,
        resetIntent: false,
      );
    }
    final before = state.data;
    if (before.queue.isEmpty) {
      return execute(() async => ControllerResult(PlaybackData(), null));
    }
    return selectAt((before.queueIndex! + direction) % before.queue.length);
  }

  Future<void> play() {
    if (remote != null) return _remoteAction(DeviceOperation.play);
    if (_audio == null) return _unavailable();
    ensureActive();
    _intent = true;
    return execute(() async {
      if (_desiredIndex == null) {
        _intent = false;
        throw const ControllerFailure(
          ControllerFailureKind.invalidInput,
          'Select a song before playing',
        );
      }
      if (!_intent) return ControllerResult(_withAudio(_prepared), null);
      var epoch = _sourceEpoch;
      final actual = _audio.current;
      if (actual.phase == AudioPhase.completed ||
          actual.phase == AudioPhase.error) {
        epoch = _activate();
      }
      final data = await _readDesired(List.of(_desiredIds), _desiredIndex);
      _checkEpoch(epoch);
      _prepared = data;
      if (_audio.current.phase == AudioPhase.idle ||
          _audio.current.phase == AudioPhase.error ||
          _audio.current.songId != data.selectedSong!.songId) {
        await _audio.load(data.selectedSong!, epoch);
      }
      _checkEpoch(epoch);
      if (_intent && !_audio.current.playing) await _audio.play(epoch);
      return ControllerResult(_withAudio(data), null);
    }, mutation: true);
  }

  Future<void> resume() => play();
  Future<void> pause() {
    if (remote != null) return _remoteAction(DeviceOperation.pause);
    if (_audio == null) return _unavailable();
    ensureActive();
    _intent = false;
    return execute(() async {
      await _audio.pause(_sourceEpoch);
      return ControllerResult(_withAudio(_prepared), null);
    }, mutation: true);
  }

  Future<void> stop() {
    if (remote != null) return _remoteAction(DeviceOperation.stop);
    if (_audio == null) return _unavailable();
    ensureActive();
    _intent = false;
    final epoch = _activate();
    return execute(() async {
      await _audio.stop(epoch);
      _checkEpoch(epoch);
      final data = await _readDesired(List.of(_desiredIds), _desiredIndex);
      _checkEpoch(epoch);
      _prepared = data;
      return ControllerResult(_withAudio(data), null);
    }, mutation: true);
  }

  Future<void> seek(Duration position) {
    if (remote != null) {
      return _remoteAction(DeviceOperation.seek, {
        'position_ms': position.inMilliseconds,
      });
    }
    if (_audio == null) return _unavailable();
    return execute(() async {
      await _audio.seek(position, _sourceEpoch);
      return ControllerResult(_withAudio(_prepared), null);
    }, mutation: true);
  }

  Future<void> setVolume(double level) {
    if (remote != null) {
      return _remoteAction(DeviceOperation.setVolume, {'volume': level});
    }
    if (_audio == null) return _unavailable();
    return execute(() async {
      await _audio.setVolume(level, _sourceEpoch);
      return ControllerResult(_withAudio(_prepared), null);
    }, mutation: true);
  }

  Future<void> _unavailable() => execute<void>(() async {
    throw const ControllerFailure(
      ControllerFailureKind.unavailable,
      'No audio service was injected',
    );
  });

  /// Play Next inserts after current; Add to Queue appends to the full queue.
  Future<void> playNext(String songId) => _insert(songId, next: true);
  Future<void> addToQueue(String songId) => _insert(songId, next: false);
  Future<void> _insert(String songId, {required bool next}) {
    if (remote != null) {
      return _remoteAction(DeviceOperation.queueInsert, {
        'song_id': songId,
        'next': next,
      });
    }
    ensureActive();
    if (_desiredIds.isEmpty) return setQueue([songId]);
    final epoch = _sourceEpoch;
    return execute(() async {
      Song song;
      try {
        song = await _song(songId);
      } catch (_) {
        throw const QueueEditFailure('Song is no longer available');
      }
      ensureActive();
      if (epoch != _sourceEpoch) {
        throw const QueueEditFailure('Queue selection was superseded');
      }
      final index = next ? _desiredIndex! + 1 : _desiredIds.length;
      final data = _prepared;
      if (data.queue.length != _desiredIds.length ||
          data.queueIndex != _desiredIndex) {
        throw const QueueEditFailure(
          'Select an available source queue before editing',
        );
      }
      final songs = data.queue.toList()..insert(index, song);
      _desiredIds.insert(index, songId);
      _occurrences.insert(
        index,
        QueueOccurrence(newMusicIdentifier(), manual: true),
      );
      _commitQueue(songs);
      return ControllerResult(_queueData(), null);
    }, mutation: true);
  }

  Future<void> removeUpcoming(String occurrenceId) =>
      _editUpcoming(occurrenceId, null, null);
  Future<void> reorderUpcoming(
    String occurrenceId,
    int finalIndex, {
    required int revision,
  }) => _editUpcoming(occurrenceId, finalIndex, revision);

  Future<void> _editUpcoming(String id, int? target, int? revision) {
    if (remote != null) {
      return _remoteAction(
        target == null
            ? DeviceOperation.queueRemove
            : DeviceOperation.queueMove,
        {
          'occurrence_id': id,
          'revision': revision ?? state.data.revision,
          'index': ?target,
        },
      );
    }
    ensureActive();
    final epoch = _sourceEpoch;
    return execute(() async {
      if (epoch != _sourceEpoch ||
          (revision != null && revision != _revision)) {
        throw const QueueEditFailure('Queue changed; try again');
      }
      final index = _occurrences.indexWhere((entry) => entry.id == id);
      if (_desiredIndex == null ||
          index <= _desiredIndex! ||
          (target != null &&
              (target <= _desiredIndex! || target >= _occurrences.length))) {
        throw const QueueEditFailure('Only upcoming occurrences can be edited');
      }
      if (_prepared.queue.length != _desiredIds.length ||
          _prepared.queueIndex != _desiredIndex) {
        throw const QueueEditFailure(
          'Select an available source queue before editing',
        );
      }
      final songs = _prepared.queue.toList();
      final song = songs.removeAt(index);
      final songId = _desiredIds.removeAt(index);
      final occurrence = _occurrences.removeAt(index);
      if (target != null) {
        songs.insert(target, song);
        _desiredIds.insert(target, songId);
        _occurrences.insert(target, occurrence);
      }
      _commitQueue(songs);
      return ControllerResult(_queueData(), null);
    }, mutation: true);
  }

  void _commitQueue(List<Song> songs) {
    ++_revision;
    _prepared = PlaybackData(
      queue: songs,
      queueIndex: _desiredIndex,
      occurrences: List.of(_occurrences),
      revision: _revision,
      capability: _audio == null
          ? PlaybackCapability.unavailable
          : PlaybackCapability.local,
    );
  }

  PlaybackData _queueData() =>
      _audio == null ? _prepared : _withAudio(_prepared);

  /// Refresh labels without loading, stopping, or replacing an audio source.
  void refreshMetadata(List<Song> songs) {
    ensureActive();
    final latest = {for (final song in songs) song.songId: song};
    final data = _prepared;
    _prepared = PlaybackData(
      queue: data.queue.map((s) => latest[s.songId] ?? s),
      queueIndex: data.queueIndex,
      occurrences: data.occurrences,
      revision: data.revision,
      capability: data.capability,
      queueReadOnly: data.queueReadOnly,
      queueTruncated: data.queueTruncated,
      audio: data.audio,
      playIntent: data.playIntent,
    );
    publishEventData(_audio == null ? _prepared : _withAudio(_prepared));
  }

  @override
  void dispose() {
    if (_audioDisposed) return;
    _audioDisposed = true;
    ++_sourceEpoch;
    _intent = false;
    _shutdown = () async {
      await _remoteSubscription?.cancel();
      await _subscription?.cancel();
      await _audio?.dispose();
    }();
    unawaited(_shutdown!.catchError((Object _) {}));
    super.dispose();
  }

  Future<void> close() async {
    dispose();
    await _shutdown;
  }
}
