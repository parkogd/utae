import 'package:flutter_test/flutter_test.dart';
import 'package:utae/models/song_data.dart';
import 'package:utae/models/user_notes.dart';
import 'package:utae/services/alignment_calculator.dart';

void main() {
  final sampleLines = [
    const LineItem(
      id: 'l_001',
      startMs: 1000,
      endMs: 3000,
      original: '第一句',
      tokens: [
        TokenItem(surface: '第', startMs: 1000, endMs: 1500),
        TokenItem(surface: '一句', startMs: 1500, endMs: 3000),
      ],
    ),
    const LineItem(
      id: 'l_002',
      startMs: 4000,
      endMs: 6000,
      original: '第二句',
    ),
    const LineItem(
      id: 'l_003',
      startMs: 7000,
      endMs: 9000,
      original: '第三句',
    ),
  ];

  group('AlignmentCalculator 三层手动对轴计算', () {
    test('优先级：全局 offset -> 累积 cascade_delta -> 单句显式覆写', () {
      const notes = UserNotes(
        songId: 's1',
        updatedAt: '2026-12-03T00:00:00Z',
        lyricsOffsetMs: 500, // Layer 1: 全曲 +500ms
        lineTimeOverrides: [
          // Layer 2: 从 l_002 起后续全句再顺延 +300ms
          LineTimeOverride(
            lineId: 'l_002',
            cascadeDeltaMs: 300,
            source: 'cascade',
          ),
          // Layer 3: l_003 显式覆写 start_ms，优先级高于前两层
          LineTimeOverride(
            lineId: 'l_003',
            startMs: 8500,
            endMs: 10200,
            source: 'manual',
          ),
        ],
      );

      final timings = AlignmentCalculator.compute(sampleLines, notes);

      // l_001: 1000+500=1500, 3000+500=3500
      expect(timings[0].effectiveStartMs, 1500);
      expect(timings[0].effectiveEndMs, 3500);
      // Token 同步平移 +500ms
      expect(timings[0].tokenTimings[0].effectiveStartMs, 1500);
      expect(timings[0].tokenTimings[1].effectiveEndMs, 3500);

      // l_002: 4000+500+300=4800, 6000+500+300=6800
      expect(timings[1].effectiveStartMs, 4800);
      expect(timings[1].effectiveEndMs, 6800);

      // l_003: 显式覆写生效 -> 8500..10200
      expect(timings[2].effectiveStartMs, 8500);
      expect(timings[2].effectiveEndMs, 10200);
    });

    test('负偏移自动钳位至 0，不产生负数时间戳', () {
      const notes = UserNotes(
        songId: 's1',
        updatedAt: '2026-12-03T00:00:00Z',
        lyricsOffsetMs: -2000,
      );

      final timings = AlignmentCalculator.compute(sampleLines, notes);
      expect(timings[0].effectiveStartMs, 0);
      expect(timings[0].effectiveEndMs, 1000);
    });

    test('alignLineToPosition 默认 cascade 模式顺延本句及后续句子', () {
      final baseNotes = UserNotes.empty('s1');
      final updated = AlignmentCalculator.alignLineToPosition(
        lines: sampleLines,
        currentNotes: baseNotes,
        lineIndex: 1, // l_002 原 4000ms -> 对齐到 4600ms (+600ms)
        targetPositionMs: 4600,
        cascade: true,
      );

      final timings = AlignmentCalculator.compute(sampleLines, updated);
      expect(timings[0].effectiveStartMs, 1000); // l_001 不受影响
      expect(timings[1].effectiveStartMs, 4600); // l_002 精确对齐
      expect(timings[2].effectiveStartMs, 7600); // l_003 顺延 +600ms
    });

    test('alignLineToPosition 单句模式仅调整本句不影响后续句子', () {
      final baseNotes = UserNotes.empty('s1');
      final updated = AlignmentCalculator.alignLineToPosition(
        lines: sampleLines,
        currentNotes: baseNotes,
        lineIndex: 1,
        targetPositionMs: 4600,
        cascade: false,
      );

      final timings = AlignmentCalculator.compute(sampleLines, updated);
      expect(timings[1].effectiveStartMs, 4600);
      expect(timings[1].effectiveEndMs, 6600);
      expect(timings[2].effectiveStartMs, 7000); // l_003 保持不变
    });

    test('findActiveLineIndex 准确返回当前高亮句，并在越过尾句/相邻边界/空行时无错位', () {
      final timings = AlignmentCalculator.compute(
        sampleLines,
        UserNotes.empty('s1'),
      );
      expect(AlignmentCalculator.findActiveLineIndex(timings, 500), -1);
      expect(AlignmentCalculator.findActiveLineIndex(timings, 1200), 0);
      expect(AlignmentCalculator.findActiveLineIndex(timings, 4500), 1);
      expect(AlignmentCalculator.findActiveLineIndex(timings, 8999), 2);
      // 超出歌词尾句结束时间后返回 -1，不再胡乱高亮最后一句
      expect(AlignmentCalculator.findActiveLineIndex(timings, 9001), -1);
      expect(AlignmentCalculator.findActiveLineIndex(timings, 180000), -1);

      // 相邻句首尾相接（end == next.start）时优先命中后一句，无差 1 句偏移
      const adjacentLines = [
        LineItem(id: 'a1', startMs: 1000, endMs: 4000, original: '第一句'),
        LineItem(id: 'a2', startMs: 4000, endMs: 7000, original: '第二句'),
        LineItem(id: 'a3', startMs: 7000, endMs: 8000, original: '   '),
        LineItem(id: 'a4', startMs: 8000, endMs: 10000, original: '第四句'),
      ];
      final adjTimings = AlignmentCalculator.compute(
        adjacentLines,
        UserNotes.empty('s2'),
      );
      expect(AlignmentCalculator.findActiveLineIndex(adjTimings, 4000), 1);
      // 空行不触发高亮错位
      expect(AlignmentCalculator.findActiveLineIndex(adjTimings, 7500), 1);
      expect(AlignmentCalculator.findActiveLineIndex(adjTimings, 8000), 3);

      // Game size 片段歌词时长不一致检测（需同时满足 差值>30s 且 跨度<音频*0.72）
      expect(
        AlignmentCalculator.isLyricsDurationMismatch(
          timings: timings,
          audioDurationMs: 240000,
        ),
        isTrue,
      );
      expect(
        AlignmentCalculator.isLyricsDurationMismatch(
          timings: timings,
          audioDurationMs: 15000,
        ),
        isFalse,
      );
      // 含长尾奏的正常完整版歌曲（240s 音频、歌词至 200s，差值 40s 但占比 83% >= 72%）：不误报
      const longOutroLines = [
        LineItem(id: 'o1', startMs: 10000, endMs: 15000, original: '第一句'),
        LineItem(id: 'o2', startMs: 195000, endMs: 200000, original: '尾句'),
      ];
      final longOutroTimings = AlignmentCalculator.compute(
        longOutroLines,
        UserNotes.empty('s3'),
      );
      expect(
        AlignmentCalculator.isLyricsDurationMismatch(
          timings: longOutroTimings,
          audioDurationMs: 240000,
        ),
        isFalse,
      );
    });

    test('单句显式覆写拉长或缩短句长时，句内 Token 按比例缩放并严格单调不越界', () {
      const scaledLines = [
        LineItem(
          id: 'l_scale',
          startMs: 1000,
          endMs: 3000, // origDur = 2000ms
          original: 'さくらひらりちる',
          tokens: [
            TokenItem(surface: 'さくら', startMs: 1000, endMs: 1400), // 0.0 -> 0.2
            TokenItem(surface: 'ひらり', startMs: 1400, endMs: 2400), // 0.2 -> 0.7
            TokenItem(surface: 'ちる', startMs: 2400, endMs: 3000), // 0.7 -> 1.0
          ],
        ),
      ];

      // 场景 A：拉长句长（2000ms -> 4000ms，且起点平移到 2000ms）
      const stretchNotes = UserNotes(
        songId: 's_scale',
        updatedAt: '2026-12-06T00:00:00Z',
        lineTimeOverrides: [
          LineTimeOverride(
            lineId: 'l_scale',
            startMs: 2000,
            endMs: 6000,
            source: 'manual',
          ),
        ],
      );
      final stretched = AlignmentCalculator.compute(scaledLines, stretchNotes);
      final sToks = stretched[0].tokenTimings;
      expect(stretched[0].effectiveStartMs, 2000);
      expect(stretched[0].effectiveEndMs, 6000);
      expect(sToks[0].effectiveStartMs, 2000);
      expect(sToks[0].effectiveEndMs, 2800);
      expect(sToks[1].effectiveStartMs, 2800);
      expect(sToks[1].effectiveEndMs, 4800);
      expect(sToks[2].effectiveStartMs, 4800);
      expect(sToks[2].effectiveEndMs, 6000);

      // 场景 B：缩短句长（2000ms -> 1000ms）
      const shrinkNotes = UserNotes(
        songId: 's_scale',
        updatedAt: '2026-12-06T00:00:00Z',
        lineTimeOverrides: [
          LineTimeOverride(
            lineId: 'l_scale',
            startMs: 1500,
            endMs: 2500,
            source: 'manual',
          ),
        ],
      );
      final shrunk = AlignmentCalculator.compute(scaledLines, shrinkNotes);
      final kToks = shrunk[0].tokenTimings;
      expect(shrunk[0].effectiveStartMs, 1500);
      expect(shrunk[0].effectiveEndMs, 2500);
      expect(kToks[0].effectiveStartMs, 1500);
      expect(kToks[0].effectiveEndMs, 1700);
      expect(kToks[1].effectiveStartMs, 1700);
      expect(kToks[1].effectiveEndMs, 2200);
      expect(kToks[2].effectiveStartMs, 2200);
      expect(kToks[2].effectiveEndMs, 2500);

      // 校验单调性与边界约束
      var prevEnd = shrunk[0].effectiveStartMs;
      for (final tok in kToks) {
        expect(tok.effectiveStartMs, greaterThanOrEqualTo(prevEnd));
        expect(tok.effectiveEndMs, greaterThanOrEqualTo(tok.effectiveStartMs));
        expect(tok.effectiveEndMs, lessThanOrEqualTo(shrunk[0].effectiveEndMs));
        prevEnd = tok.effectiveEndMs;
      }
    });

    test('仅覆写 startMs（模拟 tap_sync）且晚于旧 endMs 时保持合理原时长且 Token 同步平移', () {
      const tapLines = [
        LineItem(
          id: 'l_tap_1',
          startMs: 1000,
          endMs: 3000, // 原时长 2000ms
          original: '第一句',
          tokens: [
            TokenItem(surface: '第', startMs: 1000, endMs: 1500),
            TokenItem(surface: '一句', startMs: 1500, endMs: 3000),
          ],
        ),
        LineItem(
          id: 'l_tap_2',
          startMs: 10000,
          endMs: 12000,
          original: '第二句',
        ),
      ];

      // 仅覆写 startMs = 5000（晚于旧 endMs = 3000），endMs 为 null
      const tapNotes = UserNotes(
        songId: 's_tap',
        updatedAt: '2026-12-06T00:00:00Z',
        lineTimeOverrides: [
          LineTimeOverride(
            lineId: 'l_tap_1',
            startMs: 5000,
            source: 'tap_sync',
          ),
        ],
      );

      final timings = AlignmentCalculator.compute(tapLines, tapNotes);
      // 保持原时长 2000ms（5000..7000），绝不被压成 0 长度
      expect(timings[0].effectiveStartMs, 5000);
      expect(timings[0].effectiveEndMs, 7000);
      // Token 精确同步平移 +4000ms
      expect(timings[0].tokenTimings[0].effectiveStartMs, 5000);
      expect(timings[0].tokenTimings[0].effectiveEndMs, 5500);
      expect(timings[0].tokenTimings[1].effectiveStartMs, 5500);
      expect(timings[0].tokenTimings[1].effectiveEndMs, 7000);

      // 若下一句紧随其后产生重叠（如 startMs=9200，原时长 2000ms -> 11200 越过下句 10000），则收口至下句起点且不压成 0
      const overlapTapNotes = UserNotes(
        songId: 's_tap',
        updatedAt: '2026-12-06T00:00:00Z',
        lineTimeOverrides: [
          LineTimeOverride(
            lineId: 'l_tap_1',
            startMs: 9200,
            source: 'tap_sync',
          ),
        ],
      );
      final overlapTimings = AlignmentCalculator.compute(tapLines, overlapTapNotes);
      expect(overlapTimings[0].effectiveStartMs, 9200);
      expect(overlapTimings[0].effectiveEndMs, 10000);
      expect(overlapTimings[0].tokenTimings.first.effectiveStartMs, 9200);
      expect(overlapTimings[0].tokenTimings.last.effectiveEndMs, 10000);
    });

    test('仅改变全局偏移或 cascadeDeltaMs（句长不变）时，Token 精确纯平移与旧行为一致', () {
      const shiftLines = [
        LineItem(
          id: 'l_shift_1',
          startMs: 1000,
          endMs: 3000,
          original: '第一句',
          tokens: [
            TokenItem(surface: '第', startMs: 1000, endMs: 1600),
            TokenItem(surface: '一句', startMs: 1600, endMs: 3000),
          ],
        ),
        LineItem(
          id: 'l_shift_2',
          startMs: 4000,
          endMs: 6500,
          original: '第二句',
          tokens: [
            TokenItem(surface: '第', startMs: 4000, endMs: 4750),
            TokenItem(surface: '二句', startMs: 4750, endMs: 6500),
          ],
        ),
      ];

      const notes = UserNotes(
        songId: 's_shift',
        updatedAt: '2026-12-06T00:00:00Z',
        lyricsOffsetMs: 400,
        lineTimeOverrides: [
          LineTimeOverride(
            lineId: 'l_shift_2',
            cascadeDeltaMs: 600,
            source: 'cascade',
          ),
        ],
      );

      final timings = AlignmentCalculator.compute(shiftLines, notes);
      // l_shift_1：全局 +400ms 纯平移
      expect(timings[0].effectiveStartMs, 1400);
      expect(timings[0].effectiveEndMs, 3400);
      expect(timings[0].tokenTimings[0].effectiveStartMs, 1400);
      expect(timings[0].tokenTimings[0].effectiveEndMs, 2000);
      expect(timings[0].tokenTimings[1].effectiveStartMs, 2000);
      expect(timings[0].tokenTimings[1].effectiveEndMs, 3400);

      // l_shift_2：全局 +400ms + cascade +600ms = +1000ms 纯平移
      expect(timings[1].effectiveStartMs, 5000);
      expect(timings[1].effectiveEndMs, 7500);
      expect(timings[1].tokenTimings[0].effectiveStartMs, 5000);
      expect(timings[1].tokenTimings[0].effectiveEndMs, 5750);
      expect(timings[1].tokenTimings[1].effectiveStartMs, 5750);
      expect(timings[1].tokenTimings[1].effectiveEndMs, 7500);
    });

    test('已有绝对覆写的句子调用 cascade 对齐时保留原句长并同步平移本句与后续句子', () {
      // l_002 原本为 4000..6000，用户曾对其手动设置绝对覆写 5000..7000（句长 2000ms）
      const notesWithAbsOverride = UserNotes(
        songId: 's_cascade_abs',
        updatedAt: '2026-12-06T00:00:00Z',
        lineTimeOverrides: [
          LineTimeOverride(
            lineId: 'l_002',
            startMs: 5000,
            endMs: 7000,
            source: 'manual',
          ),
        ],
      );

      // 再次以 cascade=true 将 l_002 对齐到 4600ms（delta = 4600 - 5000 = -400ms）
      final updated = AlignmentCalculator.alignLineToPosition(
        lines: sampleLines,
        currentNotes: notesWithAbsOverride,
        lineIndex: 1,
        targetPositionMs: 4600,
        cascade: true,
      );

      final timings = AlignmentCalculator.compute(sampleLines, updated);
      // l_001 不受影响
      expect(timings[0].effectiveStartMs, 1000);
      expect(timings[0].effectiveEndMs, 3000);
      // l_002 精确落在 4600..6600（原 2000ms 句长保留）
      expect(timings[1].effectiveStartMs, 4600);
      expect(timings[1].effectiveEndMs, 6600);
      // l_003（原 7000..9000）同步前移 -400ms -> 6600..8600
      expect(timings[2].effectiveStartMs, 6600);
      expect(timings[2].effectiveEndMs, 8600);
    });
  });
}
