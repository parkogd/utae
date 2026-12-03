import 'dart:math' as math;
import 'dart:ui' show FontVariation;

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
  static final RegExp _kanjiRe = RegExp(r'[\u4e00-\u9fff\u3400-\u4dbf々]');
  static const List<String> _jpFontFallback = [
    'Yu Gothic UI',
    'Meiryo',
    'Microsoft YaHei UI',
    'Noto Sans CJK SC',
  ];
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
        final isEmptyLine =
            line.original.trim().isEmpty && line.tokens.isEmpty;
        if (isEmptyLine) {
          return KeyedSubtree(
            key: _lineKeys[index],
            child: const SizedBox.shrink(),
          );
        }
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
                _buildAlignedTokenRow(
                  context: context,
                  index: index,
                  line: line,
                  timing: timing,
                  isActive: isActive,
                )
              else if (widget.layerConfig.showOriginal)
                SizedBox(
                  width: double.infinity,
                  child: Text(
                    line.original,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: 'NotoSansJP',
                      fontFamilyFallback: _jpFontFallback,
                      fontSize: isActive ? 25 : 18.5,
                      fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
                      fontVariations: [
                        FontVariation('wght', isActive ? 600 : 500),
                      ],
                      letterSpacing: isActive ? 1.1 : 0.8,
                      color: isActive
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.82),
                      height: 1.35,
                    ),
                  ),
                ),
              if (widget.layerConfig.showTranslation &&
                  line.translationNatural.isNotEmpty) ...[
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: Text(
                    line.translationNatural,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: 'NotoSansJP',
                      fontFamilyFallback: _jpFontFallback,
                      fontSize: 15,
                      fontWeight: FontWeight.w400,
                      fontVariations: const [FontVariation('wght', 400)],
                      color: isActive
                          ? Colors.white.withValues(alpha: 0.92)
                          : Colors.white60,
                      height: 1.55,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 四层对齐舒展排版 + 逐词卡拉 OK 同步高亮（严禁使用 FittedBox / Transform.scale 压缩字形）。
  Widget _buildAlignedTokenRow({
    required BuildContext context,
    required int index,
    required LineItem line,
    required EffectiveLineTiming? timing,
    required bool isActive,
  }) {
    final posMs = widget.engineState.position.inMilliseconds;
    // 固定清晰字号（高亮句 25px / 非高亮句 18.5px），自然换行绝不横向挤压字形
    final baseSurfaceFontSize = isActive ? 25.0 : 18.5;

    // 统一计算本行是否需要预留振假名/罗马音槽位，确保所有 Token 基线严格水平对齐
    var lineHasFurigana = false;
    var lineHasRomaji = false;
    for (var tIdx = 0; tIdx < line.tokens.length; tIdx++) {
      final tok = line.tokens[tIdx];
      final ov = _findReadingOverride(line.id, tIdx);
      final reading = (ov != null && ov.customReading.isNotEmpty)
          ? ov.customReading
          : tok.reading;
      final romaji = (ov != null && ov.customRomaji.isNotEmpty)
          ? ov.customRomaji
          : tok.romaji;
      if (_shouldShowFurigana(tok, reading)) {
        lineHasFurigana = true;
      }
      if (widget.layerConfig.showRomaji && romaji.isNotEmpty) {
        lineHasRomaji = true;
      }
    }

    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.center,
        runAlignment: WrapAlignment.center,
        spacing: 8,
        runSpacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (var tIdx = 0; tIdx < line.tokens.length; tIdx++) ...[
            _buildTokenChip(
              context: context,
              lineIndex: index,
              lineId: line.id,
              tokenIndex: tIdx,
              token: line.tokens[tIdx],
              tokenTiming: (timing != null && tIdx < timing.tokenTimings.length)
                  ? timing.tokenTimings[tIdx]
                  : null,
              positionMs: posMs,
              isActiveLine: isActive,
              surfaceFontSize: baseSurfaceFontSize,
              reserveFuriganaSlot: lineHasFurigana,
              reserveRomajiSlot: lineHasRomaji,
            ),
            if (_hasBreathMarkAfter(line.id, tIdx))
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 2),
                child: Text(
                  'V',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: Colors.lightGreenAccent,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  bool _shouldShowFurigana(TokenItem token, String reading) {
    if (!widget.layerConfig.showFurigana || reading.isEmpty) return false;
    if (token.isAteji) return true;
    return _kanjiRe.hasMatch(token.surface) && reading != token.surface;
  }

  Widget _buildKaraokeText({
    required String text,
    required TextStyle baseStyle,
    required Color sungColor,
    required Color unsungColor,
    required double progress,
  }) {
    if (progress <= 0.0) {
      return Text(text, style: baseStyle.copyWith(color: unsungColor));
    }
    if (progress >= 1.0) {
      return Text(text, style: baseStyle.copyWith(color: sungColor));
    }
    final p = progress.clamp(0.0, 1.0);
    return ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback: (bounds) => LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [sungColor, sungColor, unsungColor, unsungColor],
        stops: [0.0, p, p, 1.0],
      ).createShader(bounds),
      child: Text(text, style: baseStyle.copyWith(color: Colors.white)),
    );
  }

  Widget _buildTokenChip({
    required BuildContext context,
    required int lineIndex,
    required String lineId,
    required int tokenIndex,
    required TokenItem token,
    required EffectiveTokenTiming? tokenTiming,
    required int positionMs,
    required bool isActiveLine,
    required double surfaceFontSize,
    required bool reserveFuriganaSlot,
    required bool reserveRomajiSlot,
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

    final showFuriganaText = _shouldShowFurigana(token, reading);
    final showRomajiText = widget.layerConfig.showRomaji && romaji.isNotEmpty;

    // 计算当前分词的卡拉 OK 进度（0.0=未唱, 0..1=正在唱扫色, 1.0=已唱过）
    double karaokeProgress = 0.0;
    var isCurrentlySinging = false;
    if (isActiveLine && tokenTiming != null) {
      if (positionMs >= tokenTiming.effectiveEndMs) {
        karaokeProgress = 1.0;
      } else if (positionMs > tokenTiming.effectiveStartMs) {
        final span = math.max(
          1,
          tokenTiming.effectiveEndMs - tokenTiming.effectiveStartMs,
        );
        karaokeProgress =
            ((positionMs - tokenTiming.effectiveStartMs) / span).clamp(0.0, 1.0);
        isCurrentlySinging = true;
      }
    }

    final primary = Theme.of(context).colorScheme.primary;
    final sungColor = Color.lerp(primary, Colors.cyanAccent, 0.35) ?? primary;
    final unsungSurfaceColor = isActiveLine
        ? Colors.white
        : Colors.white.withValues(alpha: 0.80);
    final furiganaColor = token.isAteji
        ? Colors.pinkAccent
        : (karaokeProgress > 0.0
            ? sungColor.withValues(alpha: 0.96)
            : (isActiveLine ? Colors.white.withValues(alpha: 0.82) : Colors.white60));
    final romajiColor = karaokeProgress > 0.0
        ? sungColor.withValues(alpha: 0.90)
        : (isActiveLine ? Colors.white70 : Colors.white54);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => widget.onTokenTap(lineIndex, token),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
          decoration: BoxDecoration(
            color: isCurrentlySinging
                ? primary.withValues(alpha: 0.18)
                : token.isAteji
                    ? Colors.pinkAccent.withValues(alpha: 0.12)
                    : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (reserveFuriganaSlot) ...[
                SizedBox(
                  height: 17,
                  child: showFuriganaText
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              reading,
                              style: TextStyle(
                                fontFamily: 'NotoSansJP',
                                fontFamilyFallback: _jpFontFallback,
                                fontSize: 12,
                                height: 1.25,
                                color: furiganaColor,
                                fontWeight: token.isAteji || isCurrentlySinging
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                fontVariations: [
                                  FontVariation(
                                    'wght',
                                    token.isAteji || isCurrentlySinging
                                        ? 600
                                        : 500,
                                  ),
                                ],
                              ),
                            ),
                            if (token.isAteji)
                              const Padding(
                                padding: EdgeInsets.only(left: 2),
                                child: Text(
                                  '★',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    color: Colors.pinkAccent,
                                  ),
                                ),
                              ),
                          ],
                        )
                      : null,
                ),
                const SizedBox(height: 3.5),
              ],
              if (widget.layerConfig.showOriginal)
                _buildKaraokeText(
                  text: token.surface,
                  baseStyle: TextStyle(
                    fontFamily: 'NotoSansJP',
                    fontFamilyFallback: _jpFontFallback,
                    fontSize: surfaceFontSize,
                    height: 1.25,
                    letterSpacing: isActiveLine ? 1.1 : 0.8,
                    fontWeight: isActiveLine ? FontWeight.w600 : FontWeight.w500,
                    fontVariations: [
                      FontVariation('wght', isActiveLine ? 600 : 500),
                    ],
                  ),
                  sungColor: sungColor,
                  unsungColor: unsungSurfaceColor,
                  progress: karaokeProgress,
                ),
              if (reserveRomajiSlot) ...[
                const SizedBox(height: 2.5),
                SizedBox(
                  height: 17,
                  child: showRomajiText
                      ? Text(
                          romaji,
                          style: TextStyle(
                            fontFamily: 'NotoSansJP',
                            fontFamilyFallback: _jpFontFallback,
                            fontSize: 13,
                            height: 1.25,
                            letterSpacing: 0.4,
                            color: romajiColor,
                            fontWeight: isCurrentlySinging
                                ? FontWeight.w600
                                : FontWeight.w400,
                            fontVariations: [
                              FontVariation(
                                'wght',
                                isCurrentlySinging ? 600 : 400,
                              ),
                            ],
                          ),
                        )
                      : null,
                ),
              ],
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
