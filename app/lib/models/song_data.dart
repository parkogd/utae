/// Utae 歌曲结构化数据模型，严格对齐 SPEC.md 3.2 与 engine/core/models.py。
/// 同时向后兼容早期 M1 样本中可能缺省的 meta 扩展字段。

class SongMeta {
  final String title;
  final String artist;
  final int durationMs;
  final String sourceUrl;
  final String lyricsSource;
  final String audioMode; // 'dual' | 'single'
  final String audioProfile;
  final String analysisProfile;
  final String alignmentQuality; // 'aligned' | 'synced_lyrics' | 'unaligned_estimate'
  final bool lyricsDurationMismatch;
  final int lyricsSpanMs;
  final String createdAt;

  const SongMeta({
    required this.title,
    this.artist = '未知歌手',
    required this.durationMs,
    this.sourceUrl = '',
    this.lyricsSource = 'manual',
    this.audioMode = 'dual',
    this.audioProfile = 'local_cuda',
    this.analysisProfile = 'cloud_llm',
    this.alignmentQuality = 'aligned',
    this.lyricsDurationMismatch = false,
    this.lyricsSpanMs = 0,
    this.createdAt = '',
  });

  bool get isDualTrack => audioMode != 'single';
  bool get isSingleTrack => audioMode == 'single';
  bool get isUnalignedEstimate => alignmentQuality == 'unaligned_estimate';

  SongMeta copyWith({
    String? title,
    String? artist,
    int? durationMs,
    String? sourceUrl,
    String? lyricsSource,
    String? audioMode,
    String? audioProfile,
    String? analysisProfile,
    String? alignmentQuality,
    bool? lyricsDurationMismatch,
    int? lyricsSpanMs,
    String? createdAt,
  }) {
    return SongMeta(
      title: title ?? this.title,
      artist: artist ?? this.artist,
      durationMs: durationMs ?? this.durationMs,
      sourceUrl: sourceUrl ?? this.sourceUrl,
      lyricsSource: lyricsSource ?? this.lyricsSource,
      audioMode: audioMode ?? this.audioMode,
      audioProfile: audioProfile ?? this.audioProfile,
      analysisProfile: analysisProfile ?? this.analysisProfile,
      alignmentQuality: alignmentQuality ?? this.alignmentQuality,
      lyricsDurationMismatch:
          lyricsDurationMismatch ?? this.lyricsDurationMismatch,
      lyricsSpanMs: lyricsSpanMs ?? this.lyricsSpanMs,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  factory SongMeta.fromJson(Map<String, dynamic> json) {
    final rawDuration = (json['duration_ms'] as num?)?.toInt() ?? 0;
    final rawSpan = (json['lyrics_span_ms'] as num?)?.toInt() ?? 0;
    final rawAudioMode = (json['audio_mode'] as String?)?.trim();
    final rawQuality = (json['alignment_quality'] as String?)?.trim();
    return SongMeta(
      title: (json['title'] as String?) ?? '未命名歌曲',
      artist: (json['artist'] as String?) ?? '未知歌手',
      durationMs: rawDuration < 0 ? 0 : rawDuration,
      sourceUrl: (json['source_url'] as String?) ?? '',
      lyricsSource: (json['lyrics_source'] as String?) ?? 'manual',
      audioMode: (rawAudioMode == 'single' || rawAudioMode == 'dual')
          ? rawAudioMode!
          : 'dual',
      audioProfile: (json['audio_profile'] as String?) ?? 'local_cuda',
      analysisProfile: (json['analysis_profile'] as String?) ?? 'cloud_llm',
      alignmentQuality: (rawQuality == 'aligned' ||
              rawQuality == 'synced_lyrics' ||
              rawQuality == 'unaligned_estimate')
          ? rawQuality!
          : 'aligned',
      lyricsDurationMismatch:
          (json['lyrics_duration_mismatch'] as bool?) ?? false,
      lyricsSpanMs: rawSpan < 0 ? 0 : rawSpan,
      createdAt: (json['created_at'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'title': title,
        'artist': artist,
        'duration_ms': durationMs,
        'source_url': sourceUrl,
        'lyrics_source': lyricsSource,
        'audio_mode': audioMode,
        'audio_profile': audioProfile,
        'analysis_profile': analysisProfile,
        'alignment_quality': alignmentQuality,
        'lyrics_duration_mismatch': lyricsDurationMismatch,
        'lyrics_span_ms': lyricsSpanMs,
        'created_at': createdAt,
      };
}

class TokenItem {
  final String surface;
  final String reading;
  final String romaji;
  final int startMs;
  final int endMs;
  final String? vocabId;
  final String ttsFile;
  final bool isAteji;
  final List<String> rhythmTags; // 'sokuon' | 'chouon' | 'hatsuon'

  const TokenItem({
    required this.surface,
    this.reading = '',
    this.romaji = '',
    required this.startMs,
    required this.endMs,
    this.vocabId,
    this.ttsFile = '',
    this.isAteji = false,
    this.rhythmTags = const [],
  });

  bool get hasTts => ttsFile.trim().isNotEmpty;
  bool get hasSokuon => rhythmTags.contains('sokuon');
  bool get hasChouon => rhythmTags.contains('chouon');
  bool get hasHatsuon => rhythmTags.contains('hatsuon');

  factory TokenItem.fromJson(Map<String, dynamic> json) {
    final start = ((json['start_ms'] as num?)?.toInt() ?? 0);
    final rawEnd = ((json['end_ms'] as num?)?.toInt() ?? start);
    final clampedStart = start < 0 ? 0 : start;
    final clampedEnd = rawEnd < clampedStart ? clampedStart : rawEnd;

    final rawVocabId = json['vocab_id'];
    final vocabId = (rawVocabId is String && rawVocabId.trim().isNotEmpty)
        ? rawVocabId.trim()
        : null;

    final rawTags = json['rhythm_tags'];
    final tags = <String>[];
    if (rawTags is List) {
      for (final item in rawTags) {
        if (item is String && item.trim().isNotEmpty) {
          tags.add(item.trim());
        }
      }
    }

    return TokenItem(
      surface: (json['surface'] as String?) ?? '',
      reading: (json['reading'] as String?) ?? '',
      romaji: (json['romaji'] as String?) ?? '',
      startMs: clampedStart,
      endMs: clampedEnd,
      vocabId: vocabId,
      ttsFile: ((json['tts_file'] as String?) ?? '').trim(),
      isAteji: (json['is_ateji'] as bool?) ?? false,
      rhythmTags: List.unmodifiable(tags),
    );
  }

  Map<String, dynamic> toJson() => {
        'surface': surface,
        'reading': reading,
        'romaji': romaji,
        'start_ms': startMs,
        'end_ms': endMs,
        'vocab_id': vocabId,
        'tts_file': ttsFile,
        'is_ateji': isAteji,
        'rhythm_tags': rhythmTags,
      };
}

class LineItem {
  final String id;
  final int startMs;
  final int endMs;
  final String original;
  final String translationNatural;
  final String translationLiteral;
  final List<String> grammarNotes;
  final String ttsFile;
  final List<TokenItem> tokens;

  const LineItem({
    required this.id,
    required this.startMs,
    required this.endMs,
    required this.original,
    this.translationNatural = '',
    this.translationLiteral = '',
    this.grammarNotes = const [],
    this.ttsFile = '',
    this.tokens = const [],
  });

  /// 当 tts_file 为空串时必须隐藏/禁用朗读按钮，严禁拼接路径触发 404。
  bool get hasTts => ttsFile.trim().isNotEmpty;

  factory LineItem.fromJson(Map<String, dynamic> json) {
    final start = ((json['start_ms'] as num?)?.toInt() ?? 0);
    final rawEnd = ((json['end_ms'] as num?)?.toInt() ?? start);
    final clampedStart = start < 0 ? 0 : start;
    final clampedEnd = rawEnd < clampedStart ? clampedStart : rawEnd;

    final rawGrammar = json['grammar_notes'];
    final grammar = <String>[];
    if (rawGrammar is List) {
      for (final item in rawGrammar) {
        if (item is String && item.trim().isNotEmpty) {
          grammar.add(item);
        }
      }
    }

    final rawTokens = json['tokens'];
    final tokens = <TokenItem>[];
    if (rawTokens is List) {
      for (final item in rawTokens) {
        if (item is Map<String, dynamic>) {
          tokens.add(TokenItem.fromJson(item));
        } else if (item is Map) {
          tokens.add(TokenItem.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    return LineItem(
      id: (json['id'] as String?) ?? '',
      startMs: clampedStart,
      endMs: clampedEnd,
      original: (json['original'] as String?) ?? '',
      translationNatural: (json['translation_natural'] as String?) ?? '',
      translationLiteral: (json['translation_literal'] as String?) ?? '',
      grammarNotes: List.unmodifiable(grammar),
      ttsFile: ((json['tts_file'] as String?) ?? '').trim(),
      tokens: List.unmodifiable(tokens),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'start_ms': startMs,
        'end_ms': endMs,
        'original': original,
        'translation_natural': translationNatural,
        'translation_literal': translationLiteral,
        'grammar_notes': grammarNotes,
        'tts_file': ttsFile,
        'tokens': tokens.map((t) => t.toJson()).toList(),
      };
}

class VocabItem {
  final String lemma;
  final String reading;
  final String pos;
  final String meaningInContext;
  final String ttsFile;

  const VocabItem({
    required this.lemma,
    required this.reading,
    this.pos = '',
    this.meaningInContext = '',
    this.ttsFile = '',
  });

  bool get hasTts => ttsFile.trim().isNotEmpty;

  factory VocabItem.fromJson(Map<String, dynamic> json) {
    return VocabItem(
      lemma: (json['lemma'] as String?) ?? '',
      reading: (json['reading'] as String?) ?? '',
      pos: (json['pos'] as String?) ?? '',
      meaningInContext: (json['meaning_in_context'] as String?) ?? '',
      ttsFile: ((json['tts_file'] as String?) ?? '').trim(),
    );
  }

  Map<String, dynamic> toJson() => {
        'lemma': lemma,
        'reading': reading,
        'pos': pos,
        'meaning_in_context': meaningInContext,
        'tts_file': ttsFile,
      };
}

class SongData {
  final int schemaVersion;
  final String songId;
  final SongMeta meta;
  final List<LineItem> lines;
  final Map<String, VocabItem> vocab;

  const SongData({
    this.schemaVersion = 1,
    required this.songId,
    required this.meta,
    this.lines = const [],
    this.vocab = const {},
  });

  SongData copyWith({
    int? schemaVersion,
    String? songId,
    SongMeta? meta,
    List<LineItem>? lines,
    Map<String, VocabItem>? vocab,
  }) {
    return SongData(
      schemaVersion: schemaVersion ?? this.schemaVersion,
      songId: songId ?? this.songId,
      meta: meta ?? this.meta,
      lines: lines ?? this.lines,
      vocab: vocab ?? this.vocab,
    );
  }

  factory SongData.fromJson(Map<String, dynamic> json) {
    final rawMeta = json['meta'];
    final metaMap = rawMeta is Map<String, dynamic>
        ? rawMeta
        : rawMeta is Map
            ? Map<String, dynamic>.from(rawMeta)
            : <String, dynamic>{};

    final rawLines = json['lines'];
    final lines = <LineItem>[];
    if (rawLines is List) {
      for (final item in rawLines) {
        if (item is Map<String, dynamic>) {
          lines.add(LineItem.fromJson(item));
        } else if (item is Map) {
          lines.add(LineItem.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    final rawVocab = json['vocab'];
    final vocab = <String, VocabItem>{};
    if (rawVocab is Map) {
      rawVocab.forEach((key, value) {
        if (key is String && value is Map) {
          vocab[key] = VocabItem.fromJson(Map<String, dynamic>.from(value));
        }
      });
    }

    return SongData(
      schemaVersion: (json['schema_version'] as num?)?.toInt() ?? 1,
      songId: (json['song_id'] as String?) ?? '',
      meta: SongMeta.fromJson(metaMap),
      lines: List.unmodifiable(lines),
      vocab: Map.unmodifiable(vocab),
    );
  }

  Map<String, dynamic> toJson() => {
        'schema_version': schemaVersion,
        'song_id': songId,
        'meta': meta.toJson(),
        'lines': lines.map((l) => l.toJson()).toList(),
        'vocab': vocab.map((k, v) => MapEntry(k, v.toJson())),
      };
}
