import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:utae/models/song_data.dart';
import 'package:utae/models/user_notes.dart';
import 'package:utae/services/storage.dart';
import 'package:utae/services/sync_client.dart';
import 'package:utae/services/sync_server.dart';

/// 在模拟曲库中写入一首标准歌曲目录（含 song_data.json 与音轨文件）。
Future<void> _seedSong(
  StorageService storage, {
  required String songId,
  required String title,
  String audioMode = 'dual',
}) async {
  final dir = Directory(storage.songDirPath(songId));
  await dir.create(recursive: true);

  final songData = SongData(
    songId: songId,
    meta: SongMeta(
      title: title,
      artist: '测试歌手',
      durationMs: 180000,
      audioMode: audioMode,
      createdAt: '2026-01-01T00:00:00Z',
    ),
    lines: const [
      LineItem(
        id: 'l_001',
        startMs: 1000,
        endMs: 4000,
        original: 'テストの歌詞',
        translationNatural: '测试歌词',
      ),
    ],
  );

  final dataFile = File(p.join(dir.path, 'song_data.json'));
  await dataFile.writeAsString(jsonEncode(songData.toJson()), flush: true);

  if (audioMode == 'single') {
    await File(p.join(dir.path, 'original.opus'))
        .writeAsBytes(utf8.encode('FAKE_ORIGINAL_$songId'), flush: true);
  } else {
    await File(p.join(dir.path, 'vocals.opus'))
        .writeAsBytes(utf8.encode('FAKE_VOCALS_$songId'), flush: true);
    await File(p.join(dir.path, 'instrumental.opus'))
        .writeAsBytes(utf8.encode('FAKE_INST_$songId'), flush: true);
  }
}

void main() {
  group('局域网同步与离线笔记备份端到端测试', () {
    late Directory tempRoot;
    late StorageService pcStorage;
    late StorageService phoneStorage;
    late SyncServer server;
    late SyncClient client;

    setUp(() async {
      tempRoot = Directory.systemTemp.createTempSync('utae_sync_test_');
      final pcDir = Directory(p.join(tempRoot.path, 'pc_data'))..createSync();
      final phoneDir = Directory(p.join(tempRoot.path, 'phone_data'))
        ..createSync();

      pcStorage = StorageService(initialDataDir: pcDir.path);
      phoneStorage = StorageService(initialDataDir: phoneDir.path);
      await pcStorage.initDataDir();
      await phoneStorage.initDataDir();

      server = SyncServer(storage: pcStorage, tokenOverride: '654321');
      client = SyncClient(pingTimeout: const Duration(seconds: 3));
    });

    tearDown(() async {
      await server.stop();
      server.dispose();
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('1. SyncEndpoint.parse 正确解析 utae://、http:// 与 host:port 三种格式', () {
      final fromQr = SyncEndpoint.parse(
        'utae://sync?host=192.168.1.8&port=54321&token=123456',
      );
      expect(fromQr.host, '192.168.1.8');
      expect(fromQr.port, 54321);
      expect(fromQr.token, '123456');

      final fromHttp = SyncEndpoint.parse(
        'http://192.168.1.8:54321',
        fallbackToken: '222333',
      );
      expect(fromHttp.host, '192.168.1.8');
      expect(fromHttp.port, 54321);
      expect(fromHttp.token, '222333');

      final fromShort = SyncEndpoint.parse(
        '192.168.1.8:54321',
        fallbackToken: '999888',
      );
      expect(fromShort.host, '192.168.1.8');
      expect(fromShort.port, 54321);
      expect(fromShort.token, '999888');
    });

    test('2. 错误 token 访问 /api/ping 与 /api/manifest 被 401 拒绝', () async {
      final info = await server.start(
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
      );

      final wrongEndpoint = SyncEndpoint(
        host: '127.0.0.1',
        port: info.port,
        token: '000000',
      );

      await expectLater(
        client.ping(wrongEndpoint),
        throwsA(
          isA<SyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );

      await expectLater(
        client.syncAll(endpoint: wrongEndpoint, storage: phoneStorage),
        throwsA(
          isA<SyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
    });

    test('3. 单向增量歌曲同步：仅下载手机缺失歌曲，已存在歌曲跳过不重复下载', () async {
      await _seedSong(pcStorage, songId: 'song_a', title: '曲目 A');
      await _seedSong(pcStorage, songId: 'song_b', title: '曲目 B');
      // 手机端已存在 song_a
      await _seedSong(phoneStorage, songId: 'song_a', title: '曲目 A');

      final info = await server.start(
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
      );
      final endpoint = SyncEndpoint.parse(info.primaryUri);

      final result = await client.syncAll(
        endpoint: endpoint,
        storage: phoneStorage,
      );

      expect(result.hasErrors, isFalse);
      expect(result.downloadedSongs, 1);
      expect(result.skippedExistingSongs, 1);

      final phoneBundleB = await phoneStorage.loadSongBundle('song_b');
      expect(phoneBundleB.songData.meta.title, '曲目 B');
      expect(File(phoneBundleB.vocalsPath).existsSync(), isTrue);
      expect(File(phoneBundleB.instrumentalPath).existsSync(), isTrue);
      expect(
        utf8.decode(await File(phoneBundleB.vocalsPath).readAsBytes()),
        'FAKE_VOCALS_song_b',
      );
    });

    test('4. 双端 user_notes 按 updated_at 双向合并，两端均保留各自较新版本', () async {
      await _seedSong(pcStorage, songId: 'song_a', title: '曲目 A');
      await _seedSong(pcStorage, songId: 'song_b', title: '曲目 B');
      await _seedSong(phoneStorage, songId: 'song_a', title: '曲目 A');
      await _seedSong(phoneStorage, songId: 'song_b', title: '曲目 B');

      // 曲 A：电脑端较新（12:00），手机端较旧（10:00）
      await pcStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_a',
          updatedAt: '2026-05-01T12:00:00Z',
          starredLines: ['l_pc_new'],
          lineMemos: {'l_001': '电脑端最新笔记'},
        ),
        preserveUpdatedAt: true,
      );
      await phoneStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_a',
          updatedAt: '2026-05-01T10:00:00Z',
          starredLines: ['l_phone_old'],
          lineMemos: {'l_001': '手机端旧笔记'},
        ),
        preserveUpdatedAt: true,
      );

      // 曲 B：手机端较新（15:00），电脑端较旧（09:00）
      await pcStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_b',
          updatedAt: '2026-05-01T09:00:00Z',
          lineMemos: {'l_001': '电脑端旧笔记'},
        ),
        preserveUpdatedAt: true,
      );
      await phoneStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_b',
          updatedAt: '2026-05-01T15:00:00Z',
          starredLines: ['l_phone_new'],
          lineMemos: {'l_001': '手机端最新笔记'},
        ),
        preserveUpdatedAt: true,
      );

      final info = await server.start(
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
      );
      final endpoint = SyncEndpoint.parse(info.primaryUri);

      final result = await client.syncAll(
        endpoint: endpoint,
        storage: phoneStorage,
      );

      expect(result.hasErrors, isFalse);
      expect(result.notesUploadedToServer, 1);
      expect(result.notesUpdatedFromServer, 1);

      final pcA = await pcStorage.loadUserNotes('song_a');
      final phoneA = await phoneStorage.loadUserNotes('song_a');
      expect(pcA.lineMemos['l_001'], '电脑端最新笔记');
      expect(phoneA.lineMemos['l_001'], '电脑端最新笔记');
      expect(phoneA.updatedAt, '2026-05-01T12:00:00Z');

      final pcB = await pcStorage.loadUserNotes('song_b');
      final phoneB = await phoneStorage.loadUserNotes('song_b');
      expect(pcB.lineMemos['l_001'], '手机端最新笔记');
      expect(phoneB.lineMemos['l_001'], '手机端最新笔记');
      expect(pcB.updatedAt, '2026-05-01T15:00:00Z');
    });

    test('5. 调用 server.stop() 后释放端口，再次 ping 立即失败', () async {
      final info = await server.start(
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
      );
      final endpoint = SyncEndpoint.parse(info.primaryUri);

      final pingOk = await client.ping(endpoint);
      expect(pingOk.ok, isTrue);
      expect(pingOk.app, 'utae');

      await server.stop();
      expect(server.isRunning, isFalse);

      await expectLater(
        client.ping(endpoint),
        throwsA(anything),
      );
    });

    test('6. exportNotesBackup 与 importNotesBackup 离线往返：较新胜出、较旧不覆盖', () async {
      // 电脑端准备两条笔记：song_x 较新（18:00），song_y 较旧（08:00）
      await pcStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_x',
          updatedAt: '2026-06-01T18:00:00Z',
          lineMemos: {'l_001': '备份中的较新笔记 X'},
        ),
        preserveUpdatedAt: true,
      );
      await pcStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_y',
          updatedAt: '2026-06-01T08:00:00Z',
          lineMemos: {'l_001': '备份中的较旧笔记 Y'},
        ),
        preserveUpdatedAt: true,
      );

      // 手机端已有：song_x 较旧（10:00），song_y 较新（20:00）
      await phoneStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_x',
          updatedAt: '2026-06-01T10:00:00Z',
          lineMemos: {'l_001': '手机端较旧笔记 X'},
        ),
        preserveUpdatedAt: true,
      );
      await phoneStorage.saveUserNotes(
        const UserNotes(
          songId: 'song_y',
          updatedAt: '2026-06-01T20:00:00Z',
          lineMemos: {'l_001': '手机端较新笔记 Y'},
        ),
        preserveUpdatedAt: true,
      );

      final backupPath = p.join(tempRoot.path, 'utae_notes_backup.json');
      final exportedFile = await pcStorage.exportNotesBackup(backupPath);
      expect(exportedFile.existsSync(), isTrue);

      final summary = await phoneStorage.importNotesBackup(exportedFile.path);
      expect(summary.updatedCount, 1);
      expect(summary.skippedCount, 1);

      final phoneX = await phoneStorage.loadUserNotes('song_x');
      final phoneY = await phoneStorage.loadUserNotes('song_y');
      expect(phoneX.lineMemos['l_001'], '备份中的较新笔记 X');
      expect(phoneX.updatedAt, '2026-06-01T18:00:00Z');
      expect(phoneY.lineMemos['l_001'], '手机端较新笔记 Y');
      expect(phoneY.updatedAt, '2026-06-01T20:00:00Z');
    });
  });
}
