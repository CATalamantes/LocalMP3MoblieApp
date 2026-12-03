import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../models/device_models.dart';
import '../../models/music_models.dart';
import '../device/device_contracts.dart';
import '../device/device_music_service.dart';
import '../device/device_protocol.dart';
import 'artwork_service.dart';

class DeviceArtworkReceipt {
  const DeviceArtworkReceipt(this.song, this.warnings);
  final Song song;
  final List<String> warnings;
}

/// Transfers bytes only over the existing authenticated command transport.
class DeviceArtworkService {
  DeviceArtworkService(this.remote, this.artwork) {
    artwork.remoteReader = download;
    remote.connections.addListener(_connectionChanged);
  }
  final DeviceMusicService remote;
  final ArtworkService artwork;
  bool _closed = false;
  int _session = -1;
  Future<void> _downloads = Future.value();
  static const chunkSize = 64 * 1024, maxSize = 5 * 1024 * 1024;
  void _connectionChanged() {
    if (_closed) return;
    final session = remote.connections.sessionGeneration;
    if (_session != session &&
        remote.connections.snapshot.transport == TransportKind.wifi) {
      _session = session;
      artwork.refreshReaders();
    }
  }

  void _available() {
    if (_closed ||
        remote.connections.snapshot.transport != TransportKind.wifi) {
      throw const ArtworkFailure(
        'Connect to the player over Wi-Fi to change or download artwork.',
      );
    }
  }

  Future<Map<String, Object?>> _command(
    DeviceOperation op,
    Map<String, Object?> p,
  ) async {
    _available();
    return DeviceProtocol.object(await remote.command(op, p));
  }

  Song _song(Map<String, Object?> result, String id) {
    if (result['accepted'] != true) DeviceProtocol.fail();
    final song = Song.fromMap(DeviceProtocol.object(result['song']));
    if (song.songId != id || song.filePath != 'device:///$id') {
      DeviceProtocol.fail();
    }
    return song;
  }

  Future<DeviceArtworkReceipt> save(
    Song before,
    ArtworkDraft? draft, {
    required bool remove,
    bool applyToCache = true,
    String? operationId,
    Future<void> Function(Map<String, Object?> request)? beforeCommit,
  }) async {
    String? upload, reference;
    final session = remote.connections.sessionGeneration;
    var committing = false;
    Song confirmed;
    final warnings = <String>[];
    try {
      _available();
      if (draft != null) {
        await artwork.validate(draft);
        final bytes = draft.bytes;
        final begin = await _command(DeviceOperation.artworkBegin, {
          'song_id': before.songId,
          'size': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
          'expected_artwork_path': before.artworkPath,
        });
        upload = begin['upload_id'] as String;
        reference = begin['artwork_path'] as String;
        if (ArtworkService.managedId(reference) != upload) {
          DeviceProtocol.fail();
        }
        for (var offset = 0; offset < bytes.length; offset += chunkSize) {
          if (session != remote.connections.sessionGeneration) {
            throw const DeviceFailure(DeviceFailureKind.cancelled);
          }
          final end = (offset + chunkSize).clamp(0, bytes.length);
          final result = await _command(DeviceOperation.artworkChunk, {
            'upload_id': upload,
            'offset': offset,
            'data_base64': base64Encode(bytes.sublist(offset, end)),
          });
          if (result['accepted'] != true || result['offset'] != end) {
            DeviceProtocol.fail();
          }
        }
        final commitRequest = {
          'upload_id': upload,
          'operation_id': ?operationId,
        };
        await beforeCommit?.call(commitRequest);
        committing = true;
        confirmed = _song(
          await _command(DeviceOperation.artworkCommit, commitRequest),
          before.songId,
        );
        if (confirmed.artworkPath != reference) DeviceProtocol.fail();
      } else if (remove) {
        final removeRequest = {
          'song_id': before.songId,
          'expected_artwork_path': before.artworkPath,
          'operation_id': ?operationId,
        };
        await beforeCommit?.call(removeRequest);
        committing = true;
        confirmed = _song(
          await _command(DeviceOperation.artworkRemove, removeRequest),
          before.songId,
        );
        if (confirmed.artworkPath != null) DeviceProtocol.fail();
      } else {
        throw const ArtworkFailure(
          'Choose an image or remove the current artwork.',
        );
      }
    } catch (error) {
      // Reconcile a possibly committed write. Never replay a commit or removal.
      Song? recovered;
      if (committing && applyToCache) {
        try {
          await remote.synchronize();
          final actual = await remote.repository.songs.find(before.songId);
          if (actual != null && actual.artworkPath == reference) {
            recovered = actual;
          }
        } catch (_) {
          /* Preserve the draft and report the uncertain outcome. */
        }
      }
      if (recovered == null) {
        if (upload != null && session == remote.connections.sessionGeneration) {
          try {
            await _command(DeviceOperation.artworkAbort, {'upload_id': upload});
          } catch (_) {}
        }
        if (error is ArtworkFailure) rethrow;
        throw ArtworkFailure(
          error is DeviceFailure && error.kind == DeviceFailureKind.unsupported
              ? 'Player artwork is unavailable. Check the artwork backend update, writable storage and PNG/JPEG decoders.'
              : committing
              ? 'Artwork could not be confirmed. Reconnect and refresh before retrying; your draft is preserved.'
              : 'Artwork transfer failed. Existing artwork is unchanged; your draft is preserved.',
        );
      }
      confirmed = recovered;
    }
    // A confirmed remote commit remains successful if optional local caching fails.
    if (draft != null && confirmed.artworkPath != null) {
      try {
        await artwork.cache(confirmed.artworkPath!, draft.bytes);
      } catch (_) {
        warnings.add(
          'Artwork saved on the player. Local image caching failed; reconnect to download it.',
        );
      }
    }
    try {
      if (applyToCache) await remote.applyConfirmedSong(confirmed);
    } catch (_) {
      warnings.add(
        'Artwork saved on the player. Refresh the library to reload it.',
      );
    }
    artwork.refreshReaders();
    return DeviceArtworkReceipt(confirmed, warnings);
  }

  Future<Uint8List?> download(String id) {
    final task = _downloads.then((_) => _download(id));
    _downloads = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  Future<Uint8List?> _download(String id) async {
    _available();
    final session = remote.connections.sessionGeneration;
    final bytes = BytesBuilder(copy: false);
    int? size;
    String? hash;
    while (size == null || bytes.length < size) {
      final offset = bytes.length;
      final result = await _command(DeviceOperation.artworkRead, {
        'artwork_id': id,
        'offset': offset,
      });
      if (_closed || session != remote.connections.sessionGeneration) {
        throw const DeviceFailure(DeviceFailureKind.cancelled);
      }
      size ??= result['size'] as int;
      hash ??= result['sha256'] as String;
      final chunk = base64Decode(result['data_base64'] as String);
      if (size <= 0 ||
          size > maxSize ||
          result['size'] != size ||
          result['offset'] != offset ||
          chunk.isEmpty ||
          chunk.length > chunkSize ||
          bytes.length + chunk.length > size) {
        DeviceProtocol.fail();
      }
      bytes.add(chunk);
    }
    final image = bytes.takeBytes();
    if (sha256.convert(image).toString() != hash) DeviceProtocol.fail();
    return image;
  }

  void dispose() {
    _closed = true;
    remote.connections.removeListener(_connectionChanged);
    artwork.remoteReader = null;
  }
}
