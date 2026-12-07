import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/song_data.dart';
import '../../models/user_notes.dart';
import '../../services/alignment_calculator.dart';
import '../../services/audio_engine.dart';
import '../theme/utae_theme.dart';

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

/// 中央单栏居中歌词流：四层舒展逐词排版、当前句晶莹毛玻璃卡片、卡拉 OK 发光词块与内嵌微操作条。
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

  /// 可选：带分词索引的点击回调（触发时优先调用，同时保持 `onTokenTap` 兼容触发）。
  final void Function(int lineIndex, int tokenIndex, TokenItem token)?
      onTokenTapWithIndex;

  /// 可选：当前句内嵌「标星难句 / 已标星」切换回调。
  final ValueChanged<int>? onToggleStarLine;

  /// 可选：当前句内嵌「慢速朗读」回调（仅当该句有有效 ttsFile 且传入回调时显示）。
  final ValueChanged<int>? onPlayLineTts;

  /// 可选：当前句内嵌「对齐到此句」回调。
  final ValueChanged<int>? onAlignToLine;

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
    this.onTokenTapWithIndex,
    this.onToggleStarLine,
    this.onPlayLineTts,
    this.onAlignToLine,
  });

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  static final RegExp _kanjiRe = RegExp(r'[\u4e00-\u9fff\u3400-\u4dbf々]');
  final List<GlobalKey> _lineKeys = [];
  final ScrollController _scrollController = ScrollController();
  Timer? _userScrollCooldownTimer;
  bool _isProgrammaticScroll = false;
  bool _isUserScrolling = false;

  @override
  void initState() {
    super.initState();
    _syncKeys();
  }

  @override
  void dispose() {
    _userScrollCooldownTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  void _markUserScrolling() {
    _isUserScrolling = true;
    _userScrollCooldownTimer?.cancel();
    _userScrollCooldownTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        _isUserScrolling = false;
      }
    });
  }

  void _clearUserScrolling() {
    _userScrollCooldownTimer?.cancel();
    _userScrollCooldownTimer = null;
    _isUserScrolling = false;
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lines.length != widget.lines.length) {
      _syncKeys();
    }
    if (oldWidget.activeLineIndex != widget.activeLineIndex &&
        widget.activeLineIndex >= 0 &&
        widget.activeLineIndex < _lineKeys.length &&
        !_isUserScrolling) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isUserScrolling) return;
        final ctx = _lineKeys[widget.activeLineIndex].currentContext;
        if (ctx != null) {
          _isProgrammaticScroll = true;
          Scrollable.ensureVisible(
            ctx,
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            alignment: 0.34,
          ).whenComplete(() {
            _isProgrammaticScroll = false;
          });
        }
      });
    }
  }

  void _syncKeys() {
    _lineKeys
      ..clear()
      ..addAll(List.generate(widget.lines.length, (_) => GlobalKey()));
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
    final palette = UtaePalette.of(context);
    if (widget.lines.isEmpty) {
      return Center(
        child: Text(
          '该歌曲暂无结构化歌词数据',
          style: TextStyle(color: palette.textMuted, fontSize: 14),
        ),
      );
    }

    final abStart = widget.engineState.abStartLineIndex;
    final abEnd = widget.engineState.abEndLineIndex;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (!_isProgrammaticScroll &&
            (notification is ScrollStartNotification ||
                notification is ScrollUpdateNotification ||
                notification is UserScrollNotification)) {
          _markUserScrolling();
        }
        return false;
      },
      child: RawScrollbar(
        key: const Key('lyrics_quick_scrollbar'),
        controller: _scrollController,
        interactive: true,
        thumbVisibility: true,
        trackVisibility: true,
        thickness: 8,
        radius: const Radius.circular(6),
        trackRadius: const Radius.circular(6),
        crossAxisMargin: 6,
        mainAxisMargin: 12,
        thumbColor: isDark
            ? palette.accent.withValues(alpha: 0.48)
            : palette.accent.withValues(alpha: 0.44),
        trackColor: isDark
            ? Colors.white.withValues(alpha: 0.06)
            : palette.textPrimary.withValues(alpha: 0.06),
        trackBorderColor: Colors.transparent,
        child: ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 72),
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
            final isActive = index == widget.activeLineIndex;
            final isSingleLooping =
                widget.engineState.loopMode == LoopMode.singleLine &&
                    widget.engineState.loopLineIndex == index;
            final isInAbRange =
                widget.engineState.loopMode == LoopMode.abRange &&
                    abStart != null &&
                    abEnd != null &&
                    index >= abStart &&
                    index <= abEnd;
            final isPendingA = widget.pendingAbStartIndex == index;

            String? abBadgeLabel;
            if (isPendingA) {
              abBadgeLabel = 'A';
            } else if (isInAbRange) {
              if (abStart == abEnd) {
                abBadgeLabel = 'A-B';
              } else if (index == abStart) {
                abBadgeLabel = 'A';
              } else if (index == abEnd) {
                abBadgeLabel = 'B';
              } else {
                abBadgeLabel = 'A-B';
              }
            }

            return KeyedSubtree(
              key: _lineKeys[index],
              child: RepaintBoundary(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: _buildLineItem(
                      context: context,
                      palette: palette,
                      index: index,
                      line: line,
                      isActive: isActive,
                      isSingleLooping: isSingleLooping,
                      isInAbRange: isInAbRange,
                      abBadgeLabel: abBadgeLabel,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildLineItem({
    required BuildContext context,
    required UtaePalette palette,
    required int index,
    required LineItem line,
    required bool isActive,
    required bool isSingleLooping,
    required bool isInAbRange,
    required String? abBadgeLabel,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isSelectingAbEnd = widget.pendingAbStartIndex != null;
    final isStarred = widget.userNotes.starredLines.contains(line.id);
    final memo = widget.userNotes.lineMemos[line.id]?.trim() ?? '';
    final cardDecoration = isActive
        ? BoxDecoration(
            gradient: isDark
                ? LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      palette.activeLineGlass,
                      palette.accentSoft.withValues(alpha: 0.55),
                    ],
                  )
                : LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Colors.white.withValues(alpha: 0.72),
                      palette.accentSoft.withValues(alpha: 0.52),
                    ],
                  ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: isSingleLooping
                  ? palette.accent.withValues(alpha: 0.75)
                  : palette.glassBorder,
              width: isSingleLooping ? 1.5 : (isDark ? 1.0 : 1.2),
            ),
            boxShadow: [
              BoxShadow(
                color: palette.shadowColor,
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          )
        : isSingleLooping
            ? BoxDecoration(
                color: palette.accentSoft.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: palette.accent.withValues(alpha: 0.55),
                  width: 1.2,
                ),
              )
            : isInAbRange
                ? BoxDecoration(
                    color: palette.accentSoft.withValues(alpha: 0.42),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: palette.accentBorder.withValues(alpha: 0.35),
                      width: 1,
                    ),
                  )
                : null;

    final contentPadding = isActive
        ? const EdgeInsets.symmetric(horizontal: 20, vertical: 18)
        : const EdgeInsets.symmetric(horizontal: 16, vertical: 13);

    return Container(
      margin: EdgeInsets.symmetric(vertical: isActive ? 8 : 3),
      decoration: cardDecoration,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(
            isActive ? 18 : (isSingleLooping ? 16 : 14),
          ),
          onTap: () {
            if (isSelectingAbEnd) {
              widget.onSetAbPoint(index);
            } else {
              _clearUserScrolling();
              widget.onLineTap(index);
            }
          },
          child: Stack(
            children: [
              Padding(
                padding: contentPadding,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (line.tokens.isNotEmpty)
                      _buildAlignedTokenRow(
                        context: context,
                        palette: palette,
                        index: index,
                        line: line,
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
                            fontFamilyFallback: kUtaeFontFallback,
                            fontSize: isActive ? 25 : 18.5,
                            fontWeight:
                                isActive ? FontWeight.w600 : FontWeight.w500,
                            fontVariations: [
                              FontVariation('wght', isActive ? 600 : 500),
                            ],
                            letterSpacing: isActive ? 1.0 : 0.7,
                            color: isActive
                                ? palette.rubyActive
                                : palette.textPrimary.withValues(alpha: 0.85),
                            height: 1.35,
                          ),
                        ),
                      ),
                    if (widget.layerConfig.showTranslation &&
                        line.translationNatural.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        child: Text(
                          line.translationNatural,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: isActive ? 17 : 15.5,
                            fontWeight:
                                isActive ? FontWeight.w600 : FontWeight.w500,
                            color: isActive
                                ? palette.textPrimary.withValues(alpha: 0.92)
                                : palette.textPrimary.withValues(alpha: 0.76),
                            height: 1.52,
                          ),
                        ),
                      ),
                    ],
                    if (memo.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: isActive
                              ? palette.surfaceCard.withValues(alpha: 0.72)
                              : palette.surfaceSubtle.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: palette.borderSubtle.withValues(alpha: 0.7),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.edit_note_rounded,
                              size: 14,
                              color: palette.accent,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                memo,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: palette.textSecondary,
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (isActive) ...[
                      const SizedBox(height: 14),
                      _buildActiveActionBar(
                        palette: palette,
                        isDark: isDark,
                        index: index,
                        line: line,
                        isSingleLooping: isSingleLooping,
                        isStarred: isStarred,
                      ),
                    ],
                  ],
                ),
              ),
              if (!isActive && isStarred)
                Positioned(
                  top: 10,
                  left: 10,
                  child: Icon(
                    Icons.star_rounded,
                    size: 14,
                    color: palette.warningFg,
                  ),
                ),
              if (abBadgeLabel != null)
                Positioned(
                  top: 8,
                  right: 10,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: palette.accent.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: palette.accent.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      abBadgeLabel,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: palette.accent,
                      ),
                    ),
                  ),
                )
              else if (isSingleLooping)
                Positioned(
                  top: 8,
                  right: 10,
                  child: Container(
                    key: const Key('single_loop_active_badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: palette.accentSoft,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: palette.accentBorder.withValues(alpha: 0.85),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.repeat_one_rounded,
                          size: 11.5,
                          color: palette.accent,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '单句循环中',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: palette.accent,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 当前句底部居中内嵌微操作条（日间轻透玻璃胶囊 / 深夜极简透明胶囊）。
  Widget _buildActiveActionBar({
    required UtaePalette palette,
    required bool isDark,
    required int index,
    required LineItem line,
    required bool isSingleLooping,
    required bool isStarred,
  }) {
    final onPlayLineTts = widget.onPlayLineTts;
    final onAlignToLine = widget.onAlignToLine;
    final onToggleStarLine = widget.onToggleStarLine;
    final showSlowRead = line.hasTts && onPlayLineTts != null;

    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 14,
      runSpacing: 6,
      children: [
        _microAction(
          palette: palette,
          isDark: isDark,
          icon: Icons.repeat_one_rounded,
          label: '单句循环',
          highlighted: isSingleLooping,
          onTap: () => widget.onToggleSingleLoop(index),
        ),
        if (showSlowRead)
          _microAction(
            palette: palette,
            isDark: isDark,
            icon: Icons.volume_up_rounded,
            label: '慢速朗读',
            onTap: () => onPlayLineTts(index),
          ),
        _microAction(
          palette: palette,
          isDark: isDark,
          icon: Icons.menu_book_rounded,
          label: '单句精读',
          onTap: () => widget.onOpenLineDetail(index),
        ),
        if (onToggleStarLine != null)
          _microAction(
            palette: palette,
            isDark: isDark,
            icon: isStarred ? Icons.star_rounded : Icons.star_outline_rounded,
            label: isStarred ? '已标星' : '标星难句',
            highlighted: isStarred,
            highlightColor: palette.warningFg,
            onTap: () => onToggleStarLine(index),
          ),
        if (onAlignToLine != null)
          _microAction(
            palette: palette,
            isDark: isDark,
            icon: Icons.my_location_rounded,
            label: '对齐到此句',
            onTap: () => onAlignToLine(index),
          ),
      ],
    );
  }

  Widget _microAction({
    required UtaePalette palette,
    required bool isDark,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlighted = false,
    Color? highlightColor,
  }) {
    final activeColor = highlightColor ?? palette.accent;
    final fg = highlighted ? activeColor : palette.textSecondary;
    final bgColor = highlighted
        ? (highlightColor != null
            ? highlightColor.withValues(alpha: 0.14)
            : palette.accentSoft)
        : (isDark ? Colors.transparent : Colors.white.withValues(alpha: 0.62));
    final borderColor = highlighted
        ? (highlightColor != null
            ? highlightColor.withValues(alpha: 0.45)
            : palette.accentBorder.withValues(alpha: 0.85))
        : (isDark ? Colors.transparent : palette.glassBorder);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: borderColor, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: fg),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: highlighted ? FontWeight.w700 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 四层对齐舒展排版（严禁使用 FittedBox / Transform.scale 压缩字形）。
  Widget _buildAlignedTokenRow({
    required BuildContext context,
    required UtaePalette palette,
    required int index,
    required LineItem line,
    required bool isActive,
  }) {
    final baseSurfaceFontSize = isActive ? 25.0 : 18.5;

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
      if (_shouldShowFurigana(
        tok,
        reading,
        hasOverride: ov != null && ov.customReading.isNotEmpty,
      )) {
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
              palette: palette,
              lineIndex: index,
              lineId: line.id,
              tokenIndex: tIdx,
              token: line.tokens[tIdx],
              isActiveLine: isActive,
              surfaceFontSize: baseSurfaceFontSize,
              reserveFuriganaSlot: lineHasFurigana,
              reserveRomajiSlot: lineHasRomaji,
            ),
            if (_hasBreathMarkAfter(line.id, tIdx))
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Text(
                  'V',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: palette.accent,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  bool _shouldShowFurigana(
    TokenItem token,
    String reading, {
    bool hasOverride = false,
  }) {
    if (!widget.layerConfig.showFurigana || reading.isEmpty) return false;
    if (hasOverride || token.isAteji) return true;
    return _kanjiRe.hasMatch(token.surface) && reading != token.surface;
  }

  Widget _buildTokenChip({
    required BuildContext context,
    required UtaePalette palette,
    required int lineIndex,
    required String lineId,
    required int tokenIndex,
    required TokenItem token,
    required bool isActiveLine,
    required double surfaceFontSize,
    required bool reserveFuriganaSlot,
    required bool reserveRomajiSlot,
  }) {
    final override = _findReadingOverride(lineId, tokenIndex);
    final hasReadingOverride = override != null &&
        (override.customReading.isNotEmpty ||
            override.customRomaji.isNotEmpty);
    final reading = (override != null && override.customReading.isNotEmpty)
        ? override.customReading
        : token.reading;
    final romaji = (override != null && override.customRomaji.isNotEmpty)
        ? override.customRomaji
        : token.romaji;

    final showFuriganaText = _shouldShowFurigana(
      token,
      reading,
      hasOverride: override != null && override.customReading.isNotEmpty,
    );
    final showRomajiText = widget.layerConfig.showRomaji && romaji.isNotEmpty;

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final atejiColor =
        isDark ? const Color(0xFFFB7185) : const Color(0xFFE11D48);
    final positionMs = widget.engineState.position.inMilliseconds;
    final EffectiveLineTiming? lineTiming =
        (lineIndex >= 0 && lineIndex < widget.timings.length)
            ? widget.timings[lineIndex]
            : null;
    final EffectiveTokenTiming? tokenTiming = (lineTiming != null &&
            tokenIndex >= 0 &&
            tokenIndex < lineTiming.tokenTimings.length)
        ? lineTiming.tokenTimings[tokenIndex]
        : null;

    var isCurrentlySinging = false;
    var karaokeProgress = 0.0;
    if (isActiveLine && tokenTiming != null) {
      final start = tokenTiming.effectiveStartMs;
      final end = tokenTiming.effectiveEndMs;
      if (positionMs >= start && positionMs < end) {
        isCurrentlySinging = true;
        final span = end - start;
        karaokeProgress =
            span > 0 ? ((positionMs - start) / span).clamp(0.0, 1.0) : 1.0;
      } else if (positionMs >= end && end > start) {
        karaokeProgress = 1.0;
      }
    }

    final furiganaColor = hasReadingOverride
        ? palette.accent
        : (token.isAteji ? atejiColor : palette.rubyText);
    final romajiColor = isActiveLine
        ? palette.rubyText.withValues(alpha: 0.85)
        : palette.textSecondary;

    // 固定边框宽度（非高亮用透明占位边框）与固定 padding，避免居中排版时微跳。
    final double chipBorderWidth = isDark ? 1.0 : 1.1;
    final BoxDecoration chipDecoration = isCurrentlySinging
        ? BoxDecoration(
            gradient: isDark
                ? LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      palette.accent.withValues(alpha: 0.28),
                      palette.accent.withValues(alpha: 0.16),
                    ],
                  )
                : LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.white.withValues(alpha: 0.78),
                      palette.accentSoft.withValues(alpha: 0.92),
                    ],
                  ),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isDark
                  ? palette.accent.withValues(alpha: 0.55)
                  : palette.accentBorder.withValues(alpha: 0.85),
              width: chipBorderWidth,
            ),
            boxShadow: [
              BoxShadow(
                color: palette.accent.withValues(alpha: isDark ? 0.28 : 0.24),
                blurRadius: isDark ? 14 : 12,
                offset: isDark ? Offset.zero : const Offset(0, 2),
              ),
            ],
          )
        : BoxDecoration(
            color: token.isAteji
                ? atejiColor.withValues(alpha: 0.08)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: Colors.transparent,
              width: chipBorderWidth,
            ),
          );

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          widget.onTokenTapWithIndex?.call(lineIndex, tokenIndex, token);
          widget.onTokenTap(lineIndex, token);
        },
        child: Container(
          key: isCurrentlySinging
              ? Key('karaoke_active_token_${lineIndex}_$tokenIndex')
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: chipDecoration,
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
                                fontFamilyFallback: kUtaeFontFallback,
                                fontSize: 12,
                                height: 1.25,
                                color: furiganaColor,
                                fontWeight: token.isAteji
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                fontVariations: [
                                  FontVariation(
                                    'wght',
                                    token.isAteji ? 600 : 500,
                                  ),
                                ],
                              ),
                            ),
                            if (hasReadingOverride)
                              Container(
                                width: 4.5,
                                height: 4.5,
                                margin: const EdgeInsets.only(left: 3),
                                decoration: BoxDecoration(
                                  color: palette.accent,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            if (token.isAteji)
                              Padding(
                                padding: const EdgeInsets.only(left: 2),
                                child: Text(
                                  '★',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    color: atejiColor,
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
                  palette: palette,
                  isDark: isDark,
                  isActiveLine: isActiveLine,
                  hasTokenTiming: tokenTiming != null,
                  karaokeProgress: karaokeProgress,
                  surfaceFontSize: surfaceFontSize,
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
                            fontFamilyFallback: kUtaeFontFallback,
                            fontSize: 13,
                            height: 1.25,
                            letterSpacing: 0.35,
                            color: romajiColor,
                            fontWeight: FontWeight.w400,
                            fontVariations: const [
                              FontVariation('wght', 400),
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

  /// 平滑逐字卡拉 OK 扫色文本（已唱部分高亮，未唱部分柔和过渡，字重固定防抖动）。
  Widget _buildKaraokeText({
    required String text,
    required UtaePalette palette,
    required bool isDark,
    required bool isActiveLine,
    required bool hasTokenTiming,
    required double karaokeProgress,
    required double surfaceFontSize,
  }) {
    final sungColor = isDark ? const Color(0xFF5EF2DA) : palette.rubyActive;
    final unsungColor = isDark
        ? palette.textPrimary.withValues(alpha: 0.72)
        : palette.textPrimary.withValues(alpha: 0.78);
    final baseStyle = TextStyle(
      fontFamily: 'NotoSansJP',
      fontFamilyFallback: kUtaeFontFallback,
      fontSize: surfaceFontSize,
      height: 1.25,
      letterSpacing: isActiveLine ? 1.0 : 0.7,
      fontWeight: isActiveLine ? FontWeight.w600 : FontWeight.w500,
      fontVariations: [
        FontVariation('wght', isActiveLine ? 600 : 500),
      ],
    );

    if (!isActiveLine) {
      return Text(
        text,
        style: baseStyle.copyWith(
          color: palette.textPrimary.withValues(alpha: 0.85),
        ),
      );
    }

    if (!hasTokenTiming) {
      return Text(
        text,
        style: baseStyle.copyWith(color: sungColor),
      );
    }

    if (karaokeProgress >= 1.0) {
      return Text(
        text,
        style: baseStyle.copyWith(color: sungColor),
      );
    }

    if (karaokeProgress <= 0.0) {
      return Text(
        text,
        style: baseStyle.copyWith(color: unsungColor),
      );
    }

    final p = karaokeProgress.clamp(0.0, 1.0);
    final featherEnd = (p + 0.08).clamp(0.0, 1.0);
    return ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback: (bounds) {
        return LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [sungColor, sungColor, unsungColor, unsungColor],
          stops: [0.0, p, featherEnd, 1.0],
        ).createShader(bounds);
      },
      child: Text(
        text,
        style: baseStyle.copyWith(color: Colors.white),
      ),
    );
  }
}
