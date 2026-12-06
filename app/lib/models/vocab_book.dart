/// 跨歌曲全局生词本数据模型，严格对齐 SPEC.md 3.1 `user_data/vocab_book.json`。
/// 支持软删除墓碑（`deleted: true`）与基于 UTC 时间戳的逐条双向合并，
/// 确保电脑端与手机端局域网同步或离线备份导入时删词不会复活。

class VocabBookEntry {
  final String id;
  final String songId;
  final String songTitle;
  final String surface;
  final String lemma;
  final String reading;
  final String romaji;
  final String pos;
  final String meaningInContext;
  final String lineId;
  final String lineOriginal;
  final String ttsFile;
  final String updatedAt;
  final bool deleted;

  const VocabBookEntry({
    required this.id,
    required this.songId,
    required this.songTitle,
    required this.surface,
    this.lemma = '',
    this.reading = '',
    this.romaji = '',
    this.pos = '',
    this.meaningInContext = '',
    this.lineId = '',
    this.lineOriginal = '',
    this.ttsFile = '',
    required this.updatedAt,
    this.deleted = false,
  });

  /// 根据歌曲 ID、表层词形与读音构造稳定唯一键。
  static String buildId({
    required String songId,
    required String surface,
    required String reading,
  }) {
    return '${songId.trim()}::${surface.trim()}::${reading.trim()}';
  }

  VocabBookEntry copyWith({
    String? id,
    String? songId,
    String? songTitle,
    String? surface,
    String? lemma,
    String? reading,
    String? romaji,
    String? pos,
    String? meaningInContext,
    String? lineId,
    String? lineOriginal,
    String? ttsFile,
    String? updatedAt,
    bool? deleted,
  }) {
    return VocabBookEntry(
      id: id ?? this.id,
      songId: songId ?? this.songId,
      songTitle: songTitle ?? this.songTitle,
      surface: surface ?? this.surface,
      lemma: lemma ?? this.lemma,
      reading: reading ?? this.reading,
      romaji: romaji ?? this.romaji,
      pos: pos ?? this.pos,
      meaningInContext: meaningInContext ?? this.meaningInContext,
      lineId: lineId ?? this.lineId,
      lineOriginal: lineOriginal ?? this.lineOriginal,
      ttsFile: ttsFile ?? this.ttsFile,
      updatedAt: updatedAt ?? this.updatedAt,
      deleted: deleted ?? this.deleted,
    );
  }

  factory VocabBookEntry.fromJson(Map<String, dynamic> json) {
    final songId = (json['song_id'] as String?) ?? '';
    final surface = (json['surface'] as String?) ?? '';
    final reading = (json['reading'] as String?) ?? '';
    final rawId = ((json['id'] as String?) ?? '').trim();
    final id = rawId.isNotEmpty
        ? rawId
        : buildId(songId: songId, surface: surface, reading: reading);
    final rawUpdatedAt = ((json['updated_at'] as String?) ?? '').trim();

    return VocabBookEntry(
      id: id,
      songId: songId,
      songTitle: (json['song_title'] as String?) ?? '',
      surface: surface,
      lemma: (json['lemma'] as String?) ?? '',
      reading: reading,
      romaji: (json['romaji'] as String?) ?? '',
      pos: (json['pos'] as String?) ?? '',
      meaningInContext: (json['meaning_in_context'] as String?) ?? '',
      lineId: (json['line_id'] as String?) ?? '',
      lineOriginal: (json['line_original'] as String?) ?? '',
      ttsFile: (json['tts_file'] as String?) ?? '',
      updatedAt: rawUpdatedAt.isNotEmpty ? rawUpdatedAt : VocabBook.utcNowIso(),
      deleted: (json['deleted'] as bool?) ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'song_id': songId,
        'song_title': songTitle,
        'surface': surface,
        'lemma': lemma,
        'reading': reading,
        'romaji': romaji,
        'pos': pos,
        'meaning_in_context': meaningInContext,
        'line_id': lineId,
        'line_original': lineOriginal,
        'tts_file': ttsFile,
        'updated_at': updatedAt,
        'deleted': deleted,
      };
}

class VocabBook {
  final int schemaVersion;
  final String updatedAt;
  final List<VocabBookEntry> entries;

  const VocabBook({
    this.schemaVersion = 1,
    required this.updatedAt,
    this.entries = const [],
  });

  static String utcNowIso() => DateTime.now().toUtc().toIso8601String();

  factory VocabBook.empty() {
    return VocabBook(
      schemaVersion: 1,
      updatedAt: utcNowIso(),
      entries: const [],
    );
  }

  /// 当前所有未软删除的有效生词条目。
  List<VocabBookEntry> get activeEntries =>
      entries.where((e) => !e.deleted).toList(growable: false);

  /// 判断指定词条当前是否处于有效收藏态。
  bool containsActive(String entryId) =>
      entries.any((e) => e.id == entryId && !e.deleted);

  VocabBook copyWith({
    int? schemaVersion,
    String? updatedAt,
    List<VocabBookEntry>? entries,
  }) {
    return VocabBook(
      schemaVersion: schemaVersion ?? this.schemaVersion,
      updatedAt: updatedAt ?? this.updatedAt,
      entries: entries != null ? List.unmodifiable(entries) : this.entries,
    );
  }

  /// 新增或覆盖同 `id` 词条：若已存在则原地替换，否则插入首位，并刷新生词本 `updatedAt`。
  VocabBook upsertEntry(VocabBookEntry entry) {
    final now = utcNowIso();
    final normalizedEntry = entry.updatedAt.trim().isEmpty
        ? entry.copyWith(updatedAt: now)
        : entry;
    final next = List<VocabBookEntry>.from(entries);
    final idx = next.indexWhere((e) => e.id == normalizedEntry.id);
    if (idx >= 0) {
      next[idx] = normalizedEntry;
    } else {
      next.insert(0, normalizedEntry);
    }
    return VocabBook(
      schemaVersion: schemaVersion,
      updatedAt: now,
      entries: List.unmodifiable(next),
    );
  }

  /// 软删除指定词条（保留墓碑记录以便双端同步传播删除操作）。
  VocabBook softDelete(String entryId) {
    final idx = entries.indexWhere((e) => e.id == entryId);
    if (idx < 0) return this;
    final now = utcNowIso();
    final next = List<VocabBookEntry>.from(entries);
    next[idx] = next[idx].copyWith(deleted: true, updatedAt: now);
    return VocabBook(
      schemaVersion: schemaVersion,
      updatedAt: now,
      entries: List.unmodifiable(next),
    );
  }

  factory VocabBook.fromJson(Map<String, dynamic> json) {
    final parsedEntries = <VocabBookEntry>[];
    final rawEntries = json['entries'];
    if (rawEntries is List) {
      for (final item in rawEntries) {
        if (item is Map) {
          parsedEntries.add(
            VocabBookEntry.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final rawUpdatedAt = ((json['updated_at'] as String?) ?? '').trim();
    return VocabBook(
      schemaVersion: (json['schema_version'] as num?)?.toInt() ?? 1,
      updatedAt: rawUpdatedAt.isNotEmpty ? rawUpdatedAt : utcNowIso(),
      entries: List.unmodifiable(parsedEntries),
    );
  }

  Map<String, dynamic> toJson() => {
        'schema_version': schemaVersion,
        'updated_at': updatedAt,
        'entries': entries.map((e) => e.toJson()).toList(),
      };

  /// 按 `entry.id` 逐条比较 UTC `updatedAt` 双向合并生词本（软删除墓碑同样参与比较）。
  static ({VocabBook merged, int updatedFromIncoming, int localNewerCount})
      merge(VocabBook local, VocabBook incoming) {
    final localById = <String, VocabBookEntry>{
      for (final e in local.entries) e.id: e,
    };
    final incomingById = <String, VocabBookEntry>{
      for (final e in incoming.entries) e.id: e,
    };

    final mergedById = <String, VocabBookEntry>{
      for (final e in local.entries) e.id: e,
    };

    var updatedFromIncoming = 0;
    var localNewerCount = 0;

    for (final inc in incoming.entries) {
      final loc = localById[inc.id];
      if (loc == null) {
        mergedById[inc.id] = inc;
        updatedFromIncoming++;
      } else if (_isTimestampNewer(inc.updatedAt, loc.updatedAt)) {
        mergedById[inc.id] = inc;
        updatedFromIncoming++;
      } else if (_isTimestampNewer(loc.updatedAt, inc.updatedAt)) {
        localNewerCount++;
      }
    }

    for (final loc in local.entries) {
      if (!incomingById.containsKey(loc.id)) {
        localNewerCount++;
      }
    }

    final mergedList = mergedById.values.toList()
      ..sort((a, b) => _compareTimestampsDesc(a.updatedAt, b.updatedAt));

    var latestUpdatedAt = local.updatedAt;
    if (_isTimestampNewer(incoming.updatedAt, latestUpdatedAt)) {
      latestUpdatedAt = incoming.updatedAt;
    }
    for (final entry in mergedList) {
      if (_isTimestampNewer(entry.updatedAt, latestUpdatedAt)) {
        latestUpdatedAt = entry.updatedAt;
      }
    }
    if (latestUpdatedAt.trim().isEmpty) {
      latestUpdatedAt = utcNowIso();
    }

    final merged = VocabBook(
      schemaVersion: local.schemaVersion >= incoming.schemaVersion
          ? local.schemaVersion
          : incoming.schemaVersion,
      updatedAt: latestUpdatedAt,
      entries: List.unmodifiable(mergedList),
    );

    return (
      merged: merged,
      updatedFromIncoming: updatedFromIncoming,
      localNewerCount: localNewerCount,
    );
  }

  static bool _isTimestampNewer(String candidateRaw, String baselineRaw) {
    final candidate = candidateRaw.trim();
    final baseline = baselineRaw.trim();
    if (candidate.isEmpty) return false;
    if (baseline.isEmpty) return true;

    final cDt = DateTime.tryParse(candidate);
    final bDt = DateTime.tryParse(baseline);
    if (cDt != null && bDt != null) {
      return cDt.toUtc().microsecondsSinceEpoch >
          bDt.toUtc().microsecondsSinceEpoch;
    }
    return candidate.compareTo(baseline) > 0;
  }

  static int _compareTimestampsDesc(String aRaw, String bRaw) {
    if (_isTimestampNewer(aRaw, bRaw)) return -1;
    if (_isTimestampNewer(bRaw, aRaw)) return 1;
    return 0;
  }
}
