import 'package:flutter/material.dart';

import '../../models/song_data.dart';
import '../../models/user_notes.dart';
import '../../services/alignment_calculator.dart';
import '../../services/audio_engine.dart';

/// 四层歌词显示配置。
class LyricsLayerConfig {
  final bool showOriginal;
  final bool showFurigana;
  final bool showRomaji;
  final bool showTranslation;

  const LyricsLayerConfig({
    this.showOriginal = true,
    this.showFurigana = true,
    this.showRomaji = true,
    this.showTranslation = true,
  });

  static const LyricsLayerConfig beginner = LyricsLayerConfig(
    showOriginal: true,
    showFurigana: true,
    showRomaji: true,
    showTranslation: true,
  );

  static const LyricsLayerConfig intermediate = LyricsLayerConfig(
    showOriginal: true,
    showFurigana: true,
    showRomaji: false,
    showTranslation: true,
  );

  static const LyricsLayerConfig blind = LyricsLayerConfig(
    showOriginal: true,
    showFurigana: false,
    showRomaji: false,
    showTranslation: false,
  );

  LyricsLayerConfig copyWith({
    bool? showOriginal,
    bool? showFurigana,
    bool? showRomaji,
    bool? showTranslation,
  }) {
    return LyricsLayerConfig(
      showOriginal: showOriginal ?? this.showOriginal,
      showFurigana: showFurigana ?? this.showFurigana,
      showRomaji: showRomaji ?? this.showRomaji,
      showTranslation: showTranslation ?? this.showTranslation,
    );
  }
}

/// 滚动高亮歌词列表：支持四层开关、节奏标记视觉区分、特殊唱音提示、单句循环与 A-B 选点。
class LyricsView extends StatefulWidget {
  final List<LineItem> lines;
  final List<EffectiveLineTiming> timings;
  final UserNotes userNotes;
  final LyricsLayerConfig layerConfig;
  final int activeLineIndex;
  final int? selectedLineIndex;
  final AudioEngineState engineState;
  final int? pendingAbStartIndex;

  final ValueChanged<int> onLineTap;
  final ValueChanged<int> onToggleSingleLoop;
  final ValueChanged<int> onSetAbPoint;
  final ValueChanged<int> onOpenLineDetail;
  final void Function(int lineIndex, TokenItem token) onTokenTap;

  const LyricsView({
    super.key,
    required this.lines,
    required this.timings,
    required this.userNotes,
    required this.layerConfig,
    required this.activeLineIndex,
    required this.selectedLineIndex,
    required this.engineState,
    required this.pendingAbStartIndex,
    required this.onLineTap,
    required this.onToggleSingleLoop,
    required this.onSetAbPoint,
    required this.onOpenLineDetail,
    required this.onTokenTap,
  });

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  final List<GlobalKey> _lineKeys = [];

  @override
  void initState() {
    super.initState();
    _syncKeys();
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lines.length != widget.lines.length) {
      _syncKeys();
    }
    if (oldWidget.activeLineIndex != widget.activeLineIndex &&
        widget.activeLineIndex >= 0 &&
        widget.activeLineIndex < _lineKeys.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _lineKeys[widget.activeLineIndex].currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            alignment: 0.35,
          );
        }
      });
    }
  }

  void _syncKeys() {
    _lineKeys
      ..clear()
      ..addAll(List.generate(widget.lines.length, (_) => GlobalKey()));
  }

  String _formatMs(int ms) {
    final totalSec = ms ~/ 1000;
    final min = totalSec ~/ 60;
    final sec = totalSec % 60;
    final tenths = (ms % 1000) ~/ 100;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}.$tenths';
  }

  ReadingOverride? _findReadingOverride(String lineId, int tokenIndex) {
    for (final ov in widget.userNotes.readingOverrides) {
      if (ov.lineId == lineId && ov.tokenIndex == tokenIndex) {
        return ov;
      }
    }
    return null;
  }

  bool _hasBreathMarkAfter(String lineId, int tokenIndex) {
    for (final b in widget.userNotes.breathMarks) {
      if (b.lineId == lineId && b.afterTokenIndex == tokenIndex) {
        return true;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.lines.isEmpty) {
      return const Center(
        child: Text(
          '该歌曲暂无结构化歌词数据',
          style: TextStyle(color: Colors.white54),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 80),
      itemCount: widget.lines.length,
      itemBuilder: (context, index) {
        final line = widget.lines[index];
        final timing = index < widget.timings.length ? widget.timings[index] : null;
        final isActive = index == widget.activeLineIndex;
        final isSelected = index == widget.selectedLineIndex;
        final isSingleLooping =
            widget.engineState.loopMode == LoopMode.singleLine &&
                widget.engineState.loopLineIndex == index;
        final isInAbRange = widget.engineState.loopMode == LoopMode.abRange &&
            widget.engineState.abStartLineIndex != null &&
            widget.engineState.abEndLineIndex != null &&
            index >= widget.engineState.abStartLineIndex! &&
            index <= widget.engineState.abEndLineIndex!;
        final isPendingA = widget.pendingAbStartIndex == index;

        return KeyedSubtree(
          key: _lineKeys[index],
          child: _buildLineCard(
            context: context,
            index: index,
            line: line,
            timing: timing,
            isActive: isActive,
            isSelected: isSelected,
            isSingleLooping: isSingleLooping,
            isInAbRange: isInAbRange,
            isPendingA: isPendingA,
          ),
        );
      },
    );
  }

  Widget _buildLineCard({
    required BuildContext context,
    required int index,
    required LineItem line,
    required EffectiveLineTiming? timing,
    required bool isActive,
    required bool isSelected,
    required bool isSingleLooping,
    required bool isInAbRange,
    required bool isPendingA,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    final bgColor = isActive
        ? primary.withValues(alpha: 0.16)
        : isInAbRange
            ? Colors.teal.withValues(alpha: 0.12)
            : isSelected
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.transparent;
    final borderColor = isActive
        ? primary.withValues(alpha: 0.7)
        : isSingleLooping
            ? Colors.amber.withValues(alpha: 0.75)
            : isInAbRange || isPendingA
                ? Colors.tealAccent.withValues(alpha: 0.55)
                : Colors.white.withValues(alpha: 0.06);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor, width: isActive ? 1.5 : 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => widget.onLineTap(index),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    timing != null ? _formatMs(timing.effectiveStartMs) : '--:--',
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: isActive ? primary : Colors.white38,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (isSingleLooping) ...[
                    const SizedBox(width: 8),
                    _miniTag('单句循环', Colors.amber),
                  ],
                  if (isInAbRange) ...[
                    const SizedBox(width: 8),
                    _miniTag('A-B 区间', Colors.tealAccent),
                  ] else if (isPendingA) ...[
                    const SizedBox(width: 8),
                    _miniTag('已设 A 点', Colors.tealAccent),
                  ],
                  const Spacer(),
                  IconButton(
                    tooltip: isSingleLooping ? '取消单句循环' : '单句循环（含吸气缓冲）',
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    color: isSingleLooping ? Colors.amber : Colors.white54,
                    onPressed: () => widget.onToggleSingleLoop(index),
                    icon: const Icon(Icons.repeat_one_rounded),
                  ),
                  IconButton(
                    tooltip: widget.pendingAbStartIndex == null
                        ? '设为 A-B 循环起点 A'
                        : '设为 A-B 循环终点 B',
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    color: (isInAbRange || isPendingA)
                        ? Colors.tealAccent
                        : Colors.white54,
                    onPressed: () => widget.onSetAbPoint(index),
                    icon: const Icon(Icons.linear_scale_rounded),
                  ),
                  IconButton(
                    tooltip: '单句精读（直译/语法/慢速朗读）',
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    color: Colors.white54,
                    onPressed: () => widget.onOpenLineDetail(index),
                    icon: const Icon(Icons.menu_book_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (line.tokens.isNotEmpty)
                Wrap(
                  spacing: 6,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.end,
                  children: [
                    for (var tIdx = 0; tIdx < line.tokens.length; tIdx++) ...[
                      _buildTokenChip(
                        context: context,
                        lineIndex: index,
                        lineId: line.id,
                        tokenIndex: tIdx,
                        token: line.tokens[tIdx],
                        isActiveLine: isActive,
                      ),
                      if (_hasBreathMarkAfter(line.id, tIdx))
                        const Padding(
                          padding: EdgeInsets.only(bottom: 4),
                          child: Text(
                            'V',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: Colors.lightGreenAccent,
                            ),
                          ),
                        ),
                    ],
                  ],
                )
              else if (widget.layerConfig.showOriginal)
                Text(
                  line.original,
                  style: TextStyle(
                    fontSize: isActive ? 20 : 17,
                    fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              if (widget.layerConfig.showTranslation &&
                  line.translationNatural.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  line.translationNatural,
                  style: TextStyle(
                    fontSize: 13.5,
                    color: isActive ? Colors.white.withValues(alpha: 0.9) : Colors.white60,
                    height: 1.4,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTokenChip({
    required BuildContext context,
    required int lineIndex,
    required String lineId,
    required int tokenIndex,
    required TokenItem token,
    required bool isActiveLine,
  }) {
    final override = _findReadingOverride(lineId, tokenIndex);
    final reading =
        (override != null && override.customReading.isNotEmpty)
            ? override.customReading
            : token.reading;
    final romaji =
        (override != null && override.customRomaji.isNotEmpty)
            ? override.customRomaji
            : token.romaji;

    // 若振假名与原文完全一致且并非特殊唱音，仍可按需展示或轻量化，避免视觉冗余
    final showFuriganaText = widget.layerConfig.showFurigana &&
        reading.isNotEmpty &&
        (reading != token.surface || token.isAteji);

    // 节奏标记下划线颜色：促音(琥珀) / 长音(青) / 拨音(紫)
    Color? rhythmColor;
    if (token.hasSokuon) {
      rhythmColor = Colors.amber;
    } else if (token.hasChouon) {
      rhythmColor = Colors.cyanAccent;
    } else if (token.hasHatsuon) {
      rhythmColor = Colors.purpleAccent;
    }

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => widget.onTokenTap(lineIndex, token),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
          decoration: BoxDecoration(
            color: token.isAteji
                ? Colors.pinkAccent.withValues(alpha: 0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: rhythmColor != null
                ? Border(
                    bottom: BorderSide(
                      color: rhythmColor.withValues(alpha: 0.85),
                      width: 2,
                    ),
                  )
                : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showFuriganaText)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      reading,
                      style: TextStyle(
                        fontSize: 11,
                        color: token.isAteji
                            ? Colors.pinkAccent
                            : (isActiveLine ? Colors.white70 : Colors.white54),
                        fontWeight:
                            token.isAteji ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    if (token.isAteji)
                      const Padding(
                        padding: EdgeInsets.only(left: 2),
                        child: Text(
                          '★',
                          style: TextStyle(
                            fontSize: 9,
                            color: Colors.pinkAccent,
                          ),
                        ),
                      ),
                  ],
                ),
              if (widget.layerConfig.showOriginal)
                Text(
                  token.surface,
                  style: TextStyle(
                    fontSize: isActiveLine ? 20 : 17,
                    fontWeight: isActiveLine ? FontWeight.w700 : FontWeight.w500,
                    color: isActiveLine ? Colors.white : Colors.white.withValues(alpha: 0.88),
                  ),
                ),
              if (widget.layerConfig.showRomaji && romaji.isNotEmpty)
                Text(
                  romaji,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: isActiveLine ? Colors.white60 : Colors.white38,
                  ),
                ),
              if (token.rhythmTags.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: token.rhythmTags.map((tag) {
                      final (ch, col) = switch (tag) {
                        'sokuon' => ('促', Colors.amber),
                        'chouon' => ('长', Colors.cyanAccent),
                        'hatsuon' => ('拨', Colors.purpleAccent),
                        _ => (tag, Colors.white54),
                      };
                      return Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 1.5),
                        child: Text(
                          ch,
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            color: col,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _miniTag(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
