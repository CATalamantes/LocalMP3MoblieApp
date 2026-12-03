import 'dart:convert';

import '../../controllers/controller_state.dart' show newMusicIdentifier;

import 'package:sqflite_common/sqlite_api.dart';

import '../../models/music_models.dart';
import '../../models/listening_statistics.dart';

class MusicRecordNotFound implements Exception {
  const MusicRecordNotFound(this.entity, this.id);
  final String entity, id;
}

/// Typed CRUD with bound parameters; no SQL escapes the data-service layer.
class EntityStore<T> {
  EntityStore(this._db, this._table, this._id, this._decode, this._encode);
  final DatabaseExecutor _db;
  final String _table, _id;
  final T Function(DataMap) _decode;
  final DataMap Function(T) _encode;

  Future<void> insert(T entity) async => _db.insert(_table, _encode(entity));

  Future<T?> find(String id) async {
    final rows = await _db.query(_table, where: '$_id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : _decode(rows.single);
  }

  Future<List<T>> list() async =>
      (await _db.query(_table, orderBy: _id)).map(_decode).toList();

  Future<int> update(T entity) {
    final map = _encode(entity);
    return _db.update(_table, map, where: '$_id = ?', whereArgs: [map[_id]]);
  }

  Future<int> delete(String id) =>
      _db.delete(_table, where: '$_id = ?', whereArgs: [id]);
}

class LocalMusicRepository {
  LocalMusicRepository(this._db);
  final DatabaseExecutor _db;

  String? syncOwner;
  void Function()? onLocalChange;
  DatabaseExecutor get executor => _db;
  Future<void> bindSyncOwner(String owner) async {
    syncOwner = owner;
    await _db.delete('SYNC_BASE', where: 'kind=?', whereArgs: ['_scope']);
    await _db.insert('SYNC_BASE', {
      'device_id': owner,
      'kind': '_scope',
      'entity_id': 'current',
      'value': 'true',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> restoreSyncOwner() async {
    final rows = await _db.query(
      'SYNC_BASE',
      where: 'kind = ?',
      whereArgs: ['_scope'],
      limit: 1,
    );
    return syncOwner = rows.isEmpty ? null : rows.first['device_id'] as String;
  }

  Future<Map<String, Map<String, Object?>>> editableEntities() async {
    final result = <String, Map<String, Object?>>{};
    for (final row in await _db.query('SONG')) {
      result['song:${row['song_id']}'] = {
        for (final key in [
          'title',
          'artist_name',
          'lyrics_text',
          'artwork_path',
        ])
          key: row[key],
      };
    }
    for (final row in await _db.query('PLAYLIST')) {
      result['playlist:${row['playlist_id']}'] = {
        'name': row['name'],
        'description': row['description'],
        'entries': (await getEntries(row['playlist_id'] as String))
            .map((e) => e.toMap())
            .toList(),
      };
    }
    return result;
  }

  Future<int> pendingCount() async =>
      (await _db.rawQuery('SELECT COUNT(*) AS n FROM SYNC_OUTBOX')).single['n']
          as int;

  late final songs = EntityStore<Song>(
    _db,
    'SONG',
    'song_id',
    Song.fromMap,
    (s) => s.toMap(),
  );
  late final playlists = EntityStore<Playlist>(
    _db,
    'PLAYLIST',
    'playlist_id',
    Playlist.fromMap,
    (p) => p.toMap(),
  );
  late final entries = EntityStore<PlaylistEntry>(
    _db,
    'PLAYLIST_ENTRY',
    'entry_id',
    PlaylistEntry.fromMap,
    (e) => e.toMap(),
  );
  late final history = EntityStore<ListeningHistory>(
    _db,
    'LISTENING_HISTORY',
    'history_id',
    ListeningHistory.fromMap,
    (h) => h.toMap(),
  );

  /// Validate before writing; SQLite enforces IDs and relationships atomically.
  Future<void> replaceDeviceSnapshot(Map<String, Object?> snapshot) async {
    List<DataMap> rows(String table) => (snapshot[table] as List)
        .map((v) => Map<String, Object?>.from(v as Map))
        .toList();
    final songRows = rows('SONG').map(Song.fromMap).toList();
    final playlistRows = rows('PLAYLIST').map(Playlist.fromMap).toList();
    final entryRows = rows('PLAYLIST_ENTRY')
        .map(PlaylistEntry.fromMap)
        .toList();
    final historyRows = rows('LISTENING_HISTORY')
        .map(ListeningHistory.fromMap)
        .toList();
    if (songRows.any(
      (s) => s.filePath != 'device:///${s.songId}' || s.durationMs < 0,
    )) {
      throw StateError('Invalid device library');
    }
    await transaction((tx) async {
      for (final table in [
        'PLAYLIST_ENTRY',
        'LISTENING_HISTORY',
        'PLAYLIST',
        'SONG',
      ]) {
        await tx._db.delete(table);
      }
      for (final row in songRows) {
        await tx.songs.insert(row);
      }
      for (final row in playlistRows) {
        await tx.playlists.insert(row);
      }
      for (final row in entryRows) {
        await tx.entries.insert(row);
      }
      for (final row in historyRows) {
        await tx.history.insert(row);
      }
    }, track: false);
  }

  Future<List<Song>> getSongs() => songs.list();
  Future<List<Playlist>> getPlaylists() => playlists.list();

  Future<List<PlaylistEntry>> getEntries(String playlistId) async =>
      (await _db.query(
        'PLAYLIST_ENTRY',
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
        orderBy: 'position, entry_id',
      )).map(PlaylistEntry.fromMap).toList();

  Future<String?> getLyrics(String songId) async =>
      (await songs.find(songId))?.lyricsText;

  Future<int> updateLyrics(String songId, String? text) => _db.update(
    'SONG',
    {'lyrics_text': text},
    where: 'song_id = ?',
    whereArgs: [songId],
  );

  /// Deletion, cascades and every affected playlist update share one commit.
  /// Physical audio files are never accessed by this service.
  Future<void> deleteSongAndNormalize(String songId, DateTime updatedAt) =>
      transaction((tx) async {
        if (await tx.songs.find(songId) == null) {
          throw MusicRecordNotFound('song', songId);
        }
        final affected = await tx._db.query(
          'PLAYLIST_ENTRY',
          columns: ['playlist_id'],
          where: 'song_id = ?',
          whereArgs: [songId],
          distinct: true,
          orderBy: 'playlist_id',
        );
        await tx.songs.delete(songId);
        for (final row in affected) {
          await tx.normalizePlaylistEntries(
            row['playlist_id'] as String,
            updatedAt,
          );
        }
      });

  Future<void> normalizePlaylistEntries(
    String playlistId,
    DateTime updatedAt,
  ) async {
    await writeEntryOrder(
      playlistId,
      (await getEntries(playlistId)).map((e) => e.entryId).toList(),
      updatedAt,
    );
  }

  /// Called inside the existing repository transaction; rejects partial orders.
  Future<void> writeEntryOrder(
    String playlistId,
    List<String> ids,
    DateTime updatedAt,
  ) async {
    if (_db is! Transaction) {
      throw StateError('Entry ordering requires a transaction');
    }
    final playlist = await playlists.find(playlistId);
    if (playlist == null) throw MusicRecordNotFound('playlist', playlistId);
    final current = await getEntries(playlistId);
    final byId = {for (final e in current) e.entryId: e};
    if (ids.length != current.length ||
        ids.toSet().length != ids.length ||
        !ids.every(byId.containsKey)) {
      throw ArgumentError(
        'Entry order must contain every occurrence exactly once',
      );
    }
    for (var index = 0; index < ids.length; index++) {
      final old = byId[ids[index]]!;
      await entries.update(
        PlaylistEntry(
          entryId: old.entryId,
          playlistId: old.playlistId,
          songId: old.songId,
          position: index,
          addedAt: old.addedAt,
        ),
      );
    }
    await playlists.update(
      Playlist(
        playlistId: playlist.playlistId,
        name: playlist.name,
        description: playlist.description,
        createdAt: playlist.createdAt,
        updatedAt: updatedAt,
      ),
    );
  }

  Future<ListeningStatistics> readStatistics({
    ListeningRange range = const ListeningRange(),
    int recentLimit = 20,
    String? songId,
  }) => transaction((tx) async {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (range.start != null) {
      clauses.add('started_at >= ?');
      arguments.add(range.start!.millisecondsSinceEpoch);
    }
    if (range.end != null) {
      clauses.add('started_at < ?');
      arguments.add(range.end!.millisecondsSinceEpoch);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    const totals =
        'COALESCE(SUM(counted_play), 0) AS plays, COALESCE(SUM(listened_ms), 0) AS duration';
    final summary = (await tx._db.rawQuery(
      'SELECT $totals FROM LISTENING_HISTORY $where',
      arguments,
    )).single;
    final counts = (await tx._db.rawQuery(
      'SELECT COUNT(*) AS history_count,COUNT(DISTINCT CASE WHEN listened_ms>0 THEN song_id END) AS unique_tracks FROM LISTENING_HISTORY $where',
      arguments,
    )).single;
    final artistWhere = [...clauses, "TRIM(artist_name) <> ''"].join(' AND ');
    final artistRows = await tx._db.rawQuery(
      'SELECT MIN(TRIM(artist_name)) AS artist, $totals FROM LISTENING_HISTORY JOIN SONG USING(song_id) WHERE $artistWhere GROUP BY LOWER(TRIM(artist_name)) HAVING SUM(counted_play)>0 ORDER BY plays DESC,artist ASC',
      arguments,
    );
    final artistCount =
        (await tx._db.rawQuery(
              'SELECT COUNT(DISTINCT LOWER(TRIM(artist_name))) AS n FROM LISTENING_HISTORY JOIN SONG USING(song_id) WHERE $artistWhere AND listened_ms>0',
              arguments,
            )).single['n']
            as int;
    final recentTracks = await tx._db.rawQuery(
      'SELECT song_id,MAX(started_at) AS latest FROM LISTENING_HISTORY ${where.isEmpty ? 'WHERE' : '$where AND'} listened_ms>0 GROUP BY song_id ORDER BY latest DESC,song_id ASC LIMIT 20',
      arguments,
    );
    final recentlyPlayed = <Song>[];
    for (final row in recentTracks) {
      final song = await tx.songs.find(row['song_id'] as String);
      if (song != null) recentlyPlayed.add(song);
    }
    final rankings = await tx._db.rawQuery(
      '''SELECT song_id, $totals
      FROM LISTENING_HISTORY $where GROUP BY song_id
      HAVING SUM(counted_play) > 0 ORDER BY plays DESC, song_id ASC''',
      arguments,
    );
    final top = <SongStatistics>[];
    for (final row in rankings) {
      final id = row['song_id'] as String;
      final song = await tx.songs.find(id);
      if (song == null) throw MusicRecordNotFound('song', id);
      top.add(
        SongStatistics(
          song: song,
          countedPlays: row['plays'] as int,
          listeningDuration: Duration(milliseconds: row['duration'] as int),
        ),
      );
    }
    final recent = (await tx._db.query(
      'LISTENING_HISTORY',
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: arguments,
      orderBy: 'started_at DESC, history_id ASC',
      limit: recentLimit,
    )).map(ListeningHistory.fromMap).toList();
    SongStatistics? selected;
    if (songId != null) {
      final song = await tx.songs.find(songId);
      if (song == null) throw MusicRecordNotFound('song', songId);
      final filter = [...clauses, 'song_id = ?'].join(' AND ');
      final values = (await tx._db.rawQuery(
        'SELECT $totals FROM LISTENING_HISTORY WHERE $filter',
        [...arguments, songId],
      )).single;
      selected = SongStatistics(
        song: song,
        countedPlays: values['plays'] as int,
        listeningDuration: Duration(milliseconds: values['duration'] as int),
      );
    }
    return ListeningStatistics(
      totalCountedPlays: summary['plays'] as int,
      uniqueTracks: counts['unique_tracks'] as int,
      uniqueArtists: artistCount,
      historyCount: counts['history_count'] as int,
      recentlyPlayed: recentlyPlayed,
      topArtists: artistRows
          .map(
            (r) => ArtistStatistics(
              artist: r['artist'] as String,
              countedPlays: r['plays'] as int,
              listeningDuration: Duration(milliseconds: r['duration'] as int),
            ),
          )
          .toList(),
      totalListeningDuration: Duration(
        milliseconds: summary['duration'] as int,
      ),
      topTracks: top,
      recentHistory: recent,
      selectedSong: selected,
      range: range,
    );
  });

  Future<T> transaction<T>(
    Future<T> Function(LocalMusicRepository repository) action, {
    bool track = true,
  }) {
    final db = _db;
    if (db is! Database) {
      throw StateError('Nested repository transactions are not supported');
    }
    var changed = false;
    return db
        .transaction((transaction) async {
          final tx = LocalMusicRepository(transaction);
          final before = track && syncOwner != null
              ? await tx.editableEntities()
              : null;
          final result = await action(tx);
          if (before != null) {
            final after = await tx.editableEntities();
            for (final key in {...before.keys, ...after.keys}) {
              if (jsonEncode(before[key]) == jsonEncode(after[key])) continue;
              changed = true;
              final split = key.indexOf(':');
              final kind = key.substring(0, split),
                  id = key.substring(split + 1);
              final queued = await transaction.query(
                'SYNC_OUTBOX',
                where: 'device_id=? AND kind=? AND entity_id=?',
                whereArgs: [syncOwner, kind, id],
                orderBy: 'sequence DESC',
                limit: 1,
              );
              final confirmed = await transaction.query(
                'SYNC_BASE',
                where: 'device_id=? AND kind=? AND entity_id=?',
                whereArgs: [syncOwner, kind, id],
                limit: 1,
              );
              final base = queued.isNotEmpty
                  ? jsonDecode(queued.first['desired'] as String)
                  : confirmed.isNotEmpty
                  ? jsonDecode(confirmed.first['value'] as String)
                  : before[key];
              Object? desired = after[key];
              if (base is Map && before[key] != null && after[key] != null) {
                final merged = Map<String, Object?>.from(base);
                for (final field in after[key]!.keys) {
                  if (jsonEncode(before[key]![field]) !=
                      jsonEncode(after[key]![field])) {
                    merged[field] = after[key]![field];
                  }
                }
                desired = merged;
              }
              await transaction.insert('SYNC_OUTBOX', {
                'operation_id': newMusicIdentifier(),
                'device_id': syncOwner,
                'kind': key.substring(0, split),
                'entity_id': key.substring(split + 1),
                'base': jsonEncode(base),
                'desired': jsonEncode(desired),
              });
            }
          }
          return result;
        })
        .then((value) {
          if (changed) onLocalChange?.call();
          return value;
        });
  }
}
