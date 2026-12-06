import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/user_notes.dart';
import '../models/vocab_book.dart';
import 'storage.dart';

/// 局域网可选网卡地址候选。
class LanInterfaceCandidate {
  final String interfaceName;
  final String address;
  final bool isVirtual;
  final int priority;

  const LanInterfaceCandidate({
    required this.interfaceName,
    required this.address,
    required this.isVirtual,
    required this.priority,
  });
}

/// 局域网同步服务启动后的监听信息。
class SyncServerInfo {
  final int port;
  final String token;
  final List<LanInterfaceCandidate> addresses;
  final String primaryUri;

  const SyncServerInfo({
    required this.port,
    required this.token,
    required this.addresses,
    required this.primaryUri,
  });

  /// 按指定局域网 IP 生成配对 URI，便于用户在多网卡场景下切换展示二维码。
  String uriForHost(String host) =>
      'utae://sync?host=$host&port=$port&token=$token';
}

/// 局域网按需 HTTP 同步服务端（纯 `dart:io` `HttpServer` 实现，零第三方原生依赖）。
/// 严守架构红线：仅在打开同步弹窗时 `start()` 监听端口，关闭弹窗必须立即 `stop()` 停服。
class SyncServer {
  static const int protocolVersion = 1;
  static const int maxNotesPayloadBytes = 16 * 1024 * 1024; // 16MB
  static const int _maxLogEntries = 100;

  static final RegExp _virtualInterfacePattern = RegExp(
    r'(clash|mihomo|sing-box|wintun|tun|tap|vethernet|wsl|docker|vmware|virtualbox|hyper-v|tailscale|zerotier|hamachi|loopback)',
    caseSensitive: false,
  );
  static final RegExp _safeSongIdPattern = RegExp(r'^[a-zA-Z0-9_-]+$');
  static final RegExp _songDownloadRoutePattern =
      RegExp(r'^/api/songs/([a-zA-Z0-9_-]+)\.utae$');

  final StorageService _storage;
  final String? _tokenOverride;
  final Random _random = Random.secure();

  HttpServer? _server;
  StreamSubscription<HttpRequest>? _subscription;
  SyncServerInfo? _info;
  String? _activeToken;
  final Set<String> _activeTempFiles = <String>{};

  /// 实时连接与传输日志（供桌面同步弹窗订阅展示）。
  final ValueNotifier<List<String>> logs =
      ValueNotifier<List<String>>(const []);

  SyncServer({
    required StorageService storage,
    String? tokenOverride,
  })  : _storage = storage,
        _tokenOverride = tokenOverride;

  bool get isRunning => _server != null;
  SyncServerInfo? get info => _info;

  /// 智能发现本机局域网 IPv4 地址：
  /// - 自动识别并过滤常见代理/虚拟网卡（Clash/Mihomo/Wintun/WSL/Docker/Hyper-V/Tailscale 等）及虚拟网段；
  /// - 优先将真实物理局域网地址（`192.168.*`、`10.*`）排在前面；
  /// - 若所有网卡均被判定为虚拟，则回退返回全部非回环 IPv4，确保始终可用。
  static Future<List<LanInterfaceCandidate>> discoverLanAddresses() async {
    final all = <LanInterfaceCandidate>[];
    final seen = <String>{};

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final nameIsVirtual = _virtualInterfacePattern.hasMatch(iface.name);
        for (final addr in iface.addresses) {
          final ip = addr.address.trim();
          if (ip.isEmpty || seen.contains(ip)) continue;
          seen.add(ip);

          final ipIsVirtual = _isVirtualOrNonLanIp(ip);
          final isVirtual = nameIsVirtual || ipIsVirtual;
          final priority = _priorityForAddress(ip, isVirtual: isVirtual);
          all.add(
            LanInterfaceCandidate(
              interfaceName: iface.name,
              address: ip,
              isVirtual: isVirtual,
              priority: priority,
            ),
          );
        }
      }
    } catch (_) {
      return const [];
    }

    int compareCandidates(LanInterfaceCandidate a, LanInterfaceCandidate b) {
      final byPriority = a.priority.compareTo(b.priority);
      if (byPriority != 0) return byPriority;
      return a.address.compareTo(b.address);
    }

    final physical = all.where((c) => !c.isVirtual).toList()
      ..sort(compareCandidates);
    if (physical.isNotEmpty) {
      return List.unmodifiable(physical);
    }

    all.sort(compareCandidates);
    return List.unmodifiable(all);
  }

  static bool _isVirtualOrNonLanIp(String ip) {
    if (ip.startsWith('198.18.') ||
        ip.startsWith('169.254.') ||
        ip.startsWith('127.')) {
      return true;
    }
    final parts = ip.split('.');
    if (parts.length == 4) {
      final first = int.tryParse(parts[0]);
      final second = int.tryParse(parts[1]);
      if (first == 172 && second != null && second >= 16 && second <= 31) {
        return true;
      }
    }
    return false;
  }

  static int _priorityForAddress(String ip, {required bool isVirtual}) {
    if (isVirtual) return 10;
    if (ip.startsWith('192.168.')) return 0;
    if (ip.startsWith('10.')) return 1;
    return 2;
  }

  /// 按需启动局域网同步 HTTP 服务（默认随机空闲端口）。
  Future<SyncServerInfo> start({
    InternetAddress? bindAddress,
    int port = 0,
  }) async {
    if (_server != null) {
      await stop();
    }

    final token = (_tokenOverride != null && _tokenOverride.trim().isNotEmpty)
        ? _tokenOverride.trim()
        : _generateSixDigitToken();

    final server = await HttpServer.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      port,
    );

    final addresses = await discoverLanAddresses();
    final String primaryHost;
    if (bindAddress != null &&
        bindAddress != InternetAddress.anyIPv4 &&
        bindAddress != InternetAddress.anyIPv6) {
      primaryHost = bindAddress.address;
    } else if (addresses.isNotEmpty) {
      primaryHost = addresses.first.address;
    } else {
      primaryHost = InternetAddress.loopbackIPv4.address;
    }

    final serverInfo = SyncServerInfo(
      port: server.port,
      token: token,
      addresses: addresses,
      primaryUri: 'utae://sync?host=$primaryHost&port=${server.port}&token=$token',
    );

    _server = server;
    _activeToken = token;
    _info = serverInfo;

    _appendLog('同步服务已启动，监听端口 ${server.port}（配对码 $token）');

    _subscription = server.listen(
      (request) {
        unawaited(_handleRequest(request));
      },
      onError: (Object error) {
        _appendLog('HTTP 服务异常：$error');
      },
    );

    return serverInfo;
  }

  /// 立即停止监听端口并清理所有临时导出文件。
  Future<void> stop() async {
    final sub = _subscription;
    final srv = _server;
    _subscription = null;
    _server = null;
    _info = null;
    _activeToken = null;

    if (sub != null) {
      await sub.cancel();
    }
    if (srv != null) {
      await srv.close(force: true);
      _appendLog('同步服务已停止，端口已释放');
    }
    _cleanupTempFiles();
  }

  /// 释放日志监听资源（调用前建议先 `await stop()`）。
  void dispose() {
    logs.dispose();
  }

  String _generateSixDigitToken() {
    final value = 100000 + _random.nextInt(900000);
    return value.toString();
  }

  void _appendLog(String message) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final entry = '[$hh:$mm:$ss] $message';
    final next = List<String>.from(logs.value)..add(entry);
    if (next.length > _maxLogEntries) {
      next.removeRange(0, next.length - _maxLogEntries);
    }
    logs.value = List.unmodifiable(next);
  }

  void _cleanupTempFiles() {
    final paths = List<String>.from(_activeTempFiles);
    _activeTempFiles.clear();
    for (final path in paths) {
      try {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
      try {
        final tmp = File('$path.tmp');
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }
  }

  bool _isAuthorized(HttpRequest request) {
    final expected = _activeToken;
    if (expected == null || expected.isEmpty) return false;
    final headerToken = request.headers.value('x-utae-token')?.trim();
    if (headerToken == expected) return true;
    final queryToken = request.uri.queryParameters['token']?.trim();
    if (queryToken == expected) return true;
    return false;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final method = request.method.toUpperCase();
    final path = request.uri.path;

    try {
      if (!path.startsWith('/api/')) {
        await _sendJson(
          request.response,
          HttpStatus.notFound,
          {'ok': false, 'error': 'not_found'},
        );
        return;
      }

      if (!_isAuthorized(request)) {
        _appendLog('拒绝未授权请求：$method $path');
        await _sendJson(
          request.response,
          HttpStatus.unauthorized,
          {'ok': false, 'error': 'unauthorized'},
        );
        return;
      }

      if (method == 'GET' && path == '/api/ping') {
        await _handlePing(request);
        return;
      }

      if (method == 'GET' && path == '/api/manifest') {
        await _handleManifest(request);
        return;
      }

      if (method == 'GET' && path.startsWith('/api/songs/')) {
        await _handleDownloadSong(request, path);
        return;
      }

      if (method == 'POST' && path == '/api/notes/merge') {
        await _handleNotesMerge(request);
        return;
      }

      await _sendJson(
        request.response,
        HttpStatus.notFound,
        {'ok': false, 'error': 'route_not_found'},
      );
    } catch (e) {
      _appendLog('处理请求 $method $path 失败：$e');
      try {
        await _sendJson(
          request.response,
          HttpStatus.internalServerError,
          {'ok': false, 'error': e.toString()},
        );
      } catch (_) {
        // 连接已断开时忽略二次写出异常
      }
    }
  }

  Future<void> _handlePing(HttpRequest request) async {
    final songs = await _storage.loadLibrary();
    await _sendJson(request.response, HttpStatus.ok, {
      'ok': true,
      'app': 'utae',
      'protocol_version': protocolVersion,
      'song_count': songs.length,
    });
  }

  Future<void> _handleManifest(HttpRequest request) async {
    final songs = await _storage.loadLibrary();
    final notes = await _storage.loadAllUserNotes();
    final notesTimestamps = <String, String>{
      for (final entry in notes.entries) entry.key: entry.value.updatedAt,
    };
    _appendLog('已下发曲库清单（${songs.length} 首歌曲，${notes.length} 份笔记）');
    await _sendJson(request.response, HttpStatus.ok, {
      'protocol_version': protocolVersion,
      'songs': songs.map((s) => s.toJson()).toList(),
      'notes_timestamps': notesTimestamps,
    });
  }

  Future<void> _handleDownloadSong(HttpRequest request, String path) async {
    final match = _songDownloadRoutePattern.firstMatch(path);
    if (match == null) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'ok': false, 'error': 'invalid_song_id'},
      );
      return;
    }

    final songId = match.group(1) ?? '';
    if (!_safeSongIdPattern.hasMatch(songId)) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'ok': false, 'error': 'invalid_song_id'},
      );
      return;
    }

    final songDir = Directory(_storage.songDirPath(songId));
    if (!songDir.existsSync() ||
        !File(p.join(songDir.path, 'song_data.json')).existsSync()) {
      await _sendJson(
        request.response,
        HttpStatus.notFound,
        {'ok': false, 'error': 'song_not_found'},
      );
      return;
    }

    final tempName =
        'utae_sync_${songId}_${DateTime.now().microsecondsSinceEpoch}_${_random.nextInt(100000)}.utae';
    final tempPath = p.join(Directory.systemTemp.path, tempName);
    _activeTempFiles.add(tempPath);

    try {
      _appendLog('正在打包并传输歌曲：$songId');
      final utaeFile = await _storage.exportSongAsUtae(songId, tempPath);
      final fileLen = await utaeFile.length();

      final response = request.response;
      response.statusCode = HttpStatus.ok;
      response.headers.set(HttpHeaders.contentTypeHeader, 'application/zip');
      response.headers.set(HttpHeaders.contentLengthHeader, fileLen.toString());
      response.headers.set(
        'content-disposition',
        'attachment; filename="$songId.utae"',
      );
      await response.addStream(utaeFile.openRead());
      await response.close();
      _appendLog('歌曲传输完成：$songId（${(fileLen / 1024).toStringAsFixed(1)} KB）');
    } finally {
      _activeTempFiles.remove(tempPath);
      try {
        final f = File(tempPath);
        if (f.existsSync()) await f.delete();
      } catch (_) {}
      try {
        final tmp = File('$tempPath.tmp');
        if (tmp.existsSync()) await tmp.delete();
      } catch (_) {}
    }
  }

  Future<void> _handleNotesMerge(HttpRequest request) async {
    final contentLength = request.headers.contentLength;
    if (contentLength > maxNotesPayloadBytes) {
      await _sendJson(
        request.response,
        HttpStatus.requestEntityTooLarge,
        {'ok': false, 'error': 'payload_too_large'},
      );
      return;
    }

    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    await for (final chunk in request) {
      totalBytes += chunk.length;
      if (totalBytes > maxNotesPayloadBytes) {
        await _sendJson(
          request.response,
          HttpStatus.requestEntityTooLarge,
          {'ok': false, 'error': 'payload_too_large'},
        );
        return;
      }
      builder.add(chunk);
    }

    final rawBody = utf8.decode(builder.takeBytes(), allowMalformed: false);
    final dynamic decoded;
    try {
      decoded = jsonDecode(rawBody);
    } catch (_) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'ok': false, 'error': 'invalid_json'},
      );
      return;
    }

    if (decoded is! Map<String, dynamic>) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'ok': false, 'error': 'invalid_payload'},
      );
      return;
    }

    final rawNotes = decoded['notes'];
    final incoming = <String, UserNotes>{};
    if (rawNotes is Map) {
      rawNotes.forEach((key, value) {
        if (key is String && value is Map) {
          var note = UserNotes.fromJson(Map<String, dynamic>.from(value));
          if (note.songId.trim().isEmpty) {
            note = note.copyWith(songId: key, updatedAt: note.updatedAt);
          }
          incoming[key] = note;
        }
      });
    }

    final summary = await _storage.mergeIncomingNotes(incoming);
    final notesForClient = <String, dynamic>{
      for (final entry in summary.newerLocalNotes.entries)
        entry.key: entry.value.toJson(),
    };

    VocabBook mergedVocabBook;
    var serverVocabUpdated = 0;
    final rawVocabBook = decoded['vocab_book'];
    if (rawVocabBook is Map) {
      final incomingVocab = VocabBook.fromJson(
        Map<String, dynamic>.from(rawVocabBook),
      );
      final vocabMerge = await _storage.mergeIncomingVocabBook(incomingVocab);
      mergedVocabBook = vocabMerge.merged;
      serverVocabUpdated = vocabMerge.updatedFromIncoming;
    } else {
      mergedVocabBook = await _storage.loadVocabBook();
    }

    _appendLog(
      '笔记双向合并完成：电脑端更新 ${summary.updatedCount} 份笔记 / $serverVocabUpdated 条生词，回传手机端 ${notesForClient.length} 份笔记',
    );

    await _sendJson(request.response, HttpStatus.ok, {
      'ok': true,
      'server_updated': summary.updatedCount,
      'notes_for_client': notesForClient,
      'vocab_book': mergedVocabBook.toJson(),
    });
  }

  Future<void> _sendJson(
    HttpResponse response,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    final encoded = utf8.encode(jsonEncode(body));
    response.statusCode = statusCode;
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/json; charset=utf-8',
    );
    response.headers.set(HttpHeaders.contentLengthHeader, encoded.length.toString());
    response.add(encoded);
    await response.close();
  }
}
