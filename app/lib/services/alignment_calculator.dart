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
  final List<EffectiveTokenTiming> tokenTimings;

  const EffectiveLineTiming({
    required this.lineId,
    required this.lineIndex,
    required this.effectiveStartMs,
    required this.effectiveEndMs,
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
          tokenTimings: List.unmodifiable(tokenTimings),
        ),
      );
    }

    return List.unmodifiable(results);
  }

  /// 根据当前播放位置（ms）查找高亮歌词句索引；若尚未进入第一句返回 -1。
  static int findActiveLineIndex(
    List<EffectiveLineTiming> timings,
    int positionMs,
  ) {
    if (timings.isEmpty) return -1;
    var active = -1;
    for (var i = 0; i < timings.length; i++) {
      final t = timings[i];
      if (positionMs >= t.effectiveStartMs && positionMs <= t.effectiveEndMs) {
        return i;
      }
      if (positionMs >= t.effectiveStartMs) {
        active = i;
      }
    }
    return active;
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
