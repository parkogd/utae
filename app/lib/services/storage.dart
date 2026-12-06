import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/engine_config.dart';
import '../models/library_index.dart';
import '../models/song_data.dart';
import '../models/user_notes.dart';
import '../models/vocab_book.dart';

/// 加载后的本地歌曲上下文（包含只读歌曲目录绝对路径与有效音频路径）。
class LoadedSongBundle {
  final SongData songData;
  final String songDirPath;
  final UserNotes userNotes;

  const LoadedSongBundle({
    required this.songData,
    required this.songDirPath,
    required this.userNotes,
  });

  String get vocalsPath => p.join(songDirPath, 'vocals.opus');
  String get instrumentalPath => p.join(songDirPath, 'instrumental.opus');
  String get originalPath => p.join(songDirPath, 'original.opus');
  String get coverPath => p.join(songDirPath, 'cover.jpg');

  /// 解析相对 tts 路径（如 `tts/v_001.opus`），仅当非空、安全且磁盘实际存在时返回绝对路径。
  String? resolveExistingTtsPath(String relativeTtsFile) {
    final trimmed = relativeTtsFile.trim();
    if (trimmed.isEmpty) return null;
    final normalizedRel = trimmed.replaceAll('\\', '/');
    if (normalizedRel.startsWith('/') || normalizedRel.contains('..')) {
      return null;
    }
    final candidate = p.normalize(p.join(songDirPath, normalizedRel));
    if (!p.isWithin(p.normalize(songDirPath), candidate)) {
      return null;
    }
    final file = File(candidate);
    if (!file.existsSync() || file.lengthSync() <= 0) {
      return null;
    }
    return candidate;
  }
}

class UtaePackageException implements Exception {
  final String message;
  const UtaePackageException(this.message);

  @override
  String toString() => message;
}

/// 批量笔记合并结果摘要（供离线导入与局域网双向同步复用）。
class NotesMergeSummary {
  final int updatedCount;
  final int skippedCount;

  /// 所有本地严格更新于传入（或传入未包含）的笔记，供局域网同步双向回传。
  final Map<String, UserNotes> newerLocalNotes;

  const NotesMergeSummary({
    required this.updatedCount,
    required this.skippedCount,
    this.newerLocalNotes = const {},
  });
}

/// 离线笔记备份结果摘要。
class NotesBackupSummary {
  final String filePath;
  final int noteCount;
  final String exportedAt;

  const NotesBackupSummary({
    required this.filePath,
    required this.noteCount,
    required this.exportedAt,
  });
}

/// 外部数据目录（Utae_Data）管理服务：
/// - 严格遵守动静分离：`songs/` 仅在导入 `.utae` 时写入，日常练唱绝不修改；
///   所有个人偏好与手动对轴均写入 `user_data/notes/{song_id}.json`。
/// - Windows 端通过 SharedPreferences 持久化用户自定义外部目录，绝不写死 C 盘。
/// - Android 端默认使用应用私有文档目录下的 `Utae_Data/`，支持离线导入 `.utae`。
class StorageService {
  static const String _prefDataDirKey = 'utae_external_data_dir';

  String? _dataDir;

  StorageService({String? initialDataDir}) : _dataDir = initialDataDir;

  String? get dataDir => _dataDir;
  bool get hasConfiguredDataDir =>
      _dataDir != null && _dataDir!.trim().isNotEmpty;

  /// 推荐非 C 盘的默认外部数据目录（不改变 [initDataDir] 行为，严禁写死 C 盘）。
  String? suggestDefaultDataDir({String? executablePathOverride}) {
    if (!Platform.isWindows) return null;

    final exePath =
        (executablePathOverride ?? Platform.resolvedExecutable).trim();
    final driveMatch = RegExp(r'^([a-zA-Z]):').firstMatch(exePath);
    final driveLetter = driveMatch?.group(1)?.toUpperCase();
    if (driveLetter != null &&
        driveLetter != 'C' &&
        Directory('$driveLetter:\\').existsSync()) {
      return '$driveLetter:\\Utae_Data';
    }

    for (final letter in const ['D', 'E', 'F', 'G']) {
      if (Directory('$letter:\\').existsSync()) {
        return '$letter:\\Utae_Data';
      }
    }
    return null;
  }

  /// 初始化数据目录：
  /// - 若已通过构造函数指定（如单测），直接返回；
  /// - Windows：读取上次保存的外部目录（若不存在或未配置，返回 null 交由 UI 引导用户选择）；
  /// - Android：默认创建并返回 `<appDocumentsDir>/Utae_Data`。
  Future<String?> initDataDir() async {
    if (_dataDir != null && _dataDir!.isNotEmpty) {
      await _ensureSubDirs(_dataDir!);
      return _dataDir;
    }

    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_prefDataDirKey);
    if (saved != null && saved.trim().isNotEmpty && Directory(saved).existsSync()) {
      _dataDir = saved;
      await _ensureSubDirs(_dataDir!);
      return _dataDir;
    }

    if (Platform.isAndroid) {
      final docDir = await getApplicationDocumentsDirectory();
      final defaultDir = p.join(docDir.path, 'Utae_Data');
      await Directory(defaultDir).create(recursive: true);
      await _ensureSubDirs(defaultDir);
      _dataDir = defaultDir;
      await prefs.setString(_prefDataDirKey, defaultDir);
      return _dataDir;
    }

    // Windows 首次启动不写死路径，返回 null 由曲库页引导选择外部目录
    return null;
  }

  /// 设置并持久化外部 Utae_Data 目录（Windows 切换目录 / 首次引导）。
  Future<void> setDataDir(String path) async {
    final normalized = p.normalize(path.trim());
    final dir = Directory(normalized);
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    await _ensureSubDirs(normalized);
    _dataDir = normalized;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefDataDirKey, normalized);
    } catch (_) {
      // 单测环境无 SharedPreferences 插件时忽略
    }
  }

  Future<void> _ensureSubDirs(String root) async {
    await Directory(p.join(root, 'songs')).create(recursive: true);
    await Directory(p.join(root, 'user_data', 'notes')).create(recursive: true);
  }

  String _requireDataDir() {
    final dir = _dataDir;
    if (dir == null || dir.isEmpty) {
      throw StateError('尚未配置 Utae_Data 数据目录');
    }
    return dir;
  }

  String songDirPath(String songId) =>
      p.join(_requireDataDir(), 'songs', songId);

  String coverPathFor(String songId, {String coverFile = 'cover.jpg'}) =>
      p.join(songDirPath(songId), coverFile);

  String _notesFilePath(String songId) =>
      p.join(_requireDataDir(), 'user_data', 'notes', '$songId.json');

  String _vocabBookPath() =>
      p.join(_requireDataDir(), 'user_data', 'vocab_book.json');

  String _libraryIndexPath() =>
      p.join(_requireDataDir(), 'library_index.json');

  String get configFilePath => p.join(_requireDataDir(), 'config.json');

  String get modelsDirPath => p.join(_requireDataDir(), 'models');

  /// 读取 `{data_dir}/config.json`；文件缺失时返回与引擎一致的安全默认值。
  Future<EngineConfigModel> loadEngineConfig() async {
    final file = File(configFilePath);
    if (!file.existsSync()) {
      return EngineConfigModel.defaults();
    }
    final raw = await file.readAsString(encoding: utf8);
    if (raw.trim().isEmpty) {
      return EngineConfigModel.defaults();
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('config.json 根节点必须为 JSON 对象');
    }
    return EngineConfigModel.fromJson(decoded);
  }

  /// 无损保存 `{data_dir}/config.json`：先读后深度合并保留所有未知键与高级字段，再原子替换。
  Future<void> saveEngineConfig(EngineConfigModel config) async {
    final targetPath = configFilePath;
    var existing = <String, dynamic>{};
    final file = File(targetPath);
    if (file.existsSync()) {
      try {
        final raw = await file.readAsString(encoding: utf8);
        if (raw.trim().isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            existing = decoded;
          }
        }
      } catch (_) {
        existing = <String, dynamic>{};
      }
    }
    final merged = config.toMergedJson(existing);
    const encoder = JsonEncoder.withIndent('  ');
    await _atomicWriteText(targetPath, '${encoder.convert(merged)}\n');
  }

  /// 统计 `{data_dir}/models/` 当前磁盘占用字节数（目录不存在时返回 0）。
  Future<int> calculateModelsDirSizeBytes() async {
    final dir = Directory(modelsDirPath);
    if (!dir.existsSync()) return 0;
    var total = 0;
    try {
      await for (final entity
          in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {
            // 忽略并发删除或无权限读取的单个文件
          }
        }
      }
    } catch (_) {
      return total;
    }
    return total;
  }

  /// 探测歌曲目录磁盘上的实际音轨文件，兼容 M1 旧包缺省 `audio_mode` 的情况。
  String detectAudioModeOnDisk(String dirPath, String fallbackMode) {
    final hasVocals = File(p.join(dirPath, 'vocals.opus')).existsSync();
    final hasInst = File(p.join(dirPath, 'instrumental.opus')).existsSync();
    final hasOriginal = File(p.join(dirPath, 'original.opus')).existsSync();
    if (hasVocals && hasInst) return 'dual';
    if (hasOriginal && !hasVocals) return 'single';
    return fallbackMode == 'single' ? 'single' : 'dual';
  }

  /// 读取曲库列表：优先读取 library_index.json，同时扫描 songs/ 补齐未入索引或修正磁盘音轨模式。
  Future<List<LibraryIndexEntry>> loadLibrary() async {
    final root = _requireDataDir();
    final songsRoot = Directory(p.join(root, 'songs'));
    if (!songsRoot.existsSync()) {
      return const [];
    }

    final indexedMap = <String, LibraryIndexEntry>{};
    final indexFile = File(_libraryIndexPath());
    if (indexFile.existsSync()) {
      try {
        final raw = await indexFile.readAsString(encoding: utf8);
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          final index = LibraryIndex.fromJson(decoded);
          for (final entry in index.songs) {
            if (entry.songId.isNotEmpty) {
              indexedMap[entry.songId] = entry;
            }
          }
        }
      } catch (_) {
        // 索引损坏时降级为直接扫描 songs/ 目录
      }
    }

    final result = <LibraryIndexEntry>[];
    final seenIds = <String>{};

    // 先按索引顺序验证磁盘存在性并修正 audio_mode
    for (final entry in indexedMap.values) {
      final dir = Directory(p.join(songsRoot.path, entry.songId));
      final dataFile = File(p.join(dir.path, 'song_data.json'));
      if (!dir.existsSync() || !dataFile.existsSync()) continue;
      final detectedMode = detectAudioModeOnDisk(dir.path, entry.audioMode);
      result.add(entry.copyWith(audioMode: detectedMode));
      seenIds.add(entry.songId);
    }

    // 再扫描 songs/ 中未出现在索引里的目录
    await for (final entity in songsRoot.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final folderName = p.basename(entity.path);
      if (folderName.startsWith('.')) continue;
      final dataFile = File(p.join(entity.path, 'song_data.json'));
      if (!dataFile.existsSync()) continue;
      try {
        final song = await _readSongDataFile(dataFile, entity.path);
        if (seenIds.contains(song.songId)) continue;
        result.add(LibraryIndexEntry.fromSongData(song));
        seenIds.add(song.songId);
      } catch (_) {
        // 跳过损坏目录，不阻塞其他歌曲加载
      }
    }

    return result;
  }

  Future<SongData> _readSongDataFile(File dataFile, String dirPath) async {
    final raw = await dataFile.readAsString(encoding: utf8);
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('song_data.json 根节点必须为 JSON 对象');
    }
    final parsed = SongData.fromJson(decoded);
    final detectedMode = detectAudioModeOnDisk(dirPath, parsed.meta.audioMode);
    if (detectedMode != parsed.meta.audioMode) {
      return parsed.copyWith(
        meta: parsed.meta.copyWith(audioMode: detectedMode),
      );
    }
    return parsed;
  }

  /// 加载完整歌曲数据与对应个人笔记。
  Future<LoadedSongBundle> loadSongBundle(String songId) async {
    final dirPath = songDirPath(songId);
    final dataFile = File(p.join(dirPath, 'song_data.json'));
    if (!dataFile.existsSync()) {
      throw FileSystemException('找不到 song_data.json', dataFile.path);
    }
    final songData = await _readSongDataFile(dataFile, dirPath);
    final notes = await loadUserNotes(songData.songId);
    return LoadedSongBundle(
      songData: songData,
      songDirPath: dirPath,
      userNotes: notes,
    );
  }

  /// 读取单曲个人学习记录；若尚无记录则返回默认空记录。
  Future<UserNotes> loadUserNotes(String songId) async {
    final file = File(_notesFilePath(songId));
    if (!file.existsSync()) {
      return UserNotes.empty(songId);
    }
    try {
      final raw = await file.readAsString(encoding: utf8);
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return UserNotes.fromJson(decoded);
      }
    } catch (_) {
      // 笔记文件异常时回退为空记录，避免崩溃
    }
    return UserNotes.empty(songId);
  }

  /// 原子持久化单曲个人学习记录到 `user_data/notes/{song_id}.json`。
  /// [preserveUpdatedAt] 为 true 时保留原有时间戳（用于同步/备份合并，避免覆盖真实修改时间）。
  Future<void> saveUserNotes(
    UserNotes notes, {
    bool preserveUpdatedAt = false,
  }) async {
    final targetPath = _notesFilePath(notes.songId);
    final updated = preserveUpdatedAt && notes.updatedAt.trim().isNotEmpty
        ? notes
        : notes.copyWith(updatedAt: UserNotes.utcNowIso());
    const encoder = JsonEncoder.withIndent('  ');
    await _atomicWriteText(targetPath, '${encoder.convert(updated.toJson())}\n');
  }

  /// 扫描 `{dataDir}/user_data/notes/*.json`，批量读取全部合法个人笔记（损坏文件容错跳过）。
  Future<Map<String, UserNotes>> loadAllUserNotes() async {
    final notesDir = Directory(p.join(_requireDataDir(), 'user_data', 'notes'));
    if (!notesDir.existsSync()) {
      return const {};
    }
    final result = <String, UserNotes>{};
    await for (final entity in notesDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.') || !name.endsWith('.json')) continue;
      try {
        final raw = await entity.readAsString(encoding: utf8);
        if (raw.trim().isEmpty) continue;
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) continue;
        var note = UserNotes.fromJson(decoded);
        final fallbackId = name.substring(0, name.length - 5);
        final songId = note.songId.trim().isNotEmpty ? note.songId.trim() : fallbackId;
        if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(songId)) continue;
        if (note.songId != songId) {
          note = note.copyWith(songId: songId, updatedAt: note.updatedAt);
        }
        result[songId] = note;
      } catch (_) {
        // 单个笔记文件损坏时容错跳过，不阻塞其他笔记读取
      }
    }
    return result;
  }

  /// 判断传入笔记是否严格新于本地笔记（基于 `updatedAt` UTC 毫秒比较，解析失败时按字典序回退）。
  static bool isIncomingNoteNewer(UserNotes incoming, UserNotes? local) {
    if (local == null) return true;
    final incomingRaw = incoming.updatedAt.trim();
    final localRaw = local.updatedAt.trim();
    if (incomingRaw.isEmpty) return false;
    if (localRaw.isEmpty) return true;

    final incomingDt = DateTime.tryParse(incomingRaw);
    final localDt = DateTime.tryParse(localRaw);
    if (incomingDt != null && localDt != null) {
      return incomingDt.toUtc().millisecondsSinceEpoch >
          localDt.toUtc().millisecondsSinceEpoch;
    }
    return incomingRaw.compareTo(localRaw) > 0;
  }

  /// 按 `updatedAt` 智能双向合并传入笔记：
  /// - 本地不存在或传入更晚 → 原子写入本地（保留原 `updatedAt`），计入 `updatedCount`；
  /// - 否则保留本地，计入 `skippedCount`；
  /// - 同时收集所有「本地严格更新于传入，或传入未包含」的笔记返回，供局域网同步回传。
  Future<NotesMergeSummary> mergeIncomingNotes(
    Map<String, UserNotes> incoming,
  ) async {
    final localNotes = Map<String, UserNotes>.from(await loadAllUserNotes());
    var updatedCount = 0;
    var skippedCount = 0;
    final newerLocalNotes = <String, UserNotes>{};

    for (final entry in incoming.entries) {
      final songId = entry.key.trim();
      if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(songId)) {
        skippedCount++;
        continue;
      }
      final note = entry.value.songId == songId
          ? entry.value
          : entry.value.copyWith(
              songId: songId,
              updatedAt: entry.value.updatedAt,
            );
      final local = localNotes[songId];
      if (isIncomingNoteNewer(note, local)) {
        await saveUserNotes(note, preserveUpdatedAt: true);
        localNotes[songId] = note;
        updatedCount++;
      } else {
        skippedCount++;
        if (local != null && isIncomingNoteNewer(local, note)) {
          newerLocalNotes[songId] = local;
        }
      }
    }

    for (final entry in localNotes.entries) {
      if (!incoming.containsKey(entry.key)) {
        newerLocalNotes[entry.key] = entry.value;
      }
    }

    return NotesMergeSummary(
      updatedCount: updatedCount,
      skippedCount: skippedCount,
      newerLocalNotes: Map.unmodifiable(newerLocalNotes),
    );
  }

  /// 读取跨歌曲全局生词本（`user_data/vocab_book.json`）；缺失或损坏时回退空生词本。
  Future<VocabBook> loadVocabBook() async {
    final file = File(_vocabBookPath());
    if (!file.existsSync()) {
      return VocabBook.empty();
    }
    try {
      final raw = await file.readAsString(encoding: utf8);
      if (raw.trim().isEmpty) {
        return VocabBook.empty();
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return VocabBook.fromJson(decoded);
      }
    } catch (_) {
      // 生词本文件异常时回退为空，避免崩溃
    }
    return VocabBook.empty();
  }

  /// 原子持久化跨歌曲全局生词本到 `user_data/vocab_book.json`。
  Future<void> saveVocabBook(
    VocabBook book, {
    bool preserveUpdatedAt = false,
  }) async {
    final targetPath = _vocabBookPath();
    final updated = preserveUpdatedAt && book.updatedAt.trim().isNotEmpty
        ? book
        : book.copyWith(updatedAt: VocabBook.utcNowIso());
    const encoder = JsonEncoder.withIndent('  ');
    await _atomicWriteText(targetPath, '${encoder.convert(updated.toJson())}\n');
  }

  /// 与本地生词本按 `updatedAt` 逐条双向合并；若产生更新则原子落盘。
  Future<({VocabBook merged, int updatedFromIncoming})> mergeIncomingVocabBook(
    VocabBook incoming,
  ) async {
    final local = await loadVocabBook();
    final result = VocabBook.merge(local, incoming);
    if (result.updatedFromIncoming > 0) {
      await saveVocabBook(result.merged, preserveUpdatedAt: true);
    }
    return (
      merged: result.merged,
      updatedFromIncoming: result.updatedFromIncoming,
    );
  }

  /// 导出全部本地笔记与全局生词本为标准离线备份 JSON（原子落盘）。
  Future<File> exportNotesBackup(String outputFilePath) async {
    final notes = await loadAllUserNotes();
    final vocabBook = await loadVocabBook();
    final exportedAt = DateTime.now().toUtc().toIso8601String();
    final payload = <String, dynamic>{
      'schema_version': 1,
      'app': 'utae',
      'exported_at': exportedAt,
      'notes': notes.map((songId, note) => MapEntry(songId, note.toJson())),
      'vocab_book': vocabBook.toJson(),
    };
    const encoder = JsonEncoder.withIndent('  ');
    await _atomicWriteText(outputFilePath, '${encoder.convert(payload)}\n');
    return File(outputFilePath);
  }

  /// 导入离线笔记备份 JSON，并按 `updatedAt` 智能合并（绝不粗暴覆盖本地更新的笔记；兼容不含 `vocab_book` 的旧备份）。
  Future<NotesMergeSummary> importNotesBackup(String inputFilePath) async {
    final file = File(inputFilePath);
    if (!file.existsSync()) {
      throw FileSystemException('找不到笔记备份文件', inputFilePath);
    }
    final raw = await file.readAsString(encoding: utf8);
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('笔记备份文件格式无效：根节点必须为 JSON 对象');
    }
    final rawNotes = decoded['notes'];
    if (rawNotes is! Map) {
      throw const FormatException('笔记备份文件格式无效：缺少 notes 对象');
    }

    final incoming = <String, UserNotes>{};
    rawNotes.forEach((key, value) {
      if (key is String && value is Map) {
        final noteMap = Map<String, dynamic>.from(value);
        var note = UserNotes.fromJson(noteMap);
        if (note.songId.trim().isEmpty) {
          note = note.copyWith(songId: key, updatedAt: note.updatedAt);
        }
        incoming[key] = note;
      }
    });

    final rawVocabBook = decoded['vocab_book'];
    if (rawVocabBook is Map) {
      final incomingVocab = VocabBook.fromJson(
        Map<String, dynamic>.from(rawVocabBook),
      );
      await mergeIncomingVocabBook(incomingVocab);
    }

    return mergeIncomingNotes(incoming);
  }

  /// 将单首歌曲目录打包为标准单文件 `.utae` (ZIP)，原子写入至 [outputFilePath]。
  Future<File> exportSongAsUtae(String songId, String outputFilePath) async {
    final safeId = songId.trim();
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(safeId)) {
      throw UtaePackageException('非法的 song_id：$songId');
    }
    final dirPath = songDirPath(safeId);
    final dir = Directory(dirPath);
    final dataFile = File(p.join(dirPath, 'song_data.json'));
    if (!dir.existsSync() || !dataFile.existsSync()) {
      throw UtaePackageException('找不到歌曲目录或 song_data.json：$safeId');
    }

    final archive = Archive();
    final baseNorm = p.normalize(dir.absolute.path);
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final fileName = p.basename(entity.path);
      if (fileName.startsWith('.')) continue;
      final absPath = p.normalize(entity.absolute.path);
      if (!p.isWithin(baseNorm, absPath)) continue;
      final relPath = p.relative(absPath, from: baseNorm).replaceAll('\\', '/');
      final bytes = await entity.readAsBytes();
      archive.addFile(ArchiveFile(relPath, bytes.length, bytes));
    }

    final encoded = ZipEncoder().encode(archive);
    if (encoded == null) {
      throw UtaePackageException('打包 .utae 压缩包失败：$safeId');
    }

    final target = File(outputFilePath);
    await target.parent.create(recursive: true);
    final tmp = File('$outputFilePath.tmp');
    await tmp.writeAsBytes(encoded, flush: true);
    if (target.existsSync()) {
      await target.delete();
    }
    await tmp.rename(target.path);
    return target;
  }

  /// [importUtaeFile] 的简短别名，便于同步客户端等调用方使用。
  Future<SongData> importUtae(String utaeFilePath) =>
      importUtaeFile(utaeFilePath);

  /// 校验并安全解包单文件 `.utae` (ZIP) 至 `{data_dir}/songs/{song_id}/`，防路径穿越（Zip Slip）。
  Future<SongData> importUtaeFile(String utaeFilePath) async {
    final root = _requireDataDir();
    final zipFile = File(utaeFilePath);
    if (!zipFile.existsSync()) {
      throw UtaePackageException('.utae 文件不存在：$utaeFilePath');
    }

    final bytes = await zipFile.readAsBytes();
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw UtaePackageException('无法解析 .utae 压缩包：$e');
    }

    // 1. 先检查所有条目的路径安全性并定位 song_data.json
    ArchiveFile? songDataEntry;
    final entryNames = <String>{};

    for (final entry in archive.files) {
      final safeRel = _validateAndNormalizeZipEntryName(entry.name);
      if (entry.isFile) {
        entryNames.add(safeRel);
        if (safeRel == 'song_data.json') {
          songDataEntry = entry;
        }
      }
    }

    if (songDataEntry == null) {
      throw const UtaePackageException('无效的 .utae 包：缺少 song_data.json');
    }

    final SongData songData;
    try {
      final jsonStr = utf8.decode(songDataEntry.content as List<int>);
      final decoded = jsonDecode(jsonStr);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('song_data.json 根节点不是对象');
      }
      songData = SongData.fromJson(decoded);
    } catch (e) {
      throw UtaePackageException('无效的 song_data.json：$e');
    }

    if (songData.songId.trim().isEmpty ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(songData.songId)) {
      throw UtaePackageException('非法的 song_id：${songData.songId}');
    }

    // 2. 校验单轨/双轨音频文件完整性
    final hasOriginal = entryNames.contains('original.opus');
    final hasVocals = entryNames.contains('vocals.opus');
    final hasInst = entryNames.contains('instrumental.opus');

    if (songData.meta.isSingleTrack) {
      if (!hasOriginal) {
        throw const UtaePackageException('无效的单轨 .utae 包：缺少 original.opus');
      }
    } else {
      if ((!hasVocals || !hasInst) && !hasOriginal) {
        throw const UtaePackageException(
          '无效的双轨 .utae 包：缺少 vocals.opus 或 instrumental.opus',
        );
      }
    }

    // 3. 安全解包至临时 staging 目录，最后原子替换目标目录
    final songsRoot = Directory(p.join(root, 'songs'));
    await songsRoot.create(recursive: true);
    final stagingDir =
        Directory(p.join(songsRoot.path, '.import_${songData.songId}'));
    if (stagingDir.existsSync()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    final stagingNorm = p.normalize(stagingDir.absolute.path);
    final targetDir = Directory(p.join(songsRoot.path, songData.songId));

    try {
      for (final entry in archive.files) {
        if (!entry.isFile) continue;
        final safeRel = _validateAndNormalizeZipEntryName(entry.name);
        final destPath = p.normalize(p.join(stagingNorm, safeRel));
        if (!p.isWithin(stagingNorm, destPath)) {
          throw UtaePackageException('检测到不安全的压缩包路径（Zip Slip）：${entry.name}');
        }
        final outFile = File(destPath);
        await outFile.parent.create(recursive: true);
        await outFile.writeAsBytes(entry.content as List<int>, flush: true);
      }

      if (targetDir.existsSync()) {
        await targetDir.delete(recursive: true);
      }
      await stagingDir.rename(targetDir.path);
    } catch (e) {
      if (stagingDir.existsSync()) {
        await stagingDir.delete(recursive: true);
      }
      if (e is UtaePackageException) rethrow;
      throw UtaePackageException('解包 .utae 失败：$e');
    }

    final detectedMode =
        detectAudioModeOnDisk(targetDir.path, songData.meta.audioMode);
    final finalSong = songData.copyWith(
      meta: songData.meta.copyWith(audioMode: detectedMode),
    );
    await _updateLibraryIndex(finalSong);
    return finalSong;
  }

  /// 严格校验 ZIP 条目相对路径，阻断 `../`、绝对路径、Windows 盘符穿越。
  static String _validateAndNormalizeZipEntryName(String rawName) {
    final replaced = rawName.replaceAll('\\', '/').trim();
    if (replaced.isEmpty) {
      throw const UtaePackageException('检测到空压缩包路径');
    }
    if (replaced.startsWith('/') || RegExp(r'^[a-zA-Z]:').hasMatch(replaced)) {
      throw UtaePackageException('检测到不安全的绝对压缩包路径：$rawName');
    }
    final segments = replaced.split('/');
    final cleanSegments = <String>[];
    for (final seg in segments) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        throw UtaePackageException('检测到不安全的压缩包路径穿越：$rawName');
      }
      cleanSegments.add(seg);
    }
    if (cleanSegments.isEmpty) {
      throw UtaePackageException('检测到非法压缩包路径：$rawName');
    }
    return cleanSegments.join('/');
  }

  Future<void> _updateLibraryIndex(SongData song) async {
    final indexFile = File(_libraryIndexPath());
    var currentSongs = <LibraryIndexEntry>[];
    if (indexFile.existsSync()) {
      try {
        final raw = await indexFile.readAsString(encoding: utf8);
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          currentSongs = List<LibraryIndexEntry>.from(
            LibraryIndex.fromJson(decoded).songs,
          );
        }
      } catch (_) {
        currentSongs = <LibraryIndexEntry>[];
      }
    }

    currentSongs.removeWhere((s) => s.songId == song.songId);
    currentSongs.insert(0, LibraryIndexEntry.fromSongData(song));

    final updated = LibraryIndex(
      updatedAt: UserNotes.utcNowIso(),
      songs: currentSongs,
    );
    const encoder = JsonEncoder.withIndent('  ');
    await _atomicWriteText(
      indexFile.path,
      '${encoder.convert(updated.toJson())}\n',
    );
  }

  Future<void> _atomicWriteText(String path, String content) async {
    final target = File(path);
    await target.parent.create(recursive: true);
    final tmp = File('$path.tmp');
    await tmp.writeAsString(content, encoding: utf8, flush: true);
    if (target.existsSync()) {
      // Windows 上 rename 覆盖已有文件前先删除目标文件更稳妥
      await target.delete();
    }
    await tmp.rename(target.path);
  }
}
