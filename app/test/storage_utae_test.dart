import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:utae/models/user_notes.dart';
import 'package:utae/services/storage.dart';

void main() {
  late Directory tempRoot;
  late StorageService storage;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('utae_storage_test_');
    storage = StorageService(initialDataDir: tempRoot.path);
    await storage.initDataDir();
  });

  tearDown(() async {
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  File writeZip(String fileName, Map<String, List<int>> entries) {
    final archive = Archive();
    entries.forEach((name, content) {
      archive.addFile(ArchiveFile(name, content.length, content));
    });
    final encoded = ZipEncoder().encode(archive)!;
    final outFile = File(p.join(tempRoot.path, fileName));
    outFile.writeAsBytesSync(encoded, flush: true);
    return outFile;
  }

  group('StorageService & .utae 安全解包测试', () {
    test('正常导入双轨 .utae 包并更新 library_index.json，且笔记动静分离', () async {
      final songJson = jsonEncode({
        'schema_version': 1,
        'song_id': 'song_test_dual',
        'meta': {
          'title': '测试双轨曲',
          'artist': '测试歌手',
          'duration_ms': 180000,
          'audio_mode': 'dual',
          'alignment_quality': 'aligned',
        },
        'lines': [],
        'vocab': {},
      });

      final utae = writeZip('dual.utae', {
        'song_data.json': utf8.encode(songJson),
        'vocals.opus': [1, 2, 3, 4],
        'instrumental.opus': [5, 6, 7, 8],
        'tts/v_001.opus': [9, 10],
      });

      final imported = await storage.importUtaeFile(utae.path);
      expect(imported.songId, 'song_test_dual');
      expect(imported.meta.isDualTrack, isTrue);

      final library = await storage.loadLibrary();
      expect(library.length, 1);
      expect(library.first.title, '测试双轨曲');

      final bundle = await storage.loadSongBundle('song_test_dual');
      expect(bundle.resolveExistingTtsPath('tts/v_001.opus'), isNotNull);
      expect(bundle.resolveExistingTtsPath(''), isNull);
      expect(bundle.resolveExistingTtsPath('tts/missing.opus'), isNull);

      // 写入笔记只进 user_data/notes/
      await storage.saveUserNotes(
        UserNotes.empty('song_test_dual').copyWith(
          preferredPitchSemitones: -2,
          preferredSpeed: 0.9,
          lyricsOffsetMs: 200,
        ),
      );
      final reloadedNotes = await storage.loadUserNotes('song_test_dual');
      expect(reloadedNotes.preferredPitchSemitones, -2);
      expect(reloadedNotes.preferredSpeed, 0.9);
      expect(reloadedNotes.lyricsOffsetMs, 200);
    });

    test('正常导入单轨 .utae 包并自动识别 single 模式', () async {
      final songJson = jsonEncode({
        'schema_version': 1,
        'song_id': 'song_test_single',
        'meta': {
          'title': '测试单轨曲',
          'duration_ms': 90000,
          'audio_mode': 'single',
          'alignment_quality': 'unaligned_estimate',
        },
        'lines': [],
        'vocab': {},
      });

      final utae = writeZip('single.utae', {
        'song_data.json': utf8.encode(songJson),
        'original.opus': [1, 2, 3],
      });

      final imported = await storage.importUtaeFile(utae.path);
      expect(imported.meta.isSingleTrack, isTrue);
      expect(imported.meta.isUnalignedEstimate, isTrue);
    });

    test('拦截恶意 Zip Slip（../ 路径穿越）压缩包', () async {
      final songJson = jsonEncode({
        'schema_version': 1,
        'song_id': 'song_evil',
        'meta': {
          'title': '恶意包',
          'duration_ms': 1000,
          'audio_mode': 'single',
        },
      });

      final evilZip = writeZip('evil.utae', {
        'song_data.json': utf8.encode(songJson),
        'original.opus': [1, 2, 3],
        '../../escaped.txt': utf8.encode('pwned'),
      });

      await expectLater(
        () => storage.importUtaeFile(evilZip.path),
        throwsA(isA<UtaePackageException>()),
      );
      expect(File(p.join(tempRoot.path, 'escaped.txt')).existsSync(), isFalse);
    });
  });
}
