import 'song_data.dart';
import 'user_notes.dart';

/// 曲库总索引（library_index.json）数据模型，对齐 SPEC.md 3.1 与 engine/core/models.py。
/// 向后兼容早期 M1 索引缺少 audio_mode / analysis_profile / alignment_quality 的情况。

class LibraryIndexEntry {
  final String songId;
  final String title;
  final String artist;
  final int durationMs;
  final String sourceUrl;
  final String coverFile;
  final String createdAt;
  final int lineCount;
  final int vocabCount;
  final String audioMode; // 'dual' | 'single'
  final String analysisProfile;
  final String alignmentQuality; // 'aligned' | 'synced_lyrics' | 'unaligned_estimate'

  const LibraryIndexEntry({
    required this.songId,
    required this.title,
    this.artist = '未知歌手',
    required this.durationMs,
    this.sourceUrl = '',
    this.coverFile = 'cover.jpg',
    this.createdAt = '',
    this.lineCount = 0,
    this.vocabCount = 0,
    this.audioMode = 'dual',
    this.analysisProfile = 'cloud_llm',
    this.alignmentQuality = 'aligned',
  });

  bool get isDualTrack => audioMode != 'single';
  bool get isUnalignedEstimate => alignmentQuality == 'unaligned_estimate';

  LibraryIndexEntry copyWith({
    String? audioMode,
    String? analysisProfile,
    String? alignmentQuality,
    String? coverFile,
  }) {
    return LibraryIndexEntry(
      songId: songId,
      title: title,
      artist: artist,
      durationMs: durationMs,
      sourceUrl: sourceUrl,
      coverFile: coverFile ?? this.coverFile,
      createdAt: createdAt,
      lineCount: lineCount,
      vocabCount: vocabCount,
      audioMode: audioMode ?? this.audioMode,
      analysisProfile: analysisProfile ?? this.analysisProfile,
      alignmentQuality: alignmentQuality ?? this.alignmentQuality,
    );
  }

  factory LibraryIndexEntry.fromSongData(SongData song) {
    return LibraryIndexEntry(
      songId: song.songId,
      title: song.meta.title,
      artist: song.meta.artist,
      durationMs: song.meta.durationMs,
      sourceUrl: song.meta.sourceUrl,
      coverFile: 'cover.jpg',
      createdAt: song.meta.createdAt,
      lineCount: song.lines.length,
      vocabCount: song.vocab.length,
      audioMode: song.meta.audioMode,
      analysisProfile: song.meta.analysisProfile,
      alignmentQuality: song.meta.alignmentQuality,
    );
  }

  factory LibraryIndexEntry.fromJson(Map<String, dynamic> json) {
    final rawAudioMode = (json['audio_mode'] as String?)?.trim();
    final rawQuality = (json['alignment_quality'] as String?)?.trim();
    final dur = (json['duration_ms'] as num?)?.toInt() ?? 0;
    return LibraryIndexEntry(
      songId: (json['song_id'] as String?) ?? '',
      title: (json['title'] as String?) ?? '未命名歌曲',
      artist: (json['artist'] as String?) ?? '未知歌手',
      durationMs: dur < 0 ? 0 : dur,
      sourceUrl: (json['source_url'] as String?) ?? '',
      coverFile: (json['cover_file'] as String?) ?? 'cover.jpg',
      createdAt: (json['created_at'] as String?) ?? '',
      lineCount: (json['line_count'] as num?)?.toInt() ?? 0,
      vocabCount: (json['vocab_count'] as num?)?.toInt() ?? 0,
      audioMode: (rawAudioMode == 'single' || rawAudioMode == 'dual')
          ? rawAudioMode!
          : 'dual',
      analysisProfile: (json['analysis_profile'] as String?) ?? 'cloud_llm',
      alignmentQuality: (rawQuality == 'aligned' ||
              rawQuality == 'synced_lyrics' ||
              rawQuality == 'unaligned_estimate')
          ? rawQuality!
          : 'aligned',
    );
  }

  Map<String, dynamic> toJson() => {
        'song_id': songId,
        'title': title,
        'artist': artist,
        'duration_ms': durationMs,
        'source_url': sourceUrl,
        'cover_file': coverFile,
        'created_at': createdAt,
        'line_count': lineCount,
        'vocab_count': vocabCount,
        'audio_mode': audioMode,
        'analysis_profile': analysisProfile,
        'alignment_quality': alignmentQuality,
      };
}

class LibraryIndex {
  final int schemaVersion;
  final String updatedAt;
  final List<LibraryIndexEntry> songs;

  const LibraryIndex({
    this.schemaVersion = 1,
    required this.updatedAt,
    this.songs = const [],
  });

  factory LibraryIndex.empty() => LibraryIndex(
        updatedAt: UserNotes.utcNowIso(),
        songs: const [],
      );

  factory LibraryIndex.fromJson(Map<String, dynamic> json) {
    final songs = <LibraryIndexEntry>[];
    final rawSongs = json['songs'];
    if (rawSongs is List) {
      for (final item in rawSongs) {
        if (item is Map) {
          songs.add(
            LibraryIndexEntry.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return LibraryIndex(
      schemaVersion: (json['schema_version'] as num?)?.toInt() ?? 1,
      updatedAt: (json['updated_at'] as String?) ?? UserNotes.utcNowIso(),
      songs: List.unmodifiable(songs),
    );
  }

  Map<String, dynamic> toJson() => {
        'schema_version': schemaVersion,
        'updated_at': updatedAt,
        'songs': songs.map((s) => s.toJson()).toList(),
      };
}
