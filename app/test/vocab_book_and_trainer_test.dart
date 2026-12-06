import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:utae/models/user_notes.dart';
import 'package:utae/models/vocab_book.dart';
import 'package:utae/services/progressive_speed.dart';
import 'package:utae/services/storage.dart';
import 'package:utae/services/sync_client.dart';
import 'package:utae/services/sync_server.dart';

VocabBookEntry _makeEntry({
  required String songId,
  required String surface,
  required String reading,
  required String updatedAt,
  String meaningInContext = '语境释义',
  bool deleted = false,
}) {
  return VocabBookEntry(
    id: VocabBookEntry.buildId(
      songId: songId,
      surface: surface,
      reading: reading,
    ),
    songId: songId,
    songTitle: '测试曲目 $songId',
    surface: surface,
    lemma: surface,
    reading: reading,
    romaji: 'romaji',
    pos: '名词',
    meaningInContext: meaningInContext,
    lineId: 'l_001',
    lineOriginal: '$surfaceの夜',
    ttsFile: 'tts/t_001.opus',
    updatedAt: updatedAt,
    deleted: deleted,
  );
}

void main() {
  group('VocabBook 双向合并与软删除墓碑', () {
    test('较新条目胜出、软删除墓碑阻止旧词复活、重新收藏可恢复', () {
      final entryA = _makeEntry(
        songId: 'song_a',
        surface: '夜空',
        reading: 'よぞら',
        updatedAt: '2026-12-06T10:00:00Z',
        meaningInContext: '旧释义',
      );
      final entryB = _makeEntry(
        songId: 'song_a',
        surface: '星屑',
        reading: 'ほしくず',
        updatedAt: '2026-12-06T10:05:00Z',
      );

      final local = VocabBook(
        updatedAt: '2026-12-06T10:05:00Z',
        entries: [entryA, entryB],
      );

      // 远端更新了 A 的释义，软删除了 B，并新增了 C
      final incomingA = entryA.copyWith(
        meaningInContext: '新释义',
        updatedAt: '2026-12-06T10:10:00Z',
      );
      final incomingBDeleted = entryB.copyWith(
        deleted: true,
        updatedAt: '2026-12-06T10:12:00Z',
      );
      final incomingC = _makeEntry(
        songId: 'song_b',
        surface: '瞬く',
        reading: 'またたく',
        updatedAt: '2026-12-06T10:15:00Z',
      );
      final incoming = VocabBook(
        updatedAt: '2026-12-06T10:15:00Z',
        entries: [incomingA, incomingBDeleted, incomingC],
      );

      final firstMerge = VocabBook.merge(local, incoming);
      expect(firstMerge.updatedFromIncoming, 3);
      expect(firstMerge.localNewerCount, 0);
      expect(firstMerge.merged.containsActive(entryA.id), isTrue);
      expect(firstMerge.merged.containsActive(entryB.id), isFalse);
      expect(firstMerge.merged.containsActive(incomingC.id), isTrue);
      expect(
        firstMerge.merged.entries
            .firstWhere((e) => e.id == entryA.id)
            .meaningInContext,
        '新释义',
      );

      // 若旧设备再次同步未删除的旧版 B，不应使墓碑复活
      final staleMerge = VocabBook.merge(firstMerge.merged, local);
      expect(staleMerge.updatedFromIncoming, 0);
      expect(staleMerge.merged.containsActive(entryB.id), isFalse);

      // 用户重新收藏 B（刷新更晚的时间戳且 deleted: false）应恢复生效
      final restoredB = entryB.copyWith(
        deleted: false,
        updatedAt: '2026-12-06T11:00:00Z',
      );
      final restoredMerge = VocabBook.merge(
        firstMerge.merged,
        VocabBook(updatedAt: '2026-12-06T11:00:00Z', entries: [restoredB]),
      );
      expect(restoredMerge.updatedFromIncoming, 1);
      expect(restoredMerge.merged.containsActive(entryB.id), isTrue);
    });
  });

  group('StorageService 生词本持久化与离线备份兼容性', () {
    late Directory tempRoot;
    late StorageService storage;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('utae_vocab_storage_');
      storage = StorageService(initialDataDir: tempRoot.path);
      await storage.initDataDir();
    });

    tearDown(() async {
      if (tempRoot.existsSync()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('loadVocabBook / saveVocabBook 往返正常且支持软删除与 upsert', () async {
      final empty = await storage.loadVocabBook();
      expect(empty.activeEntries, isEmpty);

      final e1 = _makeEntry(
        songId: 'song_01',
        surface: '沈む',
        reading: 'しずむ',
        updatedAt: '2026-12-06T08:00:00Z',
      );
      var book = empty.upsertEntry(e1);
      await storage.saveVocabBook(book, preserveUpdatedAt: true);

      final loaded = await storage.loadVocabBook();
      expect(loaded.activeEntries.length, 1);
      expect(loaded.activeEntries.first.surface, '沈む');

      book = loaded.softDelete(e1.id);
      await storage.saveVocabBook(book, preserveUpdatedAt: true);

      final reloaded = await storage.loadVocabBook();
      expect(reloaded.activeEntries, isEmpty);
      expect(reloaded.entries.length, 1);
      expect(reloaded.entries.first.deleted, isTrue);
    });

    test('exportNotesBackup / importNotesBackup 往返包含 vocab_book 且兼容旧备份',
        () async {
      final note = UserNotes(
        songId: 'song_01',
        updatedAt: '2026-12-06T09:00:00Z',
        starredLines: const ['l_001'],
      );
      await storage.saveUserNotes(note, preserveUpdatedAt: true);

      final vocabEntry = _makeEntry(
        songId: 'song_01',
        surface: '憧れ',
        reading: 'あこがれ',
        updatedAt: '2026-12-06T09:05:00Z',
      );
      await storage.saveVocabBook(
        VocabBook.empty().upsertEntry(vocabEntry),
        preserveUpdatedAt: true,
      );

      final backupPath = p.join(tempRoot.path, 'backup_with_vocab.json');
      await storage.exportNotesBackup(backupPath);

      final exportedMap = jsonDecode(
        await File(backupPath).readAsString(encoding: utf8),
      ) as Map<String, dynamic>;
      expect(exportedMap.containsKey('vocab_book'), isTrue);

      // 导入到另一全新数据目录，验证笔记与生词本均被恢复
      final targetDir =
          await Directory.systemTemp.createTemp('utae_vocab_import_');
      try {
        final targetStorage = StorageService(initialDataDir: targetDir.path);
        await targetStorage.initDataDir();

        final summary = await targetStorage.importNotesBackup(backupPath);
        expect(summary.updatedCount, 1);
        final importedVocab = await targetStorage.loadVocabBook();
        expect(importedVocab.containsActive(vocabEntry.id), isTrue);

        // 构造不含 vocab_book 键的旧版备份文件，验证完全向后兼容不报错
        final legacyBackupPath = p.join(targetDir.path, 'legacy_backup.json');
        final legacyPayload = <String, dynamic>{
          'schema_version': 1,
          'app': 'utae',
          'exported_at': '2026-12-06T09:10:00Z',
          'notes': {
            'song_02': const UserNotes(
              songId: 'song_02',
              updatedAt: '2026-12-06T09:10:00Z',
              lineMemos: {'l_002': '注意气口'},
            ).toJson(),
          },
        };
        await File(legacyBackupPath)
            .writeAsString(jsonEncode(legacyPayload), encoding: utf8);

        final legacySummary =
            await targetStorage.importNotesBackup(legacyBackupPath);
        expect(legacySummary.updatedCount, 1);
        final vocabAfterLegacy = await targetStorage.loadVocabBook();
        expect(vocabAfterLegacy.containsActive(vocabEntry.id), isTrue);
      } finally {
        if (targetDir.existsSync()) {
          await targetDir.delete(recursive: true);
        }
      }
    });
  });

  group('ProgressiveSpeedTrainer 渐进加速状态机', () {
    test('0.70x 起步每 2 遍 +0.05x 直到封顶 1.00x 的完整周期', () {
      final trainer = ProgressiveSpeedTrainer();
      final start = trainer.activate(
        const ProgressiveSpeedConfig(
          enabled: true,
          startSpeed: 0.70,
          targetSpeed: 1.00,
          stepSpeed: 0.05,
          loopsPerStep: 2,
        ),
      );
      expect(start, 0.70);
      expect(trainer.reachedTarget, isFalse);

      final expectedSteps = <double>[0.75, 0.80, 0.85, 0.90, 0.95, 1.00];
      for (final expected in expectedSteps) {
        expect(trainer.onLoopCompleted(), isNull);
        expect(trainer.loopsAtCurrentSpeed, 1);
        expect(trainer.statusSummary, contains('第 1/2 遍'));

        final next = trainer.onLoopCompleted();
        expect(next, expected);
        expect(trainer.currentSpeed, expected);
      }

      expect(trainer.reachedTarget, isTrue);
      expect(trainer.totalLoopsCompleted, 12);
      expect(trainer.statusSummary, '已达目标 1.00x');

      // 达到目标速度后再完成循环不再提速，但继续累计总遍数
      expect(trainer.onLoopCompleted(), isNull);
      expect(trainer.totalLoopsCompleted, 13);
      expect(trainer.currentSpeed, 1.00);
    });

    test('禁用态、deactivate 重置与自定义步长/单遍递增/超界钳位', () {
      final trainer = ProgressiveSpeedTrainer();
      expect(trainer.isEnabled, isFalse);
      expect(trainer.onLoopCompleted(), isNull);
      expect(trainer.totalLoopsCompleted, 1);

      // 测试超界参数钳位与单遍递增（loopsPerStep = 1）
      final start = trainer.activate(
        const ProgressiveSpeedConfig(
          startSpeed: 0.30, // 钳位至 0.50
          targetSpeed: 0.80,
          stepSpeed: 0.20,
          loopsPerStep: 1,
        ),
      );
      expect(start, 0.50);
      expect(trainer.onLoopCompleted(), 0.70);
      expect(trainer.onLoopCompleted(), 0.80); // 0.70 + 0.20 = 0.90 封顶 0.80
      expect(trainer.reachedTarget, isTrue);

      trainer.deactivate();
      expect(trainer.isEnabled, isFalse);
      expect(trainer.loopsAtCurrentSpeed, 0);
      expect(trainer.totalLoopsCompleted, 0);
      expect(trainer.onLoopCompleted(), isNull);
    });
  });

  group('SyncServer + SyncClient 环回同步生词本双向合并', () {
    late Directory serverDir;
    late Directory clientDir;
    late StorageService serverStorage;
    late StorageService clientStorage;
    late SyncServer server;

    setUp(() async {
      serverDir = await Directory.systemTemp.createTemp('utae_sync_srv_vocab_');
      clientDir = await Directory.systemTemp.createTemp('utae_sync_cli_vocab_');
      serverStorage = StorageService(initialDataDir: serverDir.path);
      clientStorage = StorageService(initialDataDir: clientDir.path);
      await serverStorage.initDataDir();
      await clientStorage.initDataDir();
      server = SyncServer(storage: serverStorage, tokenOverride: '654321');
    });

    tearDown(() async {
      await server.stop();
      server.dispose();
      if (serverDir.existsSync()) {
        await serverDir.delete(recursive: true);
      }
      if (clientDir.existsSync()) {
        await clientDir.delete(recursive: true);
      }
    });

    test('双端各自新增与软删除生词后，经 /api/notes/merge 双向合并一致', () async {
      final sharedOld = _makeEntry(
        songId: 'song_x',
        surface: '約束',
        reading: 'やくそく',
        updatedAt: '2026-12-06T08:00:00Z',
      );
      final serverOnly = _makeEntry(
        songId: 'song_x',
        surface: '未来',
        reading: 'みらい',
        updatedAt: '2026-12-06T08:10:00Z',
      );
      final clientOnly = _makeEntry(
        songId: 'song_y',
        surface: '記憶',
        reading: 'きおく',
        updatedAt: '2026-12-06T08:20:00Z',
      );
      final sharedDeletedOnClient = sharedOld.copyWith(
        deleted: true,
        updatedAt: '2026-12-06T08:30:00Z',
      );

      await serverStorage.saveVocabBook(
        VocabBook(
          updatedAt: '2026-12-06T08:10:00Z',
          entries: [sharedOld, serverOnly],
        ),
        preserveUpdatedAt: true,
      );
      await clientStorage.saveVocabBook(
        VocabBook(
          updatedAt: '2026-12-06T08:30:00Z',
          entries: [sharedDeletedOnClient, clientOnly],
        ),
        preserveUpdatedAt: true,
      );

      final info = await server.start(
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
      );
      final endpoint = SyncEndpoint(
        host: InternetAddress.loopbackIPv4.address,
        port: info.port,
        token: info.token,
      );

      final client = SyncClient();
      final result = await client.syncAll(
        endpoint: endpoint,
        storage: clientStorage,
      );
      expect(result.hasErrors, isFalse);

      final finalServerVocab = await serverStorage.loadVocabBook();
      final finalClientVocab = await clientStorage.loadVocabBook();

      // 两端均应包含 serverOnly + clientOnly，且 sharedOld 在两端均保持软删除
      for (final book in [finalServerVocab, finalClientVocab]) {
        expect(book.containsActive(serverOnly.id), isTrue);
        expect(book.containsActive(clientOnly.id), isTrue);
        expect(book.containsActive(sharedOld.id), isFalse);
        expect(book.activeEntries.length, 2);
      }
    });
  });
}
