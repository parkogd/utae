import 'package:flutter_test/flutter_test.dart';
import 'package:utae/models/library_index.dart';
import 'package:utae/models/song_data.dart';
import 'package:utae/models/user_notes.dart';

void main() {
  group('SongData & SPEC 3.2 兼容性测试', () {
    test('完整 SPEC 3.2 JSON 解析与序列化保持一致', () {
      final json = {
        'schema_version': 1,
        'song_id': 'song_20261202_001',
        'meta': {
          'title': '夜に駆ける',
          'artist': 'YOASOBI',
          'duration_ms': 261000,
          'source_url': 'https://www.bilibili.com/video/BV1test',
          'lyrics_source': 'netease',
          'audio_mode': 'dual',
          'audio_profile': 'local_cuda',
          'analysis_profile': 'cloud_llm',
          'alignment_quality': 'aligned',
          'created_at': '2026-12-02T22:00:00Z',
        },
        'lines': [
          {
            'id': 'l_001',
            'start_ms': 12400,
            'end_ms': 16800,
            'original': '沈むように溶けてゆくように',
            'translation_natural': '如同沉沦一般 如同融化一般',
            'translation_literal': '像沉下去一样 像逐渐融化一样',
            'grammar_notes': ['〜ように：表示比喻'],
            'tts_file': 'tts/l_001.opus',
            'tokens': [
              {
                'surface': '沈む',
                'reading': 'しずむ',
                'romaji': 'shizumu',
                'start_ms': 12400,
                'end_ms': 13200,
                'vocab_id': 'v_001',
                'tts_file': 'tts/t_001.opus',
                'is_ateji': false,
                'rhythm_tags': ['hatsuon'],
              },
              {
                'surface': 'ように',
                'reading': 'ように',
                'romaji': 'you ni',
                'start_ms': 13200,
                'end_ms': 14000,
                'vocab_id': null,
                'tts_file': 'tts/t_002.opus',
                'is_ateji': true,
                'rhythm_tags': ['chouon', 'sokuon'],
              },
            ],
          },
        ],
        'vocab': {
          'v_001': {
            'lemma': '沈む',
            'reading': 'しずむ',
            'pos': '动词（五段）',
            'meaning_in_context': '沉没、沉沦',
            'tts_file': 'tts/v_001.opus',
          },
        },
      };

      final song = SongData.fromJson(json);
      expect(song.songId, 'song_20261202_001');
      expect(song.meta.isDualTrack, isTrue);
      expect(song.meta.alignmentQuality, 'aligned');
      expect(song.lines.length, 1);
      expect(song.lines.first.hasTts, isTrue);
      expect(song.lines.first.tokens[0].vocabId, 'v_001');
      expect(song.lines.first.tokens[0].ttsFile, 'tts/t_001.opus');
      expect(song.lines.first.tokens[0].hasTts, isTrue);
      expect(song.lines.first.tokens[1].vocabId, isNull);
      expect(song.lines.first.tokens[1].ttsFile, 'tts/t_002.opus');
      expect(song.lines.first.tokens[1].hasTts, isTrue);
      expect(song.lines.first.tokens[1].isAteji, isTrue);
      expect(song.lines.first.tokens[1].hasChouon, isTrue);
      expect(song.lines.first.tokens[1].hasSokuon, isTrue);
      expect(song.vocab['v_001']?.hasTts, isTrue);

      final roundTrip = SongData.fromJson(song.toJson());
      expect(roundTrip.meta.title, '夜に駆ける');
      expect(roundTrip.lines.first.tokens.length, 2);
    });

    test('兼容早期 M1 样本缺省 meta 字段以及单轨/空 tts_file/unaligned_estimate', () {
      final legacyM1Json = {
        'schema_version': 1,
        'song_id': 'song_legacy',
        'meta': {
          'title': '天秤、指先で触れて',
          'artist': '日野森志歩',
          'duration_ms': 237291,
          'created_at': '2026-12-02T14:38:48Z',
        },
        'lines': [
          {
            'id': 'l_001',
            'start_ms': 4324,
            'end_ms': 7090,
            'original': '努力すれば',
            'tts_file': '',
            'tokens': [
              {
                'surface': 'すれば',
                'reading': 'すれば',
                'romaji': 'sureba',
                'start_ms': 5000,
                'end_ms': 5600,
                'vocab_id': null,
              },
            ],
          },
        ],
        'vocab': {
          'v_no_tts': {
            'lemma': '努力',
            'reading': 'どりょく',
            'tts_file': '',
          },
        },
      };

      final song = SongData.fromJson(legacyM1Json);
      expect(song.meta.audioMode, 'dual');
      expect(song.meta.alignmentQuality, 'aligned');
      expect(song.lines.first.hasTts, isFalse);
      expect(song.vocab['v_no_tts']?.hasTts, isFalse);

      final singleUnaligned = SongMeta.fromJson({
        'title': '极简单轨',
        'duration_ms': 120000,
        'audio_mode': 'single',
        'alignment_quality': 'unaligned_estimate',
      });
      expect(singleUnaligned.isSingleTrack, isTrue);
      expect(singleUnaligned.isUnalignedEstimate, isTrue);
    });
  });

  group('UserNotes & LibraryIndex 解析测试', () {
    test('UserNotes 全字段（含三层对轴、换气点、读音覆写）解析并静默忽略历史升降调字段', () {
      final notes = UserNotes.fromJson({
        'song_id': 'song_001',
        'updated_at': '2026-12-02T23:10:00Z',
        'preferred_pitch_semitones': -2, // 历史遗留字段：反序列化时静默忽略
        'preferred_speed': 0.85,
        'lyrics_offset_ms': -300,
        'line_time_overrides': [
          {
            'line_id': 'l_002',
            'start_ms': 5000,
            'end_ms': 8000,
            'cascade_delta_ms': 250,
            'source': 'cascade',
          },
        ],
        'starred_lines': ['l_002'],
        'breath_marks': [
          {'line_id': 'l_001', 'after_token_index': 2},
        ],
        'reading_overrides': [
          {
            'line_id': 'l_003',
            'token_index': 1,
            'custom_reading': 'ほし',
            'custom_romaji': 'hoshi',
          },
        ],
        'line_memos': {'l_002': '这里换气'},
      });

      expect(notes.preferredSpeed, 0.85);
      expect(notes.lyricsOffsetMs, -300);
      expect(notes.lineTimeOverrides.single.cascadeDeltaMs, 250);
      expect(notes.breathMarks.single.afterTokenIndex, 2);
      expect(notes.readingOverrides.single.customReading, 'ほし');
      expect(notes.lineMemos['l_002'], '这里换气');
      expect(notes.toJson().containsKey('preferred_pitch_semitones'), isFalse);
    });

    test('LibraryIndex 兼容无 audio_mode 字段的 M1 索引', () {
      final idx = LibraryIndex.fromJson({
        'schema_version': 1,
        'updated_at': '2026-12-02T14:38:48Z',
        'songs': [
          {
            'song_id': 'song_20261202_001',
            'title': '天秤、指先で触れて',
            'artist': '日野森志歩',
            'duration_ms': 237291,
            'cover_file': 'cover.jpg',
          },
        ],
      });

      expect(idx.songs.length, 1);
      expect(idx.songs.first.isDualTrack, isTrue);
      expect(idx.songs.first.alignmentQuality, 'aligned');
    });
  });
}
