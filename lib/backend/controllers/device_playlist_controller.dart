import '../models/music_models.dart';
import '../models/device_models.dart';
import '../services/device/device_music_service.dart';
import 'playlist_controller.dart';
import 'controller_state.dart';

/// Reuses cache reads and presentation; all mutations commit on the Radxa.
class DevicePlaylistController extends PlaylistController {
  DevicePlaylistController(super.repository, this.remote);
  final DeviceMusicService remote;
  Future<R> _write<R>(String? id, Future<R> Function() operation) => execute(
    () async {
      final value = await operation();
      final selected = id == null ? null : await repository.playlists.find(id);
      final entries = selected == null
          ? <PlaylistEntry>[]
          : await repository.getEntries(id!);
      final songs = await Future.wait(
        entries.map((e) async => (await repository.songs.find(e.songId))!),
      );
      return ControllerResult(
        PlaylistData(
          playlists: await repository.getPlaylists(),
          selectedPlaylist: selected,
          entries: entries,
          songs: songs,
        ),
        value,
      );
    },
    mutation: true,
  );
  @override
  Future<Playlist> createPlaylist(String name, {String? description}) {
    final id = newMusicIdentifier();
    return _write(id, () async {
      await remote.savePlaylist(
        id,
        name: requireName(name),
        description: description,
        changeDescription: true,
        entries: [],
      );
      return (await repository.playlists.find(id))!;
    });
  }

  @override
  Future<Playlist> renamePlaylist(String id, String name) =>
      _write(id, () async {
        await remote.savePlaylist(id, name: requireName(name));
        return (await repository.playlists.find(id))!;
      });
  @override
  Future<Playlist> updateDescription(String id, String? text) => _write(
    id,
    () async {
      await remote.savePlaylist(id, description: text, changeDescription: true);
      return (await repository.playlists.find(id))!;
    },
  );
  @override
  Future<void> deletePlaylist(String id) => _write(
    null,
    () => remote.mutate(DeviceOperation.deletePlaylist, {'playlist_id': id}),
  );
  @override
  Future<List<PlaylistEntry>> addSongs(
    String playlistId,
    List<String> songIds,
  ) => _write(playlistId, () async {
    if (songIds.isEmpty) {
      throw const ControllerFailure(
        ControllerFailureKind.invalidInput,
        'Select at least one song',
      );
    }
    final existing = await repository.getEntries(playlistId);
    final added = [
      for (var i = 0; i < songIds.length; i++)
        PlaylistEntry(
          entryId: newMusicIdentifier(),
          playlistId: playlistId,
          songId: songIds[i],
          position: existing.length + i,
          addedAt: DateTime.now().toUtc(),
        ),
    ];
    await remote.savePlaylist(
      playlistId,
      entries: [...existing, ...added].map((e) => e.toMap()).toList(),
    );
    return added;
  });
  @override
  Future<void> removeEntry(String entryId) =>
      _write(state.data.selectedPlaylist?.playlistId, () async {
        final entry = await repository.entries.find(entryId);
        if (entry == null) {
          throw const ControllerFailure(
            ControllerFailureKind.notFound,
            'Playlist entry missing',
          );
        }
        final entries = await repository.getEntries(entry.playlistId);
        await remote.savePlaylist(
          entry.playlistId,
          entries: entries
              .where((e) => e.entryId != entryId)
              .map((e) => e.toMap())
              .toList(),
        );
      });
  @override
  Future<void> reorder(String entryId, int finalPosition) =>
      _write(state.data.selectedPlaylist?.playlistId, () async {
        final entry = await repository.entries.find(entryId);
        if (entry == null) {
          throw const ControllerFailure(
            ControllerFailureKind.notFound,
            'Playlist entry missing',
          );
        }
        final entries = await repository.getEntries(entry.playlistId);
        if (finalPosition < 0 || finalPosition >= entries.length) {
          throw const ControllerFailure(
            ControllerFailureKind.invalidInput,
            'Invalid playlist position',
          );
        }
        entries.removeWhere((e) => e.entryId == entryId);
        entries.insert(finalPosition, entry);
        await remote.savePlaylist(
          entry.playlistId,
          entries: entries.map((e) => e.toMap()).toList(),
        );
      });
}
