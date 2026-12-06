import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../models/library_index.dart';
import '../models/user_notes.dart';
import '../models/vocab_book.dart';
import 'storage.dart';

/// 局域网同步客户端异常（携带 HTTP 状态码，便于 UI 区分 401 配对码错误与网络故障）。
class SyncClientException implements Exception {
  final int? statusCode;
  final String message;

  const SyncClientException(this.message, {this.statusCode});

  @override
  String toString() => statusCode != null ? '[$statusCode] $message' : message;
}

/// 局域网同步目标端点信息。
class SyncEndpoint {
  final String host;
  final int port;
  final String token;

  const SyncEndpoint({
    required this.host,
    required this.port,
    required this.token,
  });

  String get baseUrl => 'http://$host:$port';

  /// 统一解析三种常见输入格式：
  /// 1. 完整二维码 URI：`utae://sync?host=192.168.1.8&port=54321&token=123456`
  /// 2. HTTP 地址：`http://192.168.1.8:54321` + [fallbackToken]
  /// 3. 简写 `192.168.1.8:54321` + [fallbackToken]
  static SyncEndpoint parse(String input, {String? fallbackToken}) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('同步地址不能为空');
    }

    final lower = trimmed.toLowerCase();
    String host = '';
    int? port;
    String token = (fallbackToken ?? '').trim();

    if (lower.startsWith('utae://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null) {
        throw FormatException('无法解析同步二维码 URI：$input');
      }
      host = (uri.queryParameters['host'] ?? '').trim();
      port = int.tryParse((uri.queryParameters['port'] ?? '').trim());
      final uriToken = (uri.queryParameters['token'] ?? '').trim();
      if (uriToken.isNotEmpty) {
        token = uriToken;
      }
    } else if (lower.startsWith('http://') || lower.startsWith('https://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null) {
        throw FormatException('无法解析 HTTP 地址：$input');
      }
      host = uri.host.trim();
      port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
      final uriToken = (uri.queryParameters['token'] ?? '').trim();
      if (uriToken.isNotEmpty) {
        token = uriToken;
      }
    } else {
      final uri = Uri.tryParse('http://$trimmed');
      if (uri == null || !uri.hasPort) {
        throw FormatException('地址格式无效，请输入 host:port 或完整配对链接：$input');
      }
      host = uri.host.trim();
      port = uri.port;
    }

    if (host.isEmpty) {
      throw FormatException('同步地址缺少有效主机名或 IP：$input');
    }
    if (port == null || port <= 0 || port > 65535) {
      throw FormatException('同步地址缺少有效端口号：$input');
    }
    if (token.isEmpty) {
      throw const FormatException('缺少 6 位配对码（token）');
    }

    return SyncEndpoint(host: host, port: port, token: token);
  }
}

/// `/api/ping` 连通性探测结果。
class SyncPingResult {
  final bool ok;
  final String app;
  final int protocolVersion;
  final int songCount;

  const SyncPingResult({
    required this.ok,
    required this.app,
    required this.protocolVersion,
    required this.songCount,
  });
}

/// 同步实时进度快照。
class SyncProgress {
  final String phase; // 'manifest' | 'downloading' | 'notes' | 'done'
  final int completedSongs;
  final int totalSongs;
  final String? currentSongTitle;
  final String message;

  const SyncProgress({
    required this.phase,
    required this.completedSongs,
    required this.totalSongs,
    this.currentSongTitle,
    required this.message,
  });
}

/// 一次完整局域网同步的汇总统计。
class SyncRunResult {
  final int downloadedSongs;
  final int skippedExistingSongs;
  final int notesUploadedToServer;
  final int notesUpdatedFromServer;
  final List<String> errors;

  const SyncRunResult({
    required this.downloadedSongs,
    required this.skippedExistingSongs,
    required this.notesUploadedToServer,
    required this.notesUpdatedFromServer,
    this.errors = const [],
  });

  bool get hasErrors => errors.isNotEmpty;
}

/// 局域网同步客户端（纯 `dart:io` `HttpClient` 实现，零第三方依赖）。
class SyncClient {
  final Duration pingTimeout;
  final Duration transferTimeout;
  final Random _random = Random.secure();

  SyncClient({
    this.pingTimeout = const Duration(seconds: 5),
    this.transferTimeout = const Duration(minutes: 5),
  });

  /// 短超时探测电脑端同步服务是否在线及配对码是否有效。
  Future<SyncPingResult> ping(SyncEndpoint endpoint) async {
    final json = await _getJson(
      endpoint,
      '/api/ping',
      timeout: pingTimeout,
    );
    return SyncPingResult(
      ok: (json['ok'] as bool?) ?? false,
      app: (json['app'] as String?) ?? '',
      protocolVersion: (json['protocol_version'] as num?)?.toInt() ?? 0,
      songCount: (json['song_count'] as num?)?.toInt() ?? 0,
    );
  }

  /// 执行完整同步：
  /// 1. 拉取电脑端 `/api/manifest`，筛选手机缺失歌曲（单向增量 Win -> Android，已有绝不重下）；
  /// 2. 逐首流式下载 `.utae` 至临时文件并调用 `storage.importUtaeFile(...)` 安全解包，`finally` 清理临时文件；
  /// 3. 将手机全部 `user_notes` POST 至 `/api/notes/merge`，并将服务端回传的较新笔记合并写入本地。
  Future<SyncRunResult> syncAll({
    required SyncEndpoint endpoint,
    required StorageService storage,
    void Function(SyncProgress progress)? onProgress,
  }) async {
    onProgress?.call(
      const SyncProgress(
        phase: 'manifest',
        completedSongs: 0,
        totalSongs: 0,
        message: '正在获取电脑端曲库清单…',
      ),
    );

    final manifest = await _getJson(
      endpoint,
      '/api/manifest',
      timeout: pingTimeout,
    );

    final remoteSongs = <LibraryIndexEntry>[];
    final rawSongs = manifest['songs'];
    if (rawSongs is List) {
      for (final item in rawSongs) {
        if (item is Map) {
          final entry =
              LibraryIndexEntry.fromJson(Map<String, dynamic>.from(item));
          if (entry.songId.trim().isNotEmpty) {
            remoteSongs.add(entry);
          }
        }
      }
    }

    final localLibrary = await storage.loadLibrary();
    final localSongIds = localLibrary.map((e) => e.songId).toSet();

    final missingSongs = <LibraryIndexEntry>[];
    var skippedExistingSongs = 0;
    for (final song in remoteSongs) {
      if (localSongIds.contains(song.songId)) {
        skippedExistingSongs++;
      } else {
        missingSongs.add(song);
      }
    }

    var downloadedSongs = 0;
    final errors = <String>[];

    for (var i = 0; i < missingSongs.length; i++) {
      final song = missingSongs[i];
      onProgress?.call(
        SyncProgress(
          phase: 'downloading',
          completedSongs: i,
          totalSongs: missingSongs.length,
          currentSongTitle: song.title,
          message: '正在下载《${song.title}》（${i + 1}/${missingSongs.length}）…',
        ),
      );

      final tempName =
          'utae_dl_${song.songId}_${DateTime.now().microsecondsSinceEpoch}_${_random.nextInt(100000)}.utae';
      final tempFile = File(p.join(Directory.systemTemp.path, tempName));
      try {
        await _downloadToFile(
          endpoint,
          '/api/songs/${song.songId}.utae',
          tempFile,
          timeout: transferTimeout,
        );
        await storage.importUtaeFile(tempFile.path);
        downloadedSongs++;
      } catch (e) {
        errors.add('歌曲《${song.title}》(${song.songId}) 同步失败：$e');
      } finally {
        try {
          if (tempFile.existsSync()) {
            await tempFile.delete();
          }
        } catch (_) {}
      }
    }

    onProgress?.call(
      SyncProgress(
        phase: 'notes',
        completedSongs: downloadedSongs,
        totalSongs: missingSongs.length,
        message: '正在双向合并个人学习笔记…',
      ),
    );

    var notesUploadedToServer = 0;
    var notesUpdatedFromServer = 0;

    try {
      final localNotes = await storage.loadAllUserNotes();
      final localVocabBook = await storage.loadVocabBook();
      final payload = <String, dynamic>{
        'notes': localNotes.map((k, v) => MapEntry(k, v.toJson())),
        'vocab_book': localVocabBook.toJson(),
      };

      final mergeResp = await _postJson(
        endpoint,
        '/api/notes/merge',
        payload,
        timeout: transferTimeout,
      );

      notesUploadedToServer =
          (mergeResp['server_updated'] as num?)?.toInt() ?? 0;

      final incomingFromServer = <String, UserNotes>{};
      final rawServerNotes = mergeResp['notes_for_client'];
      if (rawServerNotes is Map) {
        rawServerNotes.forEach((key, value) {
          if (key is String && value is Map) {
            var note = UserNotes.fromJson(Map<String, dynamic>.from(value));
            if (note.songId.trim().isEmpty) {
              note = note.copyWith(songId: key, updatedAt: note.updatedAt);
            }
            incomingFromServer[key] = note;
          }
        });
      }

      if (incomingFromServer.isNotEmpty) {
        final localMerge =
            await storage.mergeIncomingNotes(incomingFromServer);
        notesUpdatedFromServer = localMerge.updatedCount;
      }

      final rawServerVocab = mergeResp['vocab_book'];
      if (rawServerVocab is Map) {
        final incomingVocab = VocabBook.fromJson(
          Map<String, dynamic>.from(rawServerVocab),
        );
        await storage.mergeIncomingVocabBook(incomingVocab);
      }
    } catch (e) {
      errors.add('个人笔记合并失败：$e');
    }

    onProgress?.call(
      SyncProgress(
        phase: 'done',
        completedSongs: downloadedSongs,
        totalSongs: missingSongs.length,
        message: '同步完成',
      ),
    );

    return SyncRunResult(
      downloadedSongs: downloadedSongs,
      skippedExistingSongs: skippedExistingSongs,
      notesUploadedToServer: notesUploadedToServer,
      notesUpdatedFromServer: notesUpdatedFromServer,
      errors: List.unmodifiable(errors),
    );
  }

  Future<Map<String, dynamic>> _getJson(
    SyncEndpoint endpoint,
    String path, {
    required Duration timeout,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final uri = Uri.parse('${endpoint.baseUrl}$path');
      final request = await client.getUrl(uri).timeout(timeout);
      request.headers.set('X-Utae-Token', endpoint.token);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      _ensureSuccessStatus(response.statusCode, body);
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const SyncClientException('服务端返回格式无效');
      }
      return decoded;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _postJson(
    SyncEndpoint endpoint,
    String path,
    Map<String, dynamic> payload, {
    required Duration timeout,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final uri = Uri.parse('${endpoint.baseUrl}$path');
      final encoded = utf8.encode(jsonEncode(payload));
      final request = await client.postUrl(uri).timeout(timeout);
      request.headers.set('X-Utae-Token', endpoint.token);
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=utf-8',
      );
      request.headers.set(HttpHeaders.contentLengthHeader, encoded.length.toString());
      request.add(encoded);
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      _ensureSuccessStatus(response.statusCode, body);
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const SyncClientException('服务端返回格式无效');
      }
      return decoded;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _downloadToFile(
    SyncEndpoint endpoint,
    String path,
    File targetFile, {
    required Duration timeout,
  }) async {
    final client = HttpClient()..connectionTimeout = pingTimeout;
    try {
      final uri = Uri.parse('${endpoint.baseUrl}$path');
      final request = await client.getUrl(uri).timeout(pingTimeout);
      request.headers.set('X-Utae-Token', endpoint.token);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        final errBody = await response
            .transform(utf8.decoder)
            .join()
            .timeout(pingTimeout);
        _ensureSuccessStatus(response.statusCode, errBody);
      }

      await targetFile.parent.create(recursive: true);
      final sink = targetFile.openWrite();
      try {
        await response.pipe(sink).timeout(timeout);
      } finally {
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }
  }

  void _ensureSuccessStatus(int statusCode, String body) {
    if (statusCode == HttpStatus.ok) return;
    if (statusCode == HttpStatus.unauthorized) {
      throw const SyncClientException(
        '配对码错误或未授权（401）',
        statusCode: HttpStatus.unauthorized,
      );
    }
    throw SyncClientException(
      '同步请求失败（HTTP $statusCode）：${body.trim()}',
      statusCode: statusCode,
    );
  }
}
