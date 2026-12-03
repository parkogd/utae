/// 单曲个人学习记录与三层手动对轴协议，严格对齐 SPEC.md 3.3。
/// 所有变更仅写入 `{data_dir}/user_data/notes/{song_id}.json`，严禁回写只读 `songs/`。

class BreathMark {
  final String lineId;
  final int afterTokenIndex;

  const BreathMark({
    required this.lineId,
    required this.afterTokenIndex,
  });

  factory BreathMark.fromJson(Map<String, dynamic> json) {
    final idx = (json['after_token_index'] as num?)?.toInt() ?? 0;
    return BreathMark(
      lineId: (json['line_id'] as String?) ?? '',
      afterTokenIndex: idx < 0 ? 0 : idx,
    );
  }

  Map<String, dynamic> toJson() => {
        'line_id': lineId,
        'after_token_index': afterTokenIndex,
      };
}

class ReadingOverride {
  final String lineId;
  final int tokenIndex;
  final String customReading;
  final String customRomaji;

  const ReadingOverride({
    required this.lineId,
    required this.tokenIndex,
    required this.customReading,
    this.customRomaji = '',
  });

  factory ReadingOverride.fromJson(Map<String, dynamic> json) {
    final idx = (json['token_index'] as num?)?.toInt() ?? 0;
    return ReadingOverride(
      lineId: (json['line_id'] as String?) ?? '',
      tokenIndex: idx < 0 ? 0 : idx,
      customReading: (json['custom_reading'] as String?) ?? '',
      customRomaji: (json['custom_romaji'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'line_id': lineId,
        'token_index': tokenIndex,
        'custom_reading': customReading,
        'custom_romaji': customRomaji,
      };
}

class LineTimeOverride {
  final String lineId;
  final int? startMs;
  final int? endMs;
  final int cascadeDeltaMs;
  final String source; // 'manual' | 'cascade' | 'tap_sync'

  const LineTimeOverride({
    required this.lineId,
    this.startMs,
    this.endMs,
    this.cascadeDeltaMs = 0,
    this.source = 'manual',
  });

  LineTimeOverride copyWith({
    String? lineId,
    int? startMs,
    bool clearStartMs = false,
    int? endMs,
    bool clearEndMs = false,
    int? cascadeDeltaMs,
    String? source,
  }) {
    return LineTimeOverride(
      lineId: lineId ?? this.lineId,
      startMs: clearStartMs ? null : (startMs ?? this.startMs),
      endMs: clearEndMs ? null : (endMs ?? this.endMs),
      cascadeDeltaMs: cascadeDeltaMs ?? this.cascadeDeltaMs,
      source: source ?? this.source,
    );
  }

  factory LineTimeOverride.fromJson(Map<String, dynamic> json) {
    int? start = (json['start_ms'] as num?)?.toInt();
    int? end = (json['end_ms'] as num?)?.toInt();
    if (start != null && start < 0) start = 0;
    if (end != null && end < 0) end = 0;
    if (start != null && end != null && end < start) end = start;

    final rawSource = (json['source'] as String?)?.trim();
    final source = (rawSource == 'manual' ||
            rawSource == 'cascade' ||
            rawSource == 'tap_sync')
        ? rawSource!
        : 'manual';

    return LineTimeOverride(
      lineId: (json['line_id'] as String?) ?? '',
      startMs: start,
      endMs: end,
      cascadeDeltaMs: (json['cascade_delta_ms'] as num?)?.toInt() ?? 0,
      source: source,
    );
  }

  Map<String, dynamic> toJson() => {
        'line_id': lineId,
        'start_ms': startMs,
        'end_ms': endMs,
        'cascade_delta_ms': cascadeDeltaMs,
        'source': source,
      };
}

class UserNotes {
  final String songId;
  final String updatedAt;
  final int preferredPitchSemitones;
  final double preferredSpeed;
  final int lyricsOffsetMs;
  final List<LineTimeOverride> lineTimeOverrides;
  final List<String> starredLines;
  final List<BreathMark> breathMarks;
  final List<ReadingOverride> readingOverrides;
  final Map<String, String> lineMemos;

  const UserNotes({
    required this.songId,
    required this.updatedAt,
    this.preferredPitchSemitones = 0,
    this.preferredSpeed = 1.0,
    this.lyricsOffsetMs = 0,
    this.lineTimeOverrides = const [],
    this.starredLines = const [],
    this.breathMarks = const [],
    this.readingOverrides = const [],
    this.lineMemos = const {},
  });

  static String utcNowIso() {
    final now = DateTime.now().toUtc();
    final y = now.year.toString().padLeft(4, '0');
    final m = now.month.toString().padLeft(2, '0');
    final d = now.day.toString().padLeft(2, '0');
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    return '$y-$m-${d}T$hh:$mm:${ss}Z';
  }

  factory UserNotes.empty(String songId) {
    return UserNotes(
      songId: songId,
      updatedAt: utcNowIso(),
    );
  }

  UserNotes copyWith({
    String? songId,
    String? updatedAt,
    int? preferredPitchSemitones,
    double? preferredSpeed,
    int? lyricsOffsetMs,
    List<LineTimeOverride>? lineTimeOverrides,
    List<String>? starredLines,
    List<BreathMark>? breathMarks,
    List<ReadingOverride>? readingOverrides,
    Map<String, String>? lineMemos,
  }) {
    return UserNotes(
      songId: songId ?? this.songId,
      updatedAt: updatedAt ?? utcNowIso(),
      preferredPitchSemitones:
          (preferredPitchSemitones ?? this.preferredPitchSemitones).clamp(-12, 12),
      preferredSpeed:
          (preferredSpeed ?? this.preferredSpeed).clamp(0.5, 2.0),
      lyricsOffsetMs: lyricsOffsetMs ?? this.lyricsOffsetMs,
      lineTimeOverrides: lineTimeOverrides ?? this.lineTimeOverrides,
      starredLines: starredLines ?? this.starredLines,
      breathMarks: breathMarks ?? this.breathMarks,
      readingOverrides: readingOverrides ?? this.readingOverrides,
      lineMemos: lineMemos ?? this.lineMemos,
    );
  }

  factory UserNotes.fromJson(Map<String, dynamic> json) {
    final rawPitch = (json['preferred_pitch_semitones'] as num?)?.toInt() ?? 0;
    final rawSpeed = (json['preferred_speed'] as num?)?.toDouble() ?? 1.0;

    final overrides = <LineTimeOverride>[];
    final rawOverrides = json['line_time_overrides'];
    if (rawOverrides is List) {
      for (final item in rawOverrides) {
        if (item is Map) {
          overrides.add(
            LineTimeOverride.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    final starred = <String>[];
    final rawStarred = json['starred_lines'];
    if (rawStarred is List) {
      for (final item in rawStarred) {
        if (item is String && item.isNotEmpty) starred.add(item);
      }
    }

    final breaths = <BreathMark>[];
    final rawBreaths = json['breath_marks'];
    if (rawBreaths is List) {
      for (final item in rawBreaths) {
        if (item is Map) {
          breaths.add(BreathMark.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    final readings = <ReadingOverride>[];
    final rawReadings = json['reading_overrides'];
    if (rawReadings is List) {
      for (final item in rawReadings) {
        if (item is Map) {
          readings.add(
            ReadingOverride.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    final memos = <String, String>{};
    final rawMemos = json['line_memos'];
    if (rawMemos is Map) {
      rawMemos.forEach((k, v) {
        if (k is String && v is String) memos[k] = v;
      });
    }

    return UserNotes(
      songId: (json['song_id'] as String?) ?? '',
      updatedAt: (json['updated_at'] as String?) ?? utcNowIso(),
      preferredPitchSemitones: rawPitch.clamp(-12, 12),
      preferredSpeed: rawSpeed.clamp(0.5, 2.0),
      lyricsOffsetMs: (json['lyrics_offset_ms'] as num?)?.toInt() ?? 0,
      lineTimeOverrides: List.unmodifiable(overrides),
      starredLines: List.unmodifiable(starred),
      breathMarks: List.unmodifiable(breaths),
      readingOverrides: List.unmodifiable(readings),
      lineMemos: Map.unmodifiable(memos),
    );
  }

  Map<String, dynamic> toJson() => {
        'song_id': songId,
        'updated_at': updatedAt,
        'preferred_pitch_semitones': preferredPitchSemitones,
        'preferred_speed': double.parse(preferredSpeed.toStringAsFixed(2)),
        'lyrics_offset_ms': lyricsOffsetMs,
        'line_time_overrides':
            lineTimeOverrides.map((o) => o.toJson()).toList(),
        'starred_lines': starredLines,
        'breath_marks': breathMarks.map((b) => b.toJson()).toList(),
        'reading_overrides': readingOverrides.map((r) => r.toJson()).toList(),
        'line_memos': lineMemos,
      };
}
