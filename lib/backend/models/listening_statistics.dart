import 'music_models.dart';

enum StatisticsPeriod { allTime, week, month, year, custom }

class ListeningRange {
  const ListeningRange({this.start, this.end});
  final DateTime? start, end;
}

class SongStatistics {
  const SongStatistics({
    required this.song,
    required this.countedPlays,
    required this.listeningDuration,
  });
  final Song song;
  final int countedPlays;
  final Duration listeningDuration;
}

class ArtistStatistics {
  const ArtistStatistics({
    required this.artist,
    required this.countedPlays,
    required this.listeningDuration,
  });
  final String artist;
  final int countedPlays;
  final Duration listeningDuration;
}

class ListeningStatistics {
  ListeningStatistics({
    this.totalCountedPlays = 0,
    this.uniqueTracks = 0,
    this.uniqueArtists = 0,
    this.historyCount = 0,
    this.topArtists = const [],
    this.recentlyPlayed = const [],
    this.totalListeningDuration = Duration.zero,
    Iterable<SongStatistics> topTracks = const [],
    Iterable<ListeningHistory> recentHistory = const [],
    this.selectedSong,
    this.range = const ListeningRange(),
  }) : topTracks = List.unmodifiable(topTracks),
       recentHistory = List.unmodifiable(recentHistory);
  final int totalCountedPlays;
  final int uniqueTracks, uniqueArtists, historyCount;
  final List<ArtistStatistics> topArtists;
  final List<Song> recentlyPlayed;
  final Duration totalListeningDuration;
  final List<SongStatistics> topTracks;
  final List<ListeningHistory> recentHistory;
  final SongStatistics? selectedSong;
  final ListeningRange range;
}
