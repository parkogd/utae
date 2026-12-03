import '../models/song_data.dart';
import '../models/user_notes.dart';

/// 经过三层手动对轴计算后的单句与逐词有效时间轴。
class EffectiveTokenTiming {
  final int tokenIndex;
  final int effectiveStartMs;
  final int effectiveEndMs;

  const EffectiveTokenTiming({
    required this.tokenIndex,
    required this.effectiveStartMs,
    required this.effectiveEndMs,
  });
}

class EffectiveLineTiming {
  final String lineId;
  final int lineIndex;
  final int effectiveStartMs;
  final int effectiveEndMs;
  final bool isEmpty;
  final List<EffectiveTokenTiming> tokenTimings;

  const EffectiveLineTiming({
    required this.lineId,
    required this.lineIndex,
    required this.effectiveStartMs,
    required this.effectiveEndMs,
    this.isEmpty = false,
    required this.tokenTimings,
  });
}

/// SPEC.md 3.3 三层手动对轴协议计算器（纯 Dart，无原生依赖）：
/// 1. 全局叠加 `notes.lyricsOffsetMs`；
/// 2. 按句序累积叠加 `line_time_overrides[].cascade_delta_ms`（从该 line_id 起后续全部顺延）；
/// 3. 最后对指定 line_id 应用显式 `start_ms` / `end_ms` 覆写。
class AlignmentCalculator {
  const AlignmentCalculator._();

  static List<EffectiveLineTiming> compute(
    List<LineItem> lines,
    UserNotes notes,
  ) {
    final overrideMap = <String, LineTimeOverride>{};
    for (final ov in notes.lineTimeOverrides) {
      if (ov.lineId.isNotEmpty) {
        overrideMap[ov.lineId] = ov;
      }
    }

    var cumulativeCascadeMs = 0;
    final results = <EffectiveLineTiming>[];

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final ov = overrideMap[line.id];

      // 第 2 层：从该句起累积 cascade_delta_ms
      if (ov != null && ov.cascadeDeltaMs != 0) {
        cumulativeCascadeMs += ov.cascadeDeltaMs;
      }

      // 第 1 层 + 第 2 层
      final baseDelta = notes.lyricsOffsetMs + cumulativeCascadeMs;
      var effStart = line.startMs + baseDelta;
      var effEnd = line.endMs + baseDelta;

      // 第 3 层：显式单句覆写优先
      if (ov != null) {
        if (ov.startMs != null) {
          effStart = ov.startMs!;
        }
        if (ov.endMs != null) {
          effEnd = ov.endMs!;
        }
      }

      if (effStart < 0) effStart = 0;
      if (effEnd < effStart) effEnd = effStart;

      // 计算逐词同步平移（以句首最终有效偏移为准）
      final tokenShift = effStart - line.startMs;
      final tokenTimings = <EffectiveTokenTiming>[];
      for (var t = 0; t < line.tokens.length; t++) {
        final tok = line.tokens[t];
        var tStart = tok.startMs + tokenShift;
        var tEnd = tok.endMs + tokenShift;
        if (tStart < 0) tStart = 0;
        if (tEnd < tStart) tEnd = tStart;
        tokenTimings.add(
          EffectiveTokenTiming(
            tokenIndex: t,
            effectiveStartMs: tStart,
            effectiveEndMs: tEnd,
          ),
        );
      }

      results.add(
        EffectiveLineTiming(
          lineId: line.id,
          lineIndex: i,
          effectiveStartMs: effStart,
          effectiveEndMs: effEnd,
          isEmpty: line.original.trim().isEmpty && line.tokens.isEmpty,
          tokenTimings: List.unmodifiable(tokenTimings),
        ),
      );
    }

    return List.unmodifiable(results);
  }

  /// 检测歌词时长是否显著短于音频总时长（疑似 Game size 片段歌词）。
  /// 需同时满足「差值 > 30000ms」且「歌词总跨度 < 音频总时长 * 0.72」，避免误伤正常歌曲长前奏/长尾奏。
  static bool isLyricsDurationMismatch({
    required List<EffectiveLineTiming> timings,
    required int audioDurationMs,
    int thresholdMs = 30000,
    double maxSpanRatio = 0.72,
  }) {
    if (timings.isEmpty || audioDurationMs <= 0) return false;
    var lastEndMs = 0;
    for (final t in timings) {
      if (!t.isEmpty && t.effectiveEndMs > lastEndMs) {
        lastEndMs = t.effectiveEndMs;
      }
    }
    return lastEndMs > 0 &&
        (audioDurationMs - lastEndMs) > thresholdMs &&
        lastEndMs < (audioDurationMs * maxSpanRatio);
  }

  /// 根据当前播放位置（ms）查找高亮歌词句索引：
  /// - 尚未进入第一句或已超出尾句结束时间时返回 -1（避免片段版歌词播到后段仍死盯最后一句）；
  /// - 自动跳过空占位行；
  /// - 相邻句首尾相接（`line[i].end == line[i+1].start`）时优先命中后一句，避免边界差 1 句偏移。
  static int findActiveLineIndex(
    List<EffectiveLineTiming> timings,
    int positionMs,
  ) {
    if (timings.isEmpty || positionMs < 0) return -1;

    var lastNonEmptyEndMs = -1;
    for (var i = timings.length - 1; i >= 0; i--) {
      if (!timings[i].isEmpty) {
        lastNonEmptyEndMs = timings[i].effectiveEndMs;
        break;
      }
    }
    if (lastNonEmptyEndMs < 0 || positionMs > lastNonEmptyEndMs) {
      return -1;
    }

    var exactMatch = -1;
    var lastPassed = -1;
    for (var i = 0; i < timings.length; i++) {
      final t = timings[i];
      if (t.isEmpty) continue;
      if (positionMs >= t.effectiveStartMs && positionMs <= t.effectiveEndMs) {
        exactMatch = i;
      }
      if (positionMs >= t.effectiveStartMs) {
        lastPassed = i;
      }
    }
    if (exactMatch >= 0) return exactMatch;
    return lastPassed;
  }

  /// 「将当前句对齐到此播放点」便捷构造器：
  /// - [cascade] == true（默认）：为该句写入/累加 `cascade_delta_ms`，使本句及后续句子整体顺延对齐；
  /// - [cascade] == false：仅对该句写入显式 `start_ms` / `end_ms` 覆写，不影响后续句子。
  static UserNotes alignLineToPosition({
    required List<LineItem> lines,
    required UserNotes currentNotes,
    required int lineIndex,
    required int targetPositionMs,
    bool cascade = true,
  }) {
    if (lineIndex < 0 || lineIndex >= lines.length) {
      return currentNotes;
    }
    final clampedTarget = targetPositionMs < 0 ? 0 : targetPositionMs;
    final timings = compute(lines, currentNotes);
    final currentTiming = timings[lineIndex];
    final line = lines[lineIndex];
    final delta = clampedTarget - currentTiming.effectiveStartMs;

    final updatedOverrides =
        List<LineTimeOverride>.from(currentNotes.lineTimeOverrides);
    final existingIdx =
        updatedOverrides.indexWhere((o) => o.lineId == line.id);

    if (cascade) {
      if (existingIdx >= 0) {
        final existing = updatedOverrides[existingIdx];
        updatedOverrides[existingIdx] = existing.copyWith(
          cascadeDeltaMs: existing.cascadeDeltaMs + delta,
          clearStartMs: true,
          clearEndMs: true,
          source: 'cascade',
        );
      } else {
        updatedOverrides.add(
          LineTimeOverride(
            lineId: line.id,
            cascadeDeltaMs: delta,
            source: 'cascade',
          ),
        );
      }
    } else {
      final duration = (currentTiming.effectiveEndMs - currentTiming.effectiveStartMs)
          .clamp(0, 1 << 30);
      final newStart = clampedTarget;
      final newEnd = newStart + duration;
      if (existingIdx >= 0) {
        final existing = updatedOverrides[existingIdx];
        updatedOverrides[existingIdx] = existing.copyWith(
          startMs: newStart,
          endMs: newEnd,
          source: 'manual',
        );
      } else {
        updatedOverrides.add(
          LineTimeOverride(
            lineId: line.id,
            startMs: newStart,
            endMs: newEnd,
            source: 'manual',
          ),
        );
      }
    }

    return currentNotes.copyWith(
      lineTimeOverrides: List.unmodifiable(updatedOverrides),
    );
  }
}
