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
    final lineStarts = List<int>.filled(lines.length, 0);
    final lineEnds = List<int>.filled(lines.length, 0);
    final lineIsEmpty = List<bool>.filled(lines.length, false);
    final singleStartOnly = List<bool>.filled(lines.length, false);

    // 第一遍扫描：按三层协议计算每句初步有效起止时间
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
        final ovStart = ov.startMs;
        final ovEnd = ov.endMs;
        if (ovStart != null && ovEnd == null) {
          // 仅覆写 startMs（如 tap_sync）：按原句时长顺延，避免旧 effEnd < effStart 被压成 0 长度
          final origLineDur =
              line.endMs > line.startMs ? line.endMs - line.startMs : 0;
          effStart = ovStart < 0 ? 0 : ovStart;
          effEnd = effStart + origLineDur;
          singleStartOnly[i] = true;
        } else {
          if (ovStart != null) {
            effStart = ovStart;
          }
          if (ovEnd != null) {
            effEnd = ovEnd;
          }
        }
      }

      if (effStart < 0) effStart = 0;
      if (effEnd < effStart) effEnd = effStart;

      lineStarts[i] = effStart;
      lineEnds[i] = effEnd;
      lineIsEmpty[i] = line.original.trim().isEmpty && line.tokens.isEmpty;
    }

    // 第二遍扫描：对仅覆写 startMs 的行，若顺延后与紧随其后的下一非空句重叠，则自然收口并保留至少 100ms（或原句时长）
    for (var i = 0; i < lines.length; i++) {
      if (!singleStartOnly[i]) continue;
      final effStart = lineStarts[i];
      final effEnd = lineEnds[i];
      int? nextStart;
      for (var j = i + 1; j < lines.length; j++) {
        if (!lineIsEmpty[j]) {
          nextStart = lineStarts[j];
          break;
        }
      }
      if (nextStart != null && nextStart > effStart && effEnd > nextStart) {
        final origLineDur = lines[i].endMs > lines[i].startMs
            ? lines[i].endMs - lines[i].startMs
            : 0;
        final minKeep = origLineDur < 100 ? origLineDur : 100;
        final minEnd = effStart + minKeep;
        lineEnds[i] = nextStart >= minEnd ? nextStart : minEnd;
      }
    }

    // 第三遍扫描：计算句内逐词时间轴（句长变化时两点线性映射缩放，否则纯平移，并严格钳位与单调保护）
    final results = <EffectiveLineTiming>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final effStart = lineStarts[i];
      final effEnd = lineEnds[i];
      final origStart = line.startMs;
      final origEnd = line.endMs;
      final origDur = origEnd - origStart;
      final effDur = effEnd - effStart;

      final tokenTimings = <EffectiveTokenTiming>[];
      var prevEnd = effStart;
      for (var t = 0; t < line.tokens.length; t++) {
        final tok = line.tokens[t];
        int tStart;
        int tEnd;
        if (origDur > 0 && effDur != origDur) {
          final ratioStart =
              ((tok.startMs - origStart) / origDur).clamp(0.0, 1.0);
          final ratioEnd =
              ((tok.endMs - origStart) / origDur).clamp(0.0, 1.0);
          tStart = effStart + (ratioStart * effDur).round();
          tEnd = effStart + (ratioEnd * effDur).round();
        } else {
          final tokenShift = effStart - origStart;
          tStart = tok.startMs + tokenShift;
          tEnd = tok.endMs + tokenShift;
        }

        if (tStart < effStart) tStart = effStart;
        if (tStart < prevEnd) tStart = prevEnd;
        if (tStart > effEnd) tStart = effEnd;
        if (tEnd < tStart) tEnd = tStart;
        if (tEnd > effEnd) tEnd = effEnd;

        prevEnd = tEnd;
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
          isEmpty: lineIsEmpty[i],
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
        final oldStart = existing.startMs;
        final oldEnd = existing.endMs;
        if (oldStart != null || oldEnd != null) {
          final int? nextStart = oldStart != null
              ? ((oldStart + delta) < 0 ? 0 : (oldStart + delta))
              : null;
          final int? nextEnd = oldEnd != null
              ? ((oldEnd + delta) < (nextStart ?? 0)
                  ? (nextStart ?? 0)
                  : (oldEnd + delta))
              : null;
          updatedOverrides[existingIdx] = existing.copyWith(
            cascadeDeltaMs: existing.cascadeDeltaMs + delta,
            startMs: nextStart,
            endMs: nextEnd,
            source: 'cascade',
          );
        } else {
          updatedOverrides[existingIdx] = existing.copyWith(
            cascadeDeltaMs: existing.cascadeDeltaMs + delta,
            source: 'cascade',
          );
        }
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
