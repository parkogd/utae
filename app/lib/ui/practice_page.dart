import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/song_data.dart';
import '../../models/user_notes.dart';
import '../../services/alignment_calculator.dart';
import '../../services/audio_engine.dart';
import '../../services/storage.dart';
import 'widgets/line_detail_sheet.dart';
import 'widgets/lyrics_view.dart';
import 'widgets/mixer_panel.dart';
import 'widgets/vocab_sheet.dart';

/// 练唱播放页：适配 Windows 宽屏双栏与 Android 竖屏单栏 + 底部调音抽屉。
class PracticePage extends StatefulWidget {
  final StorageService storage;
  final LoadedSongBundle initialBundle;

  const PracticePage({
    super.key,
    required this.storage,
    required this.initialBundle,
  });

  @override
  State<PracticePage> createState() => _PracticePageState();
}

class _PracticePageState extends State<PracticePage> {
  late final AudioEngine _engine;
  late UserNotes _notes;
  late List<EffectiveLineTiming> _timings;

  LyricsLayerConfig _layerConfig = LyricsLayerConfig.beginner;
  int? _selectedLineIndex;
  int? _pendingAbStartIndex;
  bool _cascadeAlignMode = true; // 默认按 cascade_delta_ms 顺延，可切单句
  bool _dismissEstimateBanner = false;
  bool _dismissMismatchBanner = false;
  String? _loadError;

  final List<UserNotes> _alignmentUndoStack = [];
  Timer? _notesSaveDebounce;

  SongData get _song => widget.initialBundle.songData;

  @override
  void initState() {
    super.initState();
    _notes = widget.initialBundle.userNotes;
    _timings = AlignmentCalculator.compute(_song.lines, _notes);
    _engine = AudioEngine();
    _initAudio();
  }

  Future<void> _initAudio() async {
    try {
      await _engine.loadSong(
        audioMode: _song.meta.audioMode,
        vocalsPath: widget.initialBundle.vocalsPath,
        instrumentalPath: widget.initialBundle.instrumentalPath,
        originalPath: widget.initialBundle.originalPath,
        initialSpeed: _notes.preferredSpeed,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = '音频加载失败：$e');
    }
  }

  void _scheduleSaveNotes(UserNotes updated) {
    _notesSaveDebounce?.cancel();
    _notesSaveDebounce = Timer(const Duration(milliseconds: 300), () {
      unawaited(widget.storage.saveUserNotes(updated));
    });
  }

  void _updateNotes(UserNotes next, {bool recordUndo = false}) {
    if (recordUndo) {
      _alignmentUndoStack.add(_notes);
      if (_alignmentUndoStack.length > 20) {
        _alignmentUndoStack.removeAt(0);
      }
    }
    setState(() {
      _notes = next;
      _timings = AlignmentCalculator.compute(_song.lines, _notes);
    });
    _refreshActiveLoopBoundsIfNeeded();
    _scheduleSaveNotes(next);
  }

  void _refreshActiveLoopBoundsIfNeeded() {
    final st = _engine.state;
    if (st.loopMode == LoopMode.singleLine &&
        st.loopLineIndex != null &&
        st.loopLineIndex! < _timings.length) {
      final t = _timings[st.loopLineIndex!];
      _engine.refreshLoopBounds(
        rangeStartMs: t.effectiveStartMs,
        rangeEndMs: t.effectiveEndMs,
      );
    } else if (st.loopMode == LoopMode.abRange &&
        st.abStartLineIndex != null &&
        st.abEndLineIndex != null &&
        st.abEndLineIndex! < _timings.length) {
      _engine.refreshLoopBounds(
        rangeStartMs: _timings[st.abStartLineIndex!].effectiveStartMs,
        rangeEndMs: _timings[st.abEndLineIndex!].effectiveEndMs,
      );
    }
  }

  void _onSpeedChanged(double speed) {
    unawaited(_engine.setSpeed(speed, debounce: true));
    final next = _notes.copyWith(preferredSpeed: _engine.state.speed);
    _notes = next;
    _scheduleSaveNotes(next);
  }

  void _nudgeGlobalOffset(int deltaMs) {
    final next = _notes.copyWith(
      lyricsOffsetMs: _notes.lyricsOffsetMs + deltaMs,
    );
    _updateNotes(next, recordUndo: true);
  }

  void _alignCurrentLineToPlayhead() {
    if (_timings.isEmpty) return;
    final posMs = _engine.state.position.inMilliseconds;
    final activeIdx = AlignmentCalculator.findActiveLineIndex(_timings, posMs);
    final fallbackIdx = (posMs > _timings.last.effectiveEndMs)
        ? (_timings.length - 1)
        : 0;
    final targetIdx =
        _selectedLineIndex ?? (activeIdx >= 0 ? activeIdx : fallbackIdx);
    if (targetIdx < 0 || targetIdx >= _song.lines.length) return;

    final next = AlignmentCalculator.alignLineToPosition(
      lines: _song.lines,
      currentNotes: _notes,
      lineIndex: targetIdx,
      targetPositionMs: posMs,
      cascade: _cascadeAlignMode,
    );
    _updateNotes(next, recordUndo: true);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _cascadeAlignMode
              ? '已将第 ${targetIdx + 1} 句及后续歌词顺延对齐到当前播放点'
              : '已将第 ${targetIdx + 1} 句单独对齐到当前播放点',
        ),
        action: SnackBarAction(
          label: '撤销',
          onPressed: _undoAlignment,
        ),
      ),
    );
  }

  void _undoAlignment() {
    if (_alignmentUndoStack.isEmpty) return;
    final prev = _alignmentUndoStack.removeLast();
    _updateNotes(prev, recordUndo: false);
  }

  void _resetAllAlignment() {
    if (_notes.lyricsOffsetMs == 0 && _notes.lineTimeOverrides.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前没有手动对齐记录'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    final next = _notes.copyWith(
      lyricsOffsetMs: 0,
      lineTimeOverrides: const [],
    );
    _updateNotes(next, recordUndo: true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('已重置全部手动对齐（可点撤销恢复）'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: _undoAlignment,
        ),
      ),
    );
  }

  void _onLineTap(int index) {
    if (index < 0 || index >= _timings.length) return;
    setState(() => _selectedLineIndex = index);
    final t = _timings[index];
    unawaited(_engine.seek(Duration(milliseconds: t.effectiveStartMs)));
    if (!_engine.state.isPlaying) {
      unawaited(_engine.play());
    }
  }

  void _onToggleSingleLoop(int index) {
    if (index < 0 || index >= _timings.length) return;
    final st = _engine.state;
    if (st.loopMode == LoopMode.singleLine && st.loopLineIndex == index) {
      _engine.clearLoop();
      return;
    }
    setState(() {
      _selectedLineIndex = index;
      _pendingAbStartIndex = null;
    });
    final t = _timings[index];
    unawaited(
      _engine.startSingleLineLoop(
        lineIndex: index,
        effectiveStartMs: t.effectiveStartMs,
        effectiveEndMs: t.effectiveEndMs,
      ),
    );
  }

  void _onSetAbPoint(int index) {
    if (index < 0 || index >= _timings.length) return;
    if (_pendingAbStartIndex == null) {
      setState(() => _pendingAbStartIndex = index);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已设为起点 A（第 ${index + 1} 句），请再点击另一句的 A-B 按钮设定终点 B'),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }

    final a = _pendingAbStartIndex! <= index ? _pendingAbStartIndex! : index;
    final b = _pendingAbStartIndex! <= index ? index : _pendingAbStartIndex!;
    setState(() => _pendingAbStartIndex = null);

    unawaited(
      _engine.startAbRangeLoop(
        startLineIndex: a,
        endLineIndex: b,
        rangeStartMs: _timings[a].effectiveStartMs,
        rangeEndMs: _timings[b].effectiveEndMs,
      ),
    );
  }

  void _onTokenTap(int lineIndex, TokenItem token) {
    final vocab = token.vocabId != null ? _song.vocab[token.vocabId!] : null;
    // 优先播放该分词的实际唱音音频（token.ttsFile），旧歌包无此字段时再回退 vocab?.ttsFile
    String? candidateTtsPath;
    if (token.hasTts) {
      candidateTtsPath =
          widget.initialBundle.resolveExistingTtsPath(token.ttsFile);
    }
    if (candidateTtsPath == null && vocab != null && vocab.hasTts) {
      candidateTtsPath =
          widget.initialBundle.resolveExistingTtsPath(vocab.ttsFile);
    }
    final resolvedWordTts = candidateTtsPath;

    final line = (lineIndex >= 0 && lineIndex < _song.lines.length)
        ? _song.lines[lineIndex]
        : null;
    final lineTtsPath = (line != null && line.hasTts)
        ? widget.initialBundle.resolveExistingTtsPath(line.ttsFile)
        : null;

    if (resolvedWordTts != null) {
      unawaited(_engine.playTts(resolvedWordTts));
    }

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1A1E2A),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => VocabCardSheet(
        token: token,
        vocab: vocab,
        resolvedTtsPath: resolvedWordTts,
        onReplayTts: resolvedWordTts != null
            ? () => _engine.playTts(resolvedWordTts)
            : null,
        resolvedLineTtsPath: lineTtsPath,
        onPlayLineTts:
            lineTtsPath != null ? () => _engine.playTts(lineTtsPath) : null,
      ),
    );
  }

  void _onOpenLineDetail(int index) {
    if (index < 0 || index >= _song.lines.length) return;
    final line = _song.lines[index];
    final ttsPath = line.hasTts
        ? widget.initialBundle.resolveExistingTtsPath(line.ttsFile)
        : null;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1A1E2A),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => LineDetailSheet(
        line: line,
        resolvedLineTtsPath: ttsPath,
        onPlayLineTts: ttsPath != null
            ? (rate) => _engine.playTts(ttsPath, rate: rate)
            : null,
      ),
    );
  }

  void _openMobileMixerSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF171A23),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
          child: MixerPanel(
            engine: _engine,
            onSpeedChanged: _onSpeedChanged,
            onClearLoop: _engine.clearLoop,
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _notesSaveDebounce?.cancel();
    unawaited(widget.storage.saveUserNotes(_notes));
    _engine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _song.meta.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            Text(
              '${_song.meta.artist}  ·  ${_song.meta.isDualTrack ? '双轨混音' : '单轨体验'}',
              style: const TextStyle(fontSize: 12, color: Colors.white60),
            ),
          ],
        ),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth >= 900;

          final mainLyricsColumn = Column(
            children: [
              if (_loadError != null)
                MaterialBanner(
                  backgroundColor: Colors.red.shade900.withValues(alpha: 0.45),
                  content: Text(_loadError!),
                  actions: [
                    TextButton(
                      onPressed: () => setState(() => _loadError = null),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              if (_song.meta.isUnalignedEstimate && !_dismissEstimateBanner)
                MaterialBanner(
                  backgroundColor: Colors.amber.shade900.withValues(alpha: 0.3),
                  leading: const Icon(Icons.tune_rounded, color: Colors.amber),
                  content: const Text(
                    '当前歌曲为估算占位时间轴，可使用下方「手动对轴快捷条」随时微调并自动保存。',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () =>
                          setState(() => _dismissEstimateBanner = true),
                      child: const Text('知道了'),
                    ),
                  ],
                ),
              ListenableBuilder(
                listenable: _engine,
                builder: (context, _) {
                  final audioMs = _engine.state.duration.inMilliseconds > 0
                      ? _engine.state.duration.inMilliseconds
                      : _song.meta.durationMs;
                  final hasMismatch = _song.meta.lyricsDurationMismatch ||
                      AlignmentCalculator.isLyricsDurationMismatch(
                        timings: _timings,
                        audioDurationMs: audioMs,
                      );
                  if (!hasMismatch || _dismissMismatchBanner) {
                    return const SizedBox.shrink();
                  }
                  return MaterialBanner(
                    backgroundColor:
                        Colors.indigo.shade900.withValues(alpha: 0.35),
                    leading: const Icon(
                      Icons.info_outline_rounded,
                      color: Colors.lightBlueAccent,
                    ),
                    content: const Text(
                      '当前歌词为片段版，全曲后段暂无歌词，可随时使用下方对轴微调。',
                      style: TextStyle(fontSize: 12.5),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () =>
                            setState(() => _dismissMismatchBanner = true),
                        child: const Text('知道了'),
                      ),
                    ],
                  );
                },
              ),
              _buildLayerBar(),
              Expanded(
                child: ListenableBuilder(
                  listenable: _engine,
                  builder: (context, _) {
                    final activeIdx = AlignmentCalculator.findActiveLineIndex(
                      _timings,
                      _engine.state.position.inMilliseconds,
                    );
                    return LyricsView(
                      lines: _song.lines,
                      timings: _timings,
                      userNotes: _notes,
                      layerConfig: _layerConfig,
                      activeLineIndex: activeIdx,
                      selectedLineIndex: _selectedLineIndex,
                      engineState: _engine.state,
                      pendingAbStartIndex: _pendingAbStartIndex,
                      onLineTap: _onLineTap,
                      onToggleSingleLoop: _onToggleSingleLoop,
                      onSetAbPoint: _onSetAbPoint,
                      onOpenLineDetail: _onOpenLineDetail,
                      onTokenTap: _onTokenTap,
                    );
                  },
                ),
              ),
              _buildAlignmentQuickBar(),
              if (!isWide) _buildMobileBottomBar(),
            ],
          );

          if (!isWide) return mainLyricsColumn;

          return Row(
            children: [
              Expanded(child: mainLyricsColumn),
              Container(
                width: 360,
                decoration: BoxDecoration(
                  color: const Color(0xFF141720),
                  border: Border(
                    left: BorderSide(
                      color: Colors.white.withValues(alpha: 0.08),
                    ),
                  ),
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(18),
                  child: MixerPanel(
                    engine: _engine,
                    onSpeedChanged: _onSpeedChanged,
                    onClearLoop: _engine.clearLoop,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildLayerBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF131620),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.07)),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _presetButton('入门全显', LyricsLayerConfig.beginner),
            const SizedBox(width: 6),
            _presetButton('进阶去罗马音', LyricsLayerConfig.intermediate),
            const SizedBox(width: 6),
            _presetButton('盲唱纯原文', LyricsLayerConfig.blind),
            const SizedBox(width: 12),
            Container(width: 1, height: 18, color: Colors.white12),
            const SizedBox(width: 12),
            _layerChip(
              '原文',
              _layerConfig.showOriginal,
              (v) => setState(
                () => _layerConfig = _layerConfig.copyWith(showOriginal: v),
              ),
            ),
            const SizedBox(width: 6),
            _layerChip(
              '振假名',
              _layerConfig.showFurigana,
              (v) => setState(
                () => _layerConfig = _layerConfig.copyWith(showFurigana: v),
              ),
            ),
            const SizedBox(width: 6),
            _layerChip(
              '罗马音',
              _layerConfig.showRomaji,
              (v) => setState(
                () => _layerConfig = _layerConfig.copyWith(showRomaji: v),
              ),
            ),
            const SizedBox(width: 6),
            _layerChip(
              '中文意译',
              _layerConfig.showTranslation,
              (v) => setState(
                () => _layerConfig = _layerConfig.copyWith(showTranslation: v),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _presetButton(String label, LyricsLayerConfig preset) {
    final active = _layerConfig.showOriginal == preset.showOriginal &&
        _layerConfig.showFurigana == preset.showFurigana &&
        _layerConfig.showRomaji == preset.showRomaji &&
        _layerConfig.showTranslation == preset.showTranslation;
    return ChoiceChip(
      label: Text(label, style: const TextStyle(fontSize: 11.5)),
      selected: active,
      onSelected: (_) => setState(() => _layerConfig = preset),
      visualDensity: VisualDensity.compact,
    );
  }

  Widget _layerChip(String label, bool selected, ValueChanged<bool> onChanged) {
    return FilterChip(
      label: Text(label, style: const TextStyle(fontSize: 11.5)),
      selected: selected,
      onSelected: onChanged,
      visualDensity: VisualDensity.compact,
    );
  }

  Widget _buildAlignmentQuickBar() {
    final offsetMs = _notes.lyricsOffsetMs;
    final offsetText = offsetMs == 0
        ? '0ms'
        : '${offsetMs > 0 ? '+' : ''}${offsetMs}ms';
    final hasManualAlignment =
        offsetMs != 0 || _notes.lineTimeOverrides.isNotEmpty;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF151924),
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            const Icon(Icons.tune_rounded, size: 16, color: Colors.white54),
            const SizedBox(width: 6),
            Text(
              '全局偏移 $offsetText',
              style: const TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                color: Colors.white70,
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: () => _nudgeGlobalOffset(-100),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              child: const Text('-0.1s', style: TextStyle(fontSize: 12)),
            ),
            const SizedBox(width: 6),
            OutlinedButton(
              onPressed: () => _nudgeGlobalOffset(100),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              child: const Text('+0.1s', style: TextStyle(fontSize: 12)),
            ),
            const SizedBox(width: 10),
            FilledButton.tonalIcon(
              onPressed: _alignCurrentLineToPlayhead,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              icon: const Icon(Icons.my_location_rounded, size: 15),
              label: const Text('将当前句对齐到此播放点', style: TextStyle(fontSize: 12)),
            ),
            const SizedBox(width: 6),
            ActionChip(
              label: Text(
                _cascadeAlignMode ? '模式: 顺延后续' : '模式: 仅本句',
                style: const TextStyle(fontSize: 11),
              ),
              visualDensity: VisualDensity.compact,
              onPressed: () =>
                  setState(() => _cascadeAlignMode = !_cascadeAlignMode),
            ),
            if (hasManualAlignment) ...[
              const SizedBox(width: 6),
              OutlinedButton.icon(
                onPressed: _resetAllAlignment,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  foregroundColor: Colors.amberAccent,
                  side: BorderSide(
                    color: Colors.amberAccent.withValues(alpha: 0.55),
                  ),
                ),
                icon: const Icon(Icons.restart_alt_rounded, size: 15),
                label: const Text('重置对齐', style: TextStyle(fontSize: 12)),
              ),
            ],
            if (_alignmentUndoStack.isNotEmpty) ...[
              const SizedBox(width: 6),
              TextButton.icon(
                onPressed: _undoAlignment,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.undo_rounded, size: 15),
                label: const Text('撤销', style: TextStyle(fontSize: 12)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMobileBottomBar() {
    return ListenableBuilder(
      listenable: _engine,
      builder: (context, _) {
        final st = _engine.state;
        final maxMs = st.duration.inMilliseconds > 0
            ? st.duration.inMilliseconds.toDouble()
            : 1.0;
        final curMs = st.position.inMilliseconds.toDouble().clamp(0.0, maxMs);

        return SafeArea(
          top: false,
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            decoration: BoxDecoration(
              color: const Color(0xFF131620),
              border: Border(
                top: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Slider(
                  value: curMs,
                  min: 0,
                  max: maxMs,
                  onChanged: st.isReady
                      ? (v) => _engine.seek(Duration(milliseconds: v.round()))
                      : null,
                ),
                Row(
                  children: [
                    FilledButton(
                      style: FilledButton.styleFrom(
                        shape: const CircleBorder(),
                        padding: const EdgeInsets.all(10),
                      ),
                      onPressed: st.isReady ? _engine.togglePlayPause : null,
                      child: Icon(
                        st.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        size: 24,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          _statusPill('${st.speed.toStringAsFixed(2)}x'),
                          if (st.isDualTrack) _statusPill(st.mixPreset.label),
                          if (st.loopMode != LoopMode.none)
                            _statusPill(
                              st.loopMode == LoopMode.singleLine
                                  ? '单句循环'
                                  : 'A-B循环',
                            ),
                        ],
                      ),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _openMobileMixerSheet,
                      icon: const Icon(Icons.equalizer_rounded, size: 18),
                      label: const Text('调音台'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _statusPill(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        text,
        style: const TextStyle(fontSize: 11, color: Colors.white70),
      ),
    );
  }
}
