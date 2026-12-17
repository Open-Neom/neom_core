/// Decoupled bridge contract allowing reading/audiobook modules (`neom_books`,
/// `neom_audiobooks`) to sync live playback and reading progress to paired
/// wearables (**Neom Watch OS** / **Apple Watch** / **Wear OS**) without
/// depending directly on hardware or platform channels.
class WatchReadingSnapshot {
  final String appSlug;
  final String itemId;
  final String title;
  final String author;
  final int currentPage;
  final int totalPages;
  final int chapterIndex;
  final int totalChapters;
  final int audioPositionSeconds;
  final int audioDurationSeconds;
  final bool isPlayingAudio;
  final bool isAudiobook;
  final bool isLiked;
  final double playbackSpeed;
  final int streakDays;
  final String deepLink;

  const WatchReadingSnapshot({
    this.appSlug = 'emxi',
    required this.itemId,
    required this.title,
    this.author = '',
    this.currentPage = 1,
    this.totalPages = 0,
    this.chapterIndex = 0,
    this.totalChapters = 0,
    this.audioPositionSeconds = 0,
    this.audioDurationSeconds = 0,
    this.isPlayingAudio = false,
    this.isAudiobook = false,
    this.isLiked = false,
    this.playbackSpeed = 1.0,
    this.streakDays = 0,
    this.deepLink = '',
  });

  double get progressFraction {
    if (isAudiobook && audioDurationSeconds > 0) {
      return (audioPositionSeconds / audioDurationSeconds).clamp(0.0, 1.0);
    }
    if (totalPages > 0) {
      return (currentPage / totalPages).clamp(0.0, 1.0);
    }
    return 0.0;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'appSlug': appSlug,
    'itemId': itemId,
    'title': title,
    'author': author,
    'currentPage': currentPage,
    'totalPages': totalPages,
    'chapterIndex': chapterIndex,
    'totalChapters': totalChapters,
    'audioPositionSeconds': audioPositionSeconds,
    'audioDurationSeconds': audioDurationSeconds,
    'isPlayingAudio': isPlayingAudio,
    'isAudiobook': isAudiobook,
    'isLiked': isLiked,
    'playbackSpeed': playbackSpeed,
    'streakDays': streakDays,
    'progressFraction': progressFraction,
    'deepLink': deepLink,
  };
}

enum WatchMediaCommandType {
  playPause,
  seekForward,
  seekBackward,
  nextChapter,
  previousChapter,
  pageNext,
  pagePrevious,
  toggleBookmark,
  toggleLike,
  cycleSpeed,
  voiceNote,
  openOnPhone,
}

class WatchMediaCommand {
  final WatchMediaCommandType type;
  final String? itemId;
  final int? deltaSeconds;
  final double? playbackSpeed;

  const WatchMediaCommand({
    required this.type,
    this.itemId,
    this.deltaSeconds,
    this.playbackSpeed,
  });
}

abstract class WatchReadingSyncService {
  bool get hasPairedWatch;

  Future<void> pushReadingSnapshot(WatchReadingSnapshot snapshot);

  Stream<WatchMediaCommand> get commands;
}
