import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/song_data.dart';
import '../../models/user_notes.dart';
import '../../models/vocab_book.dart';
import '../../services/alignment_calculator.dart';
import '../../services/audio_engine.dart';
import '../../services/progressive_speed.dart';
import '../../services/storage.dart';
import 'theme/utae_theme.dart';
import 'widgets/line_detail_sheet.dart';
import 'widgets/lyrics_view.dart';
import 'widgets/mixer_panel.dart';
import 'widgets/vocab_sheet.dart';

/// 练唱核心页（SingRen 极简居中风）：
/// 桌面端与移动端统一单栏居中歌词流 + 底部悬浮可折叠播放坞 + 右侧高级调节抽屉。
class PracticePage extends StatefulWidget {
  final StorageService storage;
  final LoadedSongBundle initialBundle;
  final int? initialLineIndex;

  /// 可选注入音频引擎（默认自动创建并由页面管理生命周期；便于 Widget 测试注入 Mock 引擎）。
  final AudioEngine? audioEngine;

  const PracticePage({
    super.key,
    required this.storage,
    required this.initialBundle,
    this.initialLineIndex,
    this.audioEngine,
  });

  @override
  State<PracticePage> createState() => _PracticePageState();
}

class _PracticePageState extends State<PracticePage> {
  static const String _prefPauseMainOnTts = 'utae_pause_main_on_tts';
  static const String _prefResumeMainAfterTts = 'utae_resume_main_after_tts';

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  late final AudioEngine _engine;
  late final bool _ownsEngine;
  late UserNotes _notes;
  late List<EffectiveLineTiming> _timings;
  VocabBook _vocabBook = VocabBook.empty();

  final ProgressiveSpeedTrainer _progressiveTrainer = ProgressiveSpeedTrainer();
  ProgressiveSpeedConfig _progressiveConfig = const ProgressiveSpeedConfig();
  StreamSubscription<int>? _loopCycleSub;

  bool _tapSyncMode = false;
  int _tapSyncCursor = 0;
  final Map<String, int> _tapSyncRecorded = <String, int>{};
  final FocusNode _tapSyncFocusNode = FocusNode();

  LyricsLayerConfig _layerConfig = LyricsLayerConfig.beginner;
  int? _selectedLineIndex;
  int? _pendingAbStartIndex;
  bool _isDockCollapsed = false;
  bool _dismissEstimateBanner = false;
  bool _dismissMismatchBanner = false;
  bool _dismissAudioWarningBanner = false;
  String? _loadError;

  final List<UserNotes> _alignmentUndoStack = [];
  Timer? _notesSaveDebounce;

  SongData get _song => widget.initialBundle.songData;

  bool get _hasManualAlignment =>
      _notes.lyricsOffsetMs != 0 || _notes.lineTimeOverrides.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _notes = widget.initialBundle.userNotes;
    _timings = AlignmentCalculator.compute(_song.lines, _notes);
    final initialIdx = widget.initialLineIndex;
    if (initialIdx != null &&
        initialIdx >= 0 &&
        initialIdx < _song.lines.length) {
      _selectedLineIndex = initialIdx;
    }
    final injectedEngine = widget.audioEngine;
    _ownsEngine = injectedEngine == null;
    _engine = injectedEngine ?? AudioEngine();
    _loopCycleSub = _engine.loopCycleStream.listen((_) {
      if (!mounted) return;
      final nextSpeed = _progressiveTrainer.onLoopCompleted();
      setState(() {});
      if (nextSpeed != null) {
        _setSpeed(nextSpeed, debounce: false);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('渐进加速：已提升至 ${nextSpeed.toStringAsFixed(2)}x'),
              duration: const Duration(seconds: 2),
            ),
          );
      }
    });
    unawaited(_loadTtsPreferences());
    unawaited(_loadVocabBook());
    _initAudio();
  }

  Future<void> _loadVocabBook() async {
    try {
      final book = await widget.storage.loadVocabBook();
      if (!mounted) return;
      setState(() => _vocabBook = book);
    } catch (_) {
      // 读取生词本异常时回退空生词本
    }
  }

  Future<void> _loadTtsPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final pauseMain = prefs.getBool(_prefPauseMainOnTts) ?? true;
      final resumeAfter = prefs.getBool(_prefResumeMainAfterTts) ?? false;
      if (!mounted) return;
      _engine.setPauseMainOnTts(pauseMain);
      _engine.setResumeMainAfterTts(resumeAfter);
    } catch (_) {
      // 读取偏好失败时回退引擎默认行为
    }
  }

  Future<void> _saveBoolPref(String key, bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, value);
    } catch (_) {
      // 忽略测试环境或存储写入异常
    }
  }

  void _onPauseMainOnTtsChanged(bool value) {
    _engine.setPauseMainOnTts(value);
    unawaited(_saveBoolPref(_prefPauseMainOnTts, value));
  }

  void _onResumeMainAfterTtsChanged(bool value) {
    _engine.setResumeMainAfterTts(value);
    unawaited(_saveBoolPref(_prefResumeMainAfterTts, value));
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
      if (!mounted) return;
      final initialIdx = widget.initialLineIndex;
      if (initialIdx != null &&
          initialIdx >= 0 &&
          initialIdx < _timings.length) {
        final targetMs = _timings[initialIdx].effectiveStartMs;
        await _engine.seek(Duration(milliseconds: targetMs));
      }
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
    final singleIdx = st.loopLineIndex;
    final abStart = st.abStartLineIndex;
    final abEnd = st.abEndLineIndex;
    if (st.loopMode == LoopMode.singleLine &&
        singleIdx != null &&
        singleIdx < _timings.length) {
      final t = _timings[singleIdx];
      _engine.refreshLoopBounds(
        rangeStartMs: t.effectiveStartMs,
        rangeEndMs: t.effectiveEndMs,
      );
    } else if (st.loopMode == LoopMode.abRange &&
        abStart != null &&
        abEnd != null &&
        abEnd < _timings.length) {
      _engine.refreshLoopBounds(
        rangeStartMs: _timings[abStart].effectiveStartMs,
        rangeEndMs: _timings[abEnd].effectiveEndMs,
      );
    }
  }

  void _setSpeed(double speed, {bool debounce = true}) {
    unawaited(_engine.setSpeed(speed, debounce: debounce));
    final next = _notes.copyWith(preferredSpeed: _engine.state.speed);
    _notes = next;
    _scheduleSaveNotes(next);
  }

  void _onSpeedChanged(double speed) {
    _setSpeed(speed, debounce: true);
  }

  void _nudgeGlobalOffset(int deltaMs) {
    final next = _notes.copyWith(
      lyricsOffsetMs: _notes.lyricsOffsetMs + deltaMs,
    );
    _updateNotes(next, recordUndo: true);
  }

  int _resolveTargetLineIndex() {
    if (_timings.isEmpty) return -1;
    final posMs = _engine.state.position.inMilliseconds;
    final activeIdx = AlignmentCalculator.findActiveLineIndex(_timings, posMs);
    if (activeIdx >= 0) return activeIdx;
    final selected = _selectedLineIndex;
    if (selected != null && selected >= 0 && selected < _song.lines.length) {
      return selected;
    }
    return (posMs > _timings.last.effectiveEndMs) ? (_timings.length - 1) : 0;
  }

  void _alignLineToPlayhead(int targetIdx, {required bool cascade}) {
    if (_timings.isEmpty ||
        targetIdx < 0 ||
        targetIdx >= _song.lines.length) {
      return;
    }
    final posMs = _engine.state.position.inMilliseconds;
    final next = AlignmentCalculator.alignLineToPosition(
      lines: _song.lines,
      currentNotes: _notes,
      lineIndex: targetIdx,
      targetPositionMs: posMs,
      cascade: cascade,
    );
    _updateNotes(next, recordUndo: true);

    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            cascade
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

  void _alignCurrentLineToPlayhead({required bool cascade}) {
    final targetIdx = _resolveTargetLineIndex();
    if (targetIdx < 0) return;
    _alignLineToPlayhead(targetIdx, cascade: cascade);
  }

  void _undoAlignment() {
    if (!mounted) return;
    if (_alignmentUndoStack.isEmpty) return;
    final prev = _alignmentUndoStack.removeLast();
    _updateNotes(prev, recordUndo: false);
  }

  void _resetAllAlignment() {
    if (!_hasManualAlignment) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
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
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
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
    unawaited(_seekAndPlayLine(t.effectiveStartMs));
  }

  Future<void> _seekAndPlayLine(int startMs) async {
    await _engine.seek(Duration(milliseconds: startMs));
    if (mounted && !_engine.state.isPlaying) {
      await _engine.play();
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
    final int? prevLineEndMs =
        index > 0 ? _timings[index - 1].effectiveEndMs : null;
    unawaited(
      _engine.startSingleLineLoop(
        lineIndex: index,
        effectiveStartMs: t.effectiveStartMs,
        effectiveEndMs: t.effectiveEndMs,
        prevLineEndMs: prevLineEndMs,
      ),
    );
  }

  void _onPlayLineSlowTts(int index) {
    if (index < 0 || index >= _song.lines.length) return;
    final line = _song.lines[index];
    if (!line.hasTts) return;
    final ttsPath = widget.initialBundle.resolveExistingTtsPath(line.ttsFile);
    if (ttsPath == null) return;
    unawaited(_engine.playTts(ttsPath, rate: 0.85));
  }

  void _onSetAbPoint(int index) {
    if (index < 0 || index >= _timings.length) return;
    final pendingA = _pendingAbStartIndex;
    if (pendingA == null) {
      setState(() => _pendingAbStartIndex = index);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('已设为起点 A（第 ${index + 1} 句），请点击另一句歌词设为终点 B'),
            duration: const Duration(seconds: 3),
          ),
        );
      return;
    }

    final a = pendingA <= index ? pendingA : index;
    final b = pendingA <= index ? index : pendingA;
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

  void _onAbCapsulePressed() {
    final st = _engine.state;
    if (st.loopMode == LoopMode.abRange) {
      _engine.clearLoop();
      return;
    }
    if (_pendingAbStartIndex != null) {
      setState(() => _pendingAbStartIndex = null);
      return;
    }
    final targetIdx = _resolveTargetLineIndex();
    if (targetIdx < 0) return;
    _onSetAbPoint(targetIdx);
  }

  ReadingOverride? _findReadingOverride(String lineId, int tokenIndex) {
    for (final ov in _notes.readingOverrides) {
      if (ov.lineId == lineId && ov.tokenIndex == tokenIndex) {
        return ov;
      }
    }
    return null;
  }

  bool _hasBreathMarkAfter(String lineId, int tokenIndex) {
    for (final b in _notes.breathMarks) {
      if (b.lineId == lineId && b.afterTokenIndex == tokenIndex) {
        return true;
      }
    }
    return false;
  }

  void _toggleStarLine(int index) {
    if (index < 0 || index >= _song.lines.length) return;
    final lineId = _song.lines[index].id;
    final next = List<String>.from(_notes.starredLines);
    if (next.contains(lineId)) {
      next.remove(lineId);
    } else {
      next.add(lineId);
    }
    _updateNotes(_notes.copyWith(starredLines: List.unmodifiable(next)));
  }

  void _toggleBreathMark(String lineId, int tokenIndex) {
    final next = List<BreathMark>.from(_notes.breathMarks);
    final existingIdx = next.indexWhere(
      (b) => b.lineId == lineId && b.afterTokenIndex == tokenIndex,
    );
    if (existingIdx >= 0) {
      next.removeAt(existingIdx);
    } else {
      next.add(BreathMark(lineId: lineId, afterTokenIndex: tokenIndex));
    }
    _updateNotes(_notes.copyWith(breathMarks: List.unmodifiable(next)));
  }

  void _saveReadingOverride(
    String lineId,
    int tokenIndex,
    String customReading,
    String customRomaji,
  ) {
    final r = customReading.trim();
    final rom = customRomaji.trim();
    if (r.isEmpty && rom.isEmpty) {
      _clearReadingOverride(lineId, tokenIndex);
      return;
    }
    final next = List<ReadingOverride>.from(_notes.readingOverrides);
    final existingIdx = next.indexWhere(
      (ov) => ov.lineId == lineId && ov.tokenIndex == tokenIndex,
    );
    final item = ReadingOverride(
      lineId: lineId,
      tokenIndex: tokenIndex,
      customReading: r,
      customRomaji: rom,
    );
    if (existingIdx >= 0) {
      next[existingIdx] = item;
    } else {
      next.add(item);
    }
    _updateNotes(_notes.copyWith(readingOverrides: List.unmodifiable(next)));
  }

  void _clearReadingOverride(String lineId, int tokenIndex) {
    final next = _notes.readingOverrides
        .where((ov) => !(ov.lineId == lineId && ov.tokenIndex == tokenIndex))
        .toList();
    _updateNotes(_notes.copyWith(readingOverrides: List.unmodifiable(next)));
  }

  void _saveLineMemo(String lineId, String memo) {
    final trimmed = memo.trim();
    final next = Map<String, String>.from(_notes.lineMemos);
    if (trimmed.isEmpty) {
      next.remove(lineId);
    } else {
      next[lineId] = trimmed;
    }
    _updateNotes(_notes.copyWith(lineMemos: Map.unmodifiable(next)));
  }

  String _vocabEntryIdFor(TokenItem token, VocabItem? vocab) {
    final surface = token.surface.trim().isNotEmpty
        ? token.surface.trim()
        : (vocab?.lemma.trim() ?? '');
    final reading = token.reading.trim().isNotEmpty
        ? token.reading.trim()
        : (vocab?.reading.trim() ?? '');
    return VocabBookEntry.buildId(
      songId: _song.songId,
      surface: surface,
      reading: reading,
    );
  }

  void _toggleVocabBookEntry({
    required int lineIndex,
    required TokenItem token,
    required VocabItem? vocab,
  }) {
    final entryId = _vocabEntryIdFor(token, vocab);
    VocabBook updated;
    if (_vocabBook.containsActive(entryId)) {
      updated = _vocabBook.softDelete(entryId);
    } else {
      final line = (lineIndex >= 0 && lineIndex < _song.lines.length)
          ? _song.lines[lineIndex]
          : null;
      final surface = token.surface.trim().isNotEmpty
          ? token.surface.trim()
          : (vocab?.lemma.trim() ?? '');
      final reading = token.reading.trim().isNotEmpty
          ? token.reading.trim()
          : (vocab?.reading.trim() ?? '');
      final relTts = token.hasTts
          ? token.ttsFile
          : ((vocab != null && vocab.hasTts) ? vocab.ttsFile : '');
      updated = _vocabBook.upsertEntry(
        VocabBookEntry(
          id: entryId,
          songId: _song.songId,
          songTitle: _song.meta.title,
          surface: surface,
          lemma: vocab?.lemma ?? '',
          reading: reading,
          romaji: token.romaji,
          pos: vocab?.pos ?? '',
          meaningInContext: vocab?.meaningInContext ?? '',
          lineId: line?.id ?? '',
          lineOriginal: line?.original ?? '',
          ttsFile: relTts,
          updatedAt: VocabBook.utcNowIso(),
          deleted: false,
        ),
      );
    }
    setState(() => _vocabBook = updated);
    unawaited(widget.storage.saveVocabBook(updated));
  }

  static bool _isEmptyLine(LineItem line) =>
      line.original.trim().isEmpty && line.tokens.isEmpty;

  int get _nonEmptyLineCount {
    var count = 0;
    for (final line in _song.lines) {
      if (!_isEmptyLine(line)) count++;
    }
    return count;
  }

  int _nextNonEmptyLineIndex(int from) {
    for (var i = from; i < _song.lines.length; i++) {
      if (!_isEmptyLine(_song.lines[i])) return i;
    }
    return _song.lines.length;
  }

  int _prevNonEmptyLineIndex(int before) {
    for (var i = before - 1; i >= 0; i--) {
      if (!_isEmptyLine(_song.lines[i])) return i;
    }
    return -1;
  }

  void _enterTapSyncMode() {
    final firstIdx = _nextNonEmptyLineIndex(0);
    if (firstIdx >= _song.lines.length) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('当前歌曲暂无可打轴歌词'),
            duration: Duration(seconds: 2),
          ),
        );
      return;
    }
    setState(() {
      _tapSyncMode = true;
      _tapSyncCursor = firstIdx;
      _tapSyncRecorded.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _tapSyncFocusNode.requestFocus();
    });
  }

  void _recordTapSyncPoint() {
    if (!_tapSyncMode || _tapSyncCursor >= _song.lines.length) return;
    final line = _song.lines[_tapSyncCursor];
    final posMs = _engine.state.position.inMilliseconds;
    setState(() {
      _tapSyncRecorded[line.id] = posMs;
      _selectedLineIndex = _tapSyncCursor;
      _tapSyncCursor = _nextNonEmptyLineIndex(_tapSyncCursor + 1);
    });
  }

  void _stepBackTapSync() {
    if (!_tapSyncMode) return;
    final prevIdx = _prevNonEmptyLineIndex(_tapSyncCursor);
    if (prevIdx < 0) return;
    final prevLineId = _song.lines[prevIdx].id;
    setState(() {
      _tapSyncCursor = prevIdx;
      _tapSyncRecorded.remove(prevLineId);
      _selectedLineIndex = prevIdx;
    });
  }

  void _saveAndExitTapSyncMode() {
    if (!_tapSyncMode) return;
    final recordedCount = _tapSyncRecorded.length;
    if (recordedCount == 0) {
      setState(() => _tapSyncMode = false);
      return;
    }

    final merged = <LineTimeOverride>[];
    final handledIds = <String>{};
    for (final existing in _notes.lineTimeOverrides) {
      final newMs = _tapSyncRecorded[existing.lineId];
      if (newMs != null) {
        merged.add(
          existing.copyWith(
            startMs: newMs,
            clearEndMs: true,
            cascadeDeltaMs: 0,
            source: 'tap_sync',
          ),
        );
        handledIds.add(existing.lineId);
      } else {
        merged.add(existing);
      }
    }
    for (final entry in _tapSyncRecorded.entries) {
      if (!handledIds.contains(entry.key)) {
        merged.add(
          LineTimeOverride(
            lineId: entry.key,
            startMs: entry.value,
            source: 'tap_sync',
          ),
        );
      }
    }

    setState(() {
      _tapSyncMode = false;
      _tapSyncRecorded.clear();
    });
    _updateNotes(
      _notes.copyWith(lineTimeOverrides: List.unmodifiable(merged)),
      recordUndo: true,
    );
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('已保存 $recordedCount 句拍空格打轴记录（可点撤销恢复）'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: _undoAlignment,
          ),
        ),
      );
  }

  void _cancelTapSyncMode() {
    if (!_tapSyncMode) return;
    setState(() {
      _tapSyncMode = false;
      _tapSyncRecorded.clear();
    });
  }

  void _setProgressiveEnabled(bool enabled) {
    if (enabled) {
      final startSpeed = _progressiveTrainer.activate(_progressiveConfig);
      _progressiveConfig = _progressiveTrainer.config;
      _setSpeed(startSpeed, debounce: false);
      setState(() {});
    } else {
      _progressiveTrainer.deactivate();
      _progressiveConfig = _progressiveConfig.copyWith(enabled: false);
      setState(() {});
    }
  }

  void _updateProgressiveConfig(ProgressiveSpeedConfig next) {
    final normalized = next.normalized(forceEnabled: _progressiveTrainer.isEnabled);
    _progressiveConfig = normalized;
    if (_progressiveTrainer.isEnabled) {
      final startSpeed = _progressiveTrainer.activate(normalized);
      _setSpeed(startSpeed, debounce: false);
    }
    setState(() {});
  }

  void _onTokenTap(int lineIndex, TokenItem token, {int? tokenIndex}) {
    final vocabId = token.vocabId;
    final vocab = vocabId != null ? _song.vocab[vocabId] : null;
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

    final vocabEntryId = _vocabEntryIdFor(token, vocab);
    final isInVocabBook = _vocabBook.containsActive(vocabEntryId);
    final lineId = line?.id;
    final hasBreath = (lineId != null && tokenIndex != null)
        ? _hasBreathMarkAfter(lineId, tokenIndex)
        : false;
    final existingOverride = (lineId != null && tokenIndex != null)
        ? _findReadingOverride(lineId, tokenIndex)
        : null;

    final palette = UtaePalette.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surfaceCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => VocabCardSheet(
        token: token,
        vocab: vocab,
        resolvedTtsPath: resolvedWordTts,
        onReplayTts: resolvedWordTts != null
            ? () => _engine.playTts(resolvedWordTts)
            : null,
        resolvedLineTtsPath: lineTtsPath,
        onPlayLineTts: lineTtsPath != null
            ? () => _engine.playTts(lineTtsPath, rate: 0.85)
            : null,
        isInVocabBook: isInVocabBook,
        onToggleVocabBook: () => _toggleVocabBookEntry(
          lineIndex: lineIndex,
          token: token,
          vocab: vocab,
        ),
        hasBreathMarkAfter: hasBreath,
        onToggleBreathMark: (lineId != null && tokenIndex != null)
            ? () => _toggleBreathMark(lineId, tokenIndex)
            : null,
        existingReadingOverride: existingOverride,
        onSaveReadingOverride: (lineId != null && tokenIndex != null)
            ? (customReading, customRomaji) => _saveReadingOverride(
                  lineId,
                  tokenIndex,
                  customReading,
                  customRomaji,
                )
            : null,
        onClearReadingOverride: (lineId != null && tokenIndex != null)
            ? () => _clearReadingOverride(lineId, tokenIndex)
            : null,
      ),
    );
  }

  void _onOpenLineDetail(int index) {
    if (index < 0 || index >= _song.lines.length) return;
    final line = _song.lines[index];
    final ttsPath = line.hasTts
        ? widget.initialBundle.resolveExistingTtsPath(line.ttsFile)
        : null;
    final isStarred = _notes.starredLines.contains(line.id);
    final initialMemo = _notes.lineMemos[line.id] ?? '';

    final palette = UtaePalette.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surfaceCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => LineDetailSheet(
        line: line,
        resolvedLineTtsPath: ttsPath,
        onPlayLineTts: ttsPath != null
            ? (rate) => _engine.playTts(ttsPath, rate: rate)
            : null,
        isStarred: isStarred,
        onToggleStar: () => _toggleStarLine(index),
        initialMemo: initialMemo,
        onSaveMemo: (memo) => _saveLineMemo(line.id, memo),
      ),
    );
  }

  void _openLyricsLayerSheet() {
    final palette = UtaePalette.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: palette.surfaceCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final sheetPalette = UtaePalette.of(context);
            void updateConfig(LyricsLayerConfig next) {
              setState(() => _layerConfig = next);
              setModalState(() {});
            }

            bool isPreset(LyricsLayerConfig preset) =>
                _layerConfig.showOriginal == preset.showOriginal &&
                _layerConfig.showFurigana == preset.showFurigana &&
                _layerConfig.showRomaji == preset.showRomaji &&
                _layerConfig.showTranslation == preset.showTranslation;

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 14),
                        decoration: BoxDecoration(
                          color: sheetPalette.borderSubtle,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Text(
                      '四层歌词显示',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: sheetPalette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _layerPresetChip(
                          palette: sheetPalette,
                          label: '入门全显',
                          selected: isPreset(LyricsLayerConfig.beginner),
                          onTap: () => updateConfig(LyricsLayerConfig.beginner),
                        ),
                        _layerPresetChip(
                          palette: sheetPalette,
                          label: '进阶去罗马音',
                          selected: isPreset(LyricsLayerConfig.intermediate),
                          onTap: () =>
                              updateConfig(LyricsLayerConfig.intermediate),
                        ),
                        _layerPresetChip(
                          palette: sheetPalette,
                          label: '盲唱纯原文',
                          selected: isPreset(LyricsLayerConfig.blind),
                          onTap: () => updateConfig(LyricsLayerConfig.blind),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Divider(height: 1, color: sheetPalette.borderSubtle),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _layerToggleChip(
                          palette: sheetPalette,
                          label: '日语原文',
                          selected: _layerConfig.showOriginal,
                          onSelected: (v) => updateConfig(
                            _layerConfig.copyWith(showOriginal: v),
                          ),
                        ),
                        _layerToggleChip(
                          palette: sheetPalette,
                          label: '振假名',
                          selected: _layerConfig.showFurigana,
                          onSelected: (v) => updateConfig(
                            _layerConfig.copyWith(showFurigana: v),
                          ),
                        ),
                        _layerToggleChip(
                          palette: sheetPalette,
                          label: '罗马音',
                          selected: _layerConfig.showRomaji,
                          onSelected: (v) => updateConfig(
                            _layerConfig.copyWith(showRomaji: v),
                          ),
                        ),
                        _layerToggleChip(
                          palette: sheetPalette,
                          label: '中文意译',
                          selected: _layerConfig.showTranslation,
                          onSelected: (v) => updateConfig(
                            _layerConfig.copyWith(showTranslation: v),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _layerPresetChip({
    required UtaePalette palette,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: selected ? palette.accent : palette.textSecondary,
        ),
      ),
      selected: selected,
      selectedColor: palette.accentSoft,
      backgroundColor: palette.surfaceSubtle,
      side: BorderSide(
        color: selected ? palette.accentBorder : palette.borderSubtle,
      ),
      showCheckmark: false,
      onSelected: (_) => onTap(),
    );
  }

  Widget _layerToggleChip({
    required UtaePalette palette,
    required String label,
    required bool selected,
    required ValueChanged<bool> onSelected,
  }) {
    return FilterChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: selected ? palette.accent : palette.textSecondary,
        ),
      ),
      selected: selected,
      selectedColor: palette.accentSoft,
      backgroundColor: palette.surfaceSubtle,
      checkmarkColor: palette.accent,
      side: BorderSide(
        color: selected ? palette.accentBorder : palette.borderSubtle,
      ),
      onSelected: onSelected,
    );
  }

  static String _formatClock(Duration d) {
    final totalSec = d.inSeconds < 0 ? 0 : d.inSeconds;
    final min = totalSec ~/ 60;
    final sec = totalSec % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  static String _formatOffsetSeconds(int offsetMs) {
    final seconds = offsetMs / 1000.0;
    if (offsetMs == 0) return '0.0s';
    final sign = offsetMs > 0 ? '+' : '';
    return '$sign${seconds.toStringAsFixed(1)}s';
  }

  @override
  void dispose() {
    _notesSaveDebounce?.cancel();
    _loopCycleSub?.cancel();
    _tapSyncFocusNode.dispose();
    unawaited(widget.storage.saveUserNotes(_notes).catchError((_) {}));
    if (_ownsEngine) {
      _engine.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return CallbackShortcuts(
      bindings: _tapSyncMode
          ? <ShortcutActivator, VoidCallback>{
              const SingleActivator(LogicalKeyboardKey.space):
                  _recordTapSyncPoint,
            }
          : const <ShortcutActivator, VoidCallback>{},
      child: Focus(
        focusNode: _tapSyncFocusNode,
        child: Scaffold(
          key: _scaffoldKey,
          backgroundColor: palette.canvasBg,
          endDrawer: _buildAdvancedDrawer(palette),
          body: Stack(
            children: [
              Positioned.fill(
                child: RepaintBoundary(
                  child: IgnorePointer(
                    child: _UtaeAmbientBackdrop(isDark: isDark),
                  ),
                ),
              ),
              SafeArea(
                child: Column(
                  children: [
                    _buildTopFloatingBar(palette),
                    _buildNoticeBanners(palette),
                    if (_tapSyncMode) _buildTapSyncBanner(palette),
                    Expanded(
                      child: _buildLyricsGlassCard(palette, isDark),
                    ),
                    _buildFloatingDock(palette),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 区域 2：独立通透毛玻璃歌词主卡片（零 BackdropFilter、物理分离顶栏与底栏，杜绝动态采样掉色块）。
  Widget _buildLyricsGlassCard(UtaePalette palette, bool isDark) {
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    final cardPadding = isWide
        ? const EdgeInsets.fromLTRB(20, 8, 20, 4)
        : const EdgeInsets.fromLTRB(8, 4, 8, 2);
    final borderRadius = BorderRadius.circular(22);

    return Padding(
      padding: cardPadding,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920),
          child: RepaintBoundary(
            child: DecoratedBox(
              key: const Key('practice_lyrics_glass_card'),
              decoration: BoxDecoration(
                borderRadius: borderRadius,
                boxShadow: [
                  BoxShadow(
                    color: isDark
                        ? const Color(0x2A000000)
                        : const Color(0x120D3B36),
                    blurRadius: isDark ? 20 : 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: borderRadius,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: borderRadius,
                    gradient: isDark
                        ? const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: <Color>[
                              Color(0x78132236),
                              Color(0x660E1B2C),
                            ],
                          )
                        : const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: <Color>[
                              Color(0x8CFFFFFF),
                              Color(0x6EF2FCFA),
                            ],
                          ),
                    border: Border.all(
                      color: isDark
                          ? palette.glassBorder
                          : const Color(0xCCFFFFFF),
                      width: isDark ? 1.0 : 1.2,
                    ),
                  ),
                  child: ListenableBuilder(
                    listenable: _engine,
                    builder: (context, _) {
                      final st = _engine.state;
                      final int activeIdx;
                      final lockedIdx = st.loopLineIndex;
                      if (st.loopMode == LoopMode.singleLine &&
                          lockedIdx != null &&
                          lockedIdx >= 0 &&
                          lockedIdx < _timings.length) {
                        activeIdx = lockedIdx;
                      } else {
                        activeIdx = AlignmentCalculator.findActiveLineIndex(
                          _timings,
                          st.position.inMilliseconds,
                        );
                      }
                      return LyricsView(
                        lines: _song.lines,
                        timings: _timings,
                        userNotes: _notes,
                        layerConfig: _layerConfig,
                        activeLineIndex: activeIdx,
                        selectedLineIndex: _selectedLineIndex,
                        engineState: st,
                        pendingAbStartIndex: _pendingAbStartIndex,
                        onLineTap: _onLineTap,
                        onToggleSingleLoop: _onToggleSingleLoop,
                        onSetAbPoint: _onSetAbPoint,
                        onOpenLineDetail: _onOpenLineDetail,
                        onTokenTap: (_, __) {},
                        onTokenTapWithIndex: (lineIdx, tokenIdx, token) =>
                            _onTokenTap(
                          lineIdx,
                          token,
                          tokenIndex: tokenIdx,
                        ),
                        onToggleStarLine: _toggleStarLine,
                        onPlayLineTts: _onPlayLineSlowTts,
                        onAlignToLine: (idx) =>
                            _alignLineToPlayhead(idx, cascade: true),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 拍空格打轴模式顶栏引导条（居中限宽 720px）。
  Widget _buildTapSyncBanner(UtaePalette palette) {
    final total = _nonEmptyLineCount;
    final doneCount = _tapSyncRecorded.length;
    final hasNext = _tapSyncCursor < _song.lines.length;
    final nextText = hasNext
        ? _song.lines[_tapSyncCursor].original
        : '全部歌词已打点完成，请点击「保存退出」生效';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: palette.accentSoft,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: palette.accentBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.touch_app_rounded,
                      size: 16,
                      color: palette.accent,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '拍空格打轴模式 · 打轴进度 $doneCount/$total',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: palette.accent,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  hasNext ? '下一句：$nextText' : nextText,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: palette.textPrimary,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.icon(
                      onPressed: hasNext ? _recordTapSyncPoint : null,
                      icon: const Icon(Icons.space_bar_rounded, size: 16),
                      label: const Text('打点下一句（空格）'),
                    ),
                    OutlinedButton.icon(
                      onPressed:
                          _prevNonEmptyLineIndex(_tapSyncCursor) >= 0
                              ? _stepBackTapSync
                              : null,
                      icon: const Icon(Icons.undo_rounded, size: 15),
                      label: const Text('退回一句'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _saveAndExitTapSyncMode,
                      icon: const Icon(Icons.check_rounded, size: 16),
                      label: const Text('保存退出'),
                    ),
                    TextButton(
                      onPressed: _cancelTapSyncMode,
                      child: const Text('取消'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 区域 1：顶部晶莹毛玻璃悬浮栏（居中限宽 920px）。
  Widget _buildTopFloatingBar(UtaePalette palette) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920),
          child: RepaintBoundary(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                boxShadow: [
                  BoxShadow(
                    color: palette.shadowColor,
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: palette.glassSurface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: palette.glassBorder, width: 1),
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: '返回曲库',
                            color: palette.textPrimary,
                            visualDensity: VisualDensity.compact,
                            onPressed: () => Navigator.of(context).maybePop(),
                            icon: const Icon(Icons.arrow_back_rounded, size: 22),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    _song.meta.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w700,
                                      color: palette.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.surfaceSubtle,
                                    borderRadius: BorderRadius.circular(999),
                                    border:
                                        Border.all(color: palette.borderSubtle),
                                  ),
                                  child: Text(
                                    _song.meta.isDualTrack ? '双轨' : '单轨',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: palette.textSecondary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: '四层歌词显示',
                            color: palette.textSecondary,
                            visualDensity: VisualDensity.compact,
                            onPressed: _openLyricsLayerSheet,
                            icon: const Icon(Icons.translate_rounded, size: 20),
                          ),
                          ValueListenableBuilder<ThemeMode>(
                            valueListenable: UtaeThemeController.instance,
                            builder: (context, mode, _) {
                              final isDark = mode == ThemeMode.dark;
                              return IconButton(
                                tooltip:
                                    isDark ? '切换浅青日间主题' : '切换深夜护眼主题',
                                color: palette.textSecondary,
                                visualDensity: VisualDensity.compact,
                                onPressed: UtaeThemeController.instance.toggle,
                                icon: Icon(
                                  isDark
                                      ? Icons.light_mode_rounded
                                      : Icons.dark_mode_rounded,
                                  size: 20,
                                ),
                              );
                            },
                          ),
                          IconButton(
                            tooltip: '打开高级调节抽屉',
                            color: palette.textSecondary,
                            visualDensity: VisualDensity.compact,
                            onPressed: () =>
                                _scaffoldKey.currentState?.openEndDrawer(),
                            icon: const Icon(Icons.menu_rounded, size: 22),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 顶栏正下方的紧凑轻提醒胶囊（支持关闭）。
  Widget _buildNoticeBanners(UtaePalette palette) {
    final loadErr = _loadError;
    return ListenableBuilder(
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

        final audioOutputWarning = _engine.state.audioOutputWarning;
        final banners = <Widget>[];
        if (loadErr != null) {
          banners.add(
            _noticePill(
              bg: palette.warningBg,
              fg: palette.warningFg,
              icon: Icons.error_outline_rounded,
              text: loadErr,
              onDismiss: () => setState(() => _loadError = null),
            ),
          );
        }
        if (audioOutputWarning != null && !_dismissAudioWarningBanner) {
          banners.add(
            _noticePill(
              bg: palette.warningBg,
              fg: palette.warningFg,
              icon: Icons.volume_off_rounded,
              text: audioOutputWarning,
              onDismiss: () =>
                  setState(() => _dismissAudioWarningBanner = true),
            ),
          );
        }
        if (_song.meta.isUnalignedEstimate && !_dismissEstimateBanner) {
          banners.add(
            _noticePill(
              bg: palette.warningBg,
              fg: palette.warningFg,
              icon: Icons.tune_rounded,
              text: '当前为估算占位时间轴，可使用底部对轴胶囊随时微调并自动保存。',
              onDismiss: () => setState(() => _dismissEstimateBanner = true),
            ),
          );
        }
        if (hasMismatch && !_dismissMismatchBanner) {
          banners.add(
            _noticePill(
              bg: palette.accentSoft,
              fg: palette.accent,
              icon: Icons.info_outline_rounded,
              text: '当前歌词为片段版，全曲后段暂无歌词，可随时使用对轴微调。',
              onDismiss: () => setState(() => _dismissMismatchBanner = true),
            ),
          );
        }

        if (banners.isEmpty) return const SizedBox.shrink();

        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < banners.length; i++) ...[
                    if (i > 0) const SizedBox(height: 6),
                    banners[i],
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _noticePill({
    required Color bg,
    required Color fg,
    required IconData icon,
    required String text,
    required VoidCallback onDismiss,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, size: 15, color: fg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                color: fg,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: onDismiss,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(Icons.close_rounded, size: 15, color: fg),
            ),
          ),
        ],
      ),
    );
  }

  /// 区域 3：底部晶莹毛玻璃悬浮圆角播放坞（骑边主播放键 + 可折叠 + 人声/伴奏分开竖直编排）。
  Widget _buildFloatingDock(UtaePalette palette) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: ListenableBuilder(
            listenable: _engine,
            builder: (context, _) {
              final st = _engine.state;
              final maxMs = st.duration.inMilliseconds > 0
                  ? st.duration.inMilliseconds.toDouble()
                  : 1.0;
              final curMs =
                  st.position.inMilliseconds.toDouble().clamp(0.0, maxMs);

              return Stack(
                clipBehavior: Clip.none,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 24),
                    child: RepaintBoundary(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(20),
                          boxShadow: [
                            BoxShadow(
                              color: palette.shadowColor,
                              blurRadius: 20,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(20),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                            child: Container(
                              width: double.infinity,
                              padding: EdgeInsets.fromLTRB(
                                16,
                                _isDockCollapsed ? 22 : 26,
                                16,
                                _isDockCollapsed ? 10 : 14,
                              ),
                              decoration: BoxDecoration(
                                color: palette.glassSurface,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: palette.glassBorder,
                                  width: 1,
                                ),
                              ),
                              child: Material(
                                type: MaterialType.transparency,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    // 第 1 行：进度条
                                    _buildDockProgressRow(
                                      palette: palette,
                                      st: st,
                                      curMs: curMs,
                                      maxMs: maxMs,
                                    ),
                                    if (!_isDockCollapsed) ...[
                                      const SizedBox(height: 6),
                                      // 第 2 行：保调变速 + 分开竖直编排人声/伴奏 + 预设胶囊
                                      _buildDockMixerRow(
                                          palette: palette, st: st),
                                      const SizedBox(height: 10),
                                      Divider(
                                        height: 1,
                                        color: palette.borderSubtle,
                                      ),
                                      const SizedBox(height: 10),
                                      // 第 3 行：歌词对轴 + A-B 片段循环 + 四层歌词 + 更多调节
                                      _buildDockActionRow(
                                          palette: palette, st: st),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // 顶部正中骑边主播放/暂停键（直径 48px，完整落在父 Stack 盒内避免上半圆点击穿透）
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Container(
                        key: const Key('practice_play_pause_button'),
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: st.isReady
                              ? null
                              : palette.textMuted.withValues(alpha: 0.45),
                          gradient: st.isReady
                              ? const LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    Color(0xFF4CE5CC),
                                    Color(0xFF15A092),
                                  ],
                                )
                              : null,
                          boxShadow: [
                            BoxShadow(
                              color:
                                  (st.isReady ? palette.accent : Colors.black)
                                      .withValues(alpha: isDark ? 0.45 : 0.34),
                              blurRadius: 14,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Material(
                          color: Colors.transparent,
                          shape: const CircleBorder(),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: st.isReady ? _engine.togglePlayPause : null,
                            child: Icon(
                              st.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 28,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // 右上角折叠/展开双箭头（保持相对白色卡片顶部 4px）
                  Positioned(
                    top: 28,
                    right: 6,
                    child: Material(
                      type: MaterialType.transparency,
                      child: IconButton(
                        tooltip: _isDockCollapsed ? '展开播放控制坞' : '折叠播放控制坞',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        padding: EdgeInsets.zero,
                        color: palette.textSecondary,
                        onPressed: () => setState(
                          () => _isDockCollapsed = !_isDockCollapsed,
                        ),
                        icon: Icon(
                          _isDockCollapsed
                              ? Icons.keyboard_double_arrow_up_rounded
                              : Icons.keyboard_double_arrow_down_rounded,
                          size: 19,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildDockProgressRow({
    required UtaePalette palette,
    required AudioEngineState st,
    required double curMs,
    required double maxMs,
  }) {
    return Row(
      children: [
        Text(
          _formatClock(st.position),
          style: TextStyle(
            fontSize: 12,
            fontFamily: 'monospace',
            fontWeight: FontWeight.w600,
            color: palette.accent,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3.5,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            child: Slider(
              value: curMs,
              min: 0,
              max: maxMs,
              onChanged: st.isReady
                  ? (v) => _engine.seek(Duration(milliseconds: v.round()))
                  : null,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          _formatClock(st.duration),
          style: TextStyle(
            fontSize: 12,
            fontFamily: 'monospace',
            color: palette.textSecondary,
          ),
        ),
      ],
    );
  }

  /// 第 2 行：宽屏（>=600px）左右均衡两栏紧凑排布，窄屏上下紧凑堆叠。
  Widget _buildDockMixerRow({
    required UtaePalette palette,
    required AudioEngineState st,
  }) {
    final speedWidget = _buildCompactSpeedControl(palette: palette, st: st);
    final stemsWidget = _buildCompactStemsControl(palette: palette, st: st);

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= 600) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(flex: 5, child: speedWidget),
              const SizedBox(width: 14),
              Container(width: 1, height: 84, color: palette.borderSubtle),
              const SizedBox(width: 14),
              Expanded(flex: 6, child: stemsWidget),
            ],
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            speedWidget,
            const SizedBox(height: 8),
            Divider(height: 1, color: palette.borderSubtle),
            const SizedBox(height: 8),
            stemsWidget,
          ],
        );
      },
    );
  }

  /// 左栏（保调变速区）：标签 + 数值、紧凑短滑块、4 枚快捷倍速芯片。
  Widget _buildCompactSpeedControl({
    required UtaePalette palette,
    required AudioEngineState st,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              '保调变速',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
            const Spacer(),
            Text(
              '${st.speed.toStringAsFixed(2)}x',
              style: TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w700,
                color: palette.accent,
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        SizedBox(
          height: 24,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2.8,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
            ),
            child: Slider(
              value:
                  st.speed.clamp(AudioEngine.minSpeed, AudioEngine.maxSpeed),
              min: AudioEngine.minSpeed,
              max: AudioEngine.maxSpeed,
              divisions: 20,
              onChanged: _onSpeedChanged,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: const [0.7, 0.85, 1.0, 1.15].map((sp) {
            final selected = (st.speed - sp).abs() < 0.01;
            return _dockMiniChip(
              palette: palette,
              label: '${sp}x',
              selected: selected,
              onTap: () => _onSpeedChanged(sp),
            );
          }).toList(),
        ),
      ],
    );
  }

  /// 右栏（双轨混音区）：4 枚紧凑混音预设芯片 + 两行竖直分开编排的短滑块。
  Widget _buildCompactStemsControl({
    required UtaePalette palette,
    required AudioEngineState st,
  }) {
    if (!st.isDualTrack) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: palette.surfaceSubtle,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: palette.borderSubtle),
        ),
        child: Row(
          children: [
            Icon(
              Icons.audiotrack_rounded,
              size: 14,
              color: palette.textSecondary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '单轨模式（升级双轨后可调人声/伴奏）',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: palette.textSecondary),
              ),
            ),
          ],
        ),
      );
    }

    const presets = <(MixPreset, String)>[
      (MixPreset.original, '原唱'),
      (MixPreset.guide, '导唱35%'),
      (MixPreset.ktv, '纯享KTV'),
      (MixPreset.acapella, '纯清唱'),
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: presets.map((entry) {
            final preset = entry.$1;
            final label = entry.$2;
            final selected = st.mixPreset == preset;
            return _dockMiniChip(
              palette: palette,
              label: label,
              selected: selected,
              onTap: () => _engine.applyMixPreset(preset),
            );
          }).toList(),
        ),
        const SizedBox(height: 6),
        _compactStemSlider(
          palette: palette,
          icon: Icons.mic_rounded,
          label: '人声',
          value: st.vocalsVolume,
          onChanged: _engine.setVocalsVolume,
        ),
        _compactStemSlider(
          palette: palette,
          icon: Icons.piano_rounded,
          label: '伴奏',
          value: st.instrumentalVolume,
          onChanged: _engine.setInstrumentalVolume,
        ),
      ],
    );
  }

  Widget _dockMiniChip({
    required UtaePalette palette,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
        decoration: BoxDecoration(
          color: selected
              ? null
              : isDark
                  ? palette.surfaceSubtle.withValues(alpha: 0.65)
                  : Colors.white.withValues(alpha: 0.65),
          gradient: selected
              ? const LinearGradient(
                  colors: [
                    Color(0xFF2CC5AE),
                    Color(0xFF18A09E),
                  ],
                )
              : null,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected
                ? Colors.transparent
                : isDark
                    ? palette.glassBorder
                    : Colors.white.withValues(alpha: 0.85),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? Colors.white : palette.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _compactStemSlider({
    required UtaePalette palette,
    required IconData icon,
    required String label,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return SizedBox(
      height: 24,
      child: Row(
        children: [
          Icon(icon, size: 14, color: palette.textSecondary),
          const SizedBox(width: 4),
          SizedBox(
            width: 28,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: palette.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 2),
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 164),
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 2.8,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 5),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 10),
                ),
                child: Slider(
                  value: value.clamp(0, 100),
                  min: 0,
                  max: 100,
                  onChanged: onChanged,
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          SizedBox(
            width: 34,
            child: Text(
              '${value.round()}%',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'monospace',
                color: palette.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 第 3 行：歌词对轴分段胶囊 + 重置按钮 + A-B 片段循环 + 四层歌词 + 更多调节。
  Widget _buildDockActionRow({
    required UtaePalette palette,
    required AudioEngineState st,
  }) {
    final isAbActive = st.loopMode == LoopMode.abRange;
    final isSelectingAb = _pendingAbStartIndex != null;
    final abLabel = isAbActive
        ? 'A-B 循环中 ×'
        : isSelectingAb
            ? '选终点 B (点此取消)'
            : 'A-B 片段循环';

    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          // 左侧：歌词对轴分段胶囊 + 紧挨重置按钮
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '歌词对轴',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: palette.textSecondary,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                decoration: BoxDecoration(
                  color: palette.surfaceSubtle,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: palette.borderSubtle),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _offsetSegmentButton(
                      palette: palette,
                      label: '-0.1s',
                      onTap: () => _nudgeGlobalOffset(-100),
                    ),
                    Container(
                      width: 1,
                      height: 16,
                      color: palette.borderSubtle,
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        _formatOffsetSeconds(_notes.lyricsOffsetMs),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w700,
                          color: _notes.lyricsOffsetMs != 0
                              ? palette.accent
                              : palette.textPrimary,
                        ),
                      ),
                    ),
                    Container(
                      width: 1,
                      height: 16,
                      color: palette.borderSubtle,
                    ),
                    _offsetSegmentButton(
                      palette: palette,
                      label: '+0.1s',
                      onTap: () => _nudgeGlobalOffset(100),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: '重置全部对齐',
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: _hasManualAlignment ? _resetAllAlignment : null,
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _hasManualAlignment
                          ? palette.accentSoft
                          : palette.surfaceSubtle,
                      border: Border.all(
                        color: _hasManualAlignment
                            ? palette.accentBorder
                            : palette.borderSubtle,
                      ),
                    ),
                    child: Icon(
                      Icons.restart_alt_rounded,
                      size: 16,
                      color: _hasManualAlignment
                          ? palette.accent
                          : palette.textMuted,
                    ),
                  ),
                ),
              ),
            ],
          ),
          // 右侧：功能胶囊组
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _dockPillButton(
                palette: palette,
                label: abLabel,
                icon: Icons.repeat_rounded,
                highlighted: isAbActive || isSelectingAb,
                onTap: _onAbCapsulePressed,
              ),
              _dockPillButton(
                palette: palette,
                label: '四层歌词 ▾',
                onTap: _openLyricsLayerSheet,
              ),
              _dockPillButton(
                palette: palette,
                label: '更多调节',
                icon: Icons.tune_rounded,
                onTap: () => _scaffoldKey.currentState?.openEndDrawer(),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _offsetSegmentButton({
    required UtaePalette palette,
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: palette.textPrimary,
          ),
        ),
      ),
    );
  }

  Widget _dockPillButton({
    required UtaePalette palette,
    required String label,
    IconData? icon,
    bool highlighted = false,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
        decoration: BoxDecoration(
          color: highlighted ? palette.accentSoft : palette.surfaceSubtle,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: highlighted ? palette.accentBorder : palette.borderSubtle,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 14,
                color: highlighted ? palette.accent : palette.textSecondary,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
                color: highlighted ? palette.accent : palette.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 区域 4：右侧滑出高级抽屉（宽 308px，收纳精准对轴、完整调音台与外观切换）。
  Widget _buildAdvancedDrawer(UtaePalette palette) {
    return Drawer(
      width: 308,
      backgroundColor: palette.surfaceCard,
      surfaceTintColor: Colors.transparent,
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            Row(
              children: [
                Text(
                  '高级调节',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '关闭抽屉',
                  visualDensity: VisualDensity.compact,
                  color: palette.textSecondary,
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            Divider(height: 16, color: palette.borderSubtle),

            // 分区 1：精准对轴工具
            Text(
              '精准对轴工具',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: palette.surfaceSubtle,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: palette.borderSubtle),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '全局偏移：${_formatOffsetSeconds(_notes.lyricsOffsetMs)}',
                    style: TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
                    ),
                  ),
                  Text(
                    '单句覆写：${_notes.lineTimeOverrides.length} 句',
                    style: TextStyle(
                      fontSize: 12,
                      color: palette.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: () {
                Navigator.of(context).maybePop();
                _alignCurrentLineToPlayhead(cascade: true);
              },
              icon: const Icon(Icons.my_location_rounded, size: 16),
              label: const Text('顺延对齐当前句'),
            ),
            const SizedBox(height: 6),
            OutlinedButton.icon(
              onPressed: () {
                Navigator.of(context).maybePop();
                _alignCurrentLineToPlayhead(cascade: false);
              },
              icon: const Icon(Icons.adjust_rounded, size: 16),
              label: const Text('仅对齐当前句（不顺延）'),
            ),
            const SizedBox(height: 6),
            OutlinedButton.icon(
              onPressed: () {
                Navigator.of(context).maybePop();
                _enterTapSyncMode();
              },
              icon: const Icon(Icons.touch_app_rounded, size: 16),
              label: const Text('进入拍空格打轴（Tap-to-Sync）'),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed:
                        _alignmentUndoStack.isNotEmpty ? _undoAlignment : null,
                    icon: const Icon(Icons.undo_rounded, size: 15),
                    label: const Text('撤销上一步', style: TextStyle(fontSize: 12)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _hasManualAlignment ? _resetAllAlignment : null,
                    icon: const Icon(Icons.restart_alt_rounded, size: 15),
                    label: const Text('重置对齐', style: TextStyle(fontSize: 12)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Divider(height: 1, color: palette.borderSubtle),
            const SizedBox(height: 14),

            // 分区 1.5：渐进加速训练器
            _buildProgressiveTrainerSection(palette),
            const SizedBox(height: 16),
            Divider(height: 1, color: palette.borderSubtle),
            const SizedBox(height: 16),

            // 分区 2：低频练唱偏好（Pre-roll 缓冲、循环状态与点词暂停背景）
            MixerPanel(
              engine: _engine,
              onSpeedChanged: _onSpeedChanged,
              onClearLoop: _engine.clearLoop,
              showTransport: false,
              showMixerAndSpeed: false,
              onPauseMainOnTtsChanged: _onPauseMainOnTtsChanged,
              onResumeMainAfterTtsChanged: _onResumeMainAfterTtsChanged,
            ),
            const SizedBox(height: 14),
            Divider(height: 1, color: palette.borderSubtle),
            const SizedBox(height: 10),

            // 分区 3：外观快捷切换
            ValueListenableBuilder<ThemeMode>(
              valueListenable: UtaeThemeController.instance,
              builder: (context, mode, _) {
                final isDark = mode == ThemeMode.dark;
                return SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    '深夜护眼深色模式',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    isDark ? '当前：深夜护眼' : '当前：浅青日间',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: palette.textSecondary,
                    ),
                  ),
                  value: isDark,
                  onChanged: (_) => UtaeThemeController.instance.toggle(),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 右侧抽屉：渐进加速训练器分组卡片。
  Widget _buildProgressiveTrainerSection(UtaePalette palette) {
    final cfg = _progressiveConfig;
    final isEnabled = _progressiveTrainer.isEnabled;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isEnabled ? palette.accentBorder : palette.borderSubtle,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.trending_up_rounded, size: 16, color: palette.accent),
              const SizedBox(width: 6),
              Text(
                '渐进加速训练器',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              '启用循环渐进加速',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: palette.textPrimary,
              ),
            ),
            value: isEnabled,
            onChanged: _setProgressiveEnabled,
          ),
          if (isEnabled) ...[
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: palette.accentSoft,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: palette.accentBorder),
              ),
              child: Text(
                _progressiveTrainer.statusSummary,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: palette.accent,
                ),
              ),
            ),
          ],
          _buildTrainerSelectorRow<double>(
            palette: palette,
            label: '起始速度',
            options: const [0.60, 0.70, 0.80],
            selected: cfg.startSpeed,
            format: (v) => '${v.toStringAsFixed(1)}x',
            isSame: (a, b) => (a - b).abs() < 0.01,
            onSelect: (v) => _updateProgressiveConfig(
              cfg.copyWith(
                startSpeed: v,
                targetSpeed: cfg.targetSpeed < v ? v : cfg.targetSpeed,
              ),
            ),
          ),
          const SizedBox(height: 6),
          _buildTrainerSelectorRow<double>(
            palette: palette,
            label: '目标速度',
            options: const [0.90, 1.00, 1.10],
            selected: cfg.targetSpeed,
            format: (v) => '${v.toStringAsFixed(1)}x',
            isSame: (a, b) => (a - b).abs() < 0.01,
            onSelect: (v) => _updateProgressiveConfig(
              cfg.copyWith(targetSpeed: v),
            ),
          ),
          const SizedBox(height: 6),
          _buildTrainerSelectorRow<double>(
            palette: palette,
            label: '每次递增',
            options: const [0.05, 0.10],
            selected: cfg.stepSpeed,
            format: (v) => '+${v.toStringAsFixed(2)}x',
            isSame: (a, b) => (a - b).abs() < 0.005,
            onSelect: (v) => _updateProgressiveConfig(
              cfg.copyWith(stepSpeed: v),
            ),
          ),
          const SizedBox(height: 6),
          _buildTrainerSelectorRow<int>(
            palette: palette,
            label: '每 N 遍加速',
            options: const [1, 2, 3],
            selected: cfg.loopsPerStep,
            format: (v) => '$v 遍',
            isSame: (a, b) => a == b,
            onSelect: (v) => _updateProgressiveConfig(
              cfg.copyWith(loopsPerStep: v),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '需配合单句循环或 A-B 循环使用',
            style: TextStyle(
              fontSize: 11,
              color: palette.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTrainerSelectorRow<T>({
    required UtaePalette palette,
    required String label,
    required List<T> options,
    required T selected,
    required String Function(T) format,
    required bool Function(T, T) isSame,
    required ValueChanged<T> onSelect,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            color: palette.textSecondary,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: options.map((opt) {
            final isSel = isSame(opt, selected);
            return _dockMiniChip(
              palette: palette,
              label: format(opt),
              selected: isSel,
              onTap: () => onSelect(opt),
            );
          }).toList(),
        ),
      ],
    );
  }
}

/// 轻量纯 Flutter 氛围渐变画布（v1 夏夜薄荷清风 / 极光薄荷微星，单次 Canvas 绘制、零层合缝）。
class _UtaeAmbientBackdrop extends StatelessWidget {
  final bool isDark;

  const _UtaeAmbientBackdrop({required this.isDark});

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _UtaeAmbientBackdropPainter(isDark: isDark),
      size: Size.infinite,
    );
  }
}

class _UtaeAmbientBackdropPainter extends CustomPainter {
  final bool isDark;

  const _UtaeAmbientBackdropPainter({required this.isDark});

  /// 深夜模式克制星光点缀（7 颗避开中央歌词区的边缘星点，其中 2 颗带极轻柔微型十字星芒，零随机闪烁）。
  static const List<(double x, double y, double r, double alpha, bool hasCross)>
      _nightStars = <(double, double, double, double, bool)>[
    (0.09, 0.12, 1.2, 0.24, false),
    (0.21, 0.07, 0.95, 0.18, false),
    (0.89, 0.14, 1.35, 0.26, true),
    (0.94, 0.34, 1.0, 0.20, false),
    (0.07, 0.52, 0.9, 0.16, false),
    (0.11, 0.78, 1.25, 0.24, true),
    (0.90, 0.80, 1.15, 0.22, false),
  ];

  /// 日间左上角自然椭尖树叶簇定义：(归一化 x, 归一化 y, 长度系数, 宽度比, 顺枝偏角弧度)。
  static const List<(double x, double y, double len, double widthRatio, double angle)>
      _dayLeaves = <(double, double, double, double, double)>[
    // 沿主斜枝 1（(-0.02, 0.03) -> (0.36, 0.30)）
    (0.04, 0.06, 0.095, 0.34, 0.22),
    (0.07, 0.09, 0.088, 0.32, 1.08),
    (0.12, 0.11, 0.092, 0.33, 0.08),
    (0.15, 0.14, 0.084, 0.31, 0.96),
    (0.20, 0.16, 0.086, 0.32, 0.18),
    (0.23, 0.20, 0.078, 0.30, 1.02),
    (0.28, 0.22, 0.074, 0.30, 0.24),
    (0.31, 0.26, 0.066, 0.28, 0.88),
    (0.35, 0.29, 0.060, 0.27, 0.52),
    // 沿上侧长枝 2（(0.05, -0.02) -> (0.42, 0.17)）
    (0.10, 0.02, 0.086, 0.32, 0.68),
    (0.16, 0.04, 0.082, 0.31, -0.18),
    (0.21, 0.07, 0.078, 0.30, 0.62),
    (0.27, 0.09, 0.074, 0.29, -0.12),
    (0.32, 0.12, 0.068, 0.28, 0.54),
    (0.37, 0.14, 0.060, 0.27, 0.12),
    (0.41, 0.16, 0.052, 0.26, 0.36),
    // 沿中下垂枝 3（(-0.02, 0.17) -> (0.27, 0.48)）
    (0.03, 0.20, 0.090, 0.33, 0.42),
    (0.06, 0.25, 0.084, 0.32, 1.36),
    (0.11, 0.28, 0.082, 0.31, 0.38),
    (0.14, 0.34, 0.076, 0.30, 1.32),
    (0.19, 0.37, 0.072, 0.29, 0.48),
    (0.22, 0.43, 0.064, 0.28, 1.24),
    (0.26, 0.47, 0.056, 0.27, 0.86),
    // 沿左下短细枝 4（(-0.02, 0.31) -> (0.16, 0.54)）
    (0.03, 0.36, 0.078, 0.31, 0.58),
    (0.08, 0.44, 0.068, 0.29, 1.42),
    (0.14, 0.52, 0.058, 0.27, 0.96),
  ];

  static Path _buildDayBranchPath(Size size) {
    final w = size.width;
    final h = size.height;
    return Path()
      // 主斜枝 1
      ..moveTo(-0.02 * w, 0.03 * h)
      ..quadraticBezierTo(0.17 * w, 0.13 * h, 0.36 * w, 0.30 * h)
      // 上侧长枝 2
      ..moveTo(0.05 * w, -0.02 * h)
      ..quadraticBezierTo(0.22 * w, 0.08 * h, 0.42 * w, 0.17 * h)
      // 中下垂枝 3
      ..moveTo(-0.02 * w, 0.17 * h)
      ..quadraticBezierTo(0.12 * w, 0.28 * h, 0.27 * w, 0.48 * h)
      // 左下短细枝 4
      ..moveTo(-0.02 * w, 0.31 * h)
      ..quadraticBezierTo(0.06 * w, 0.42 * h, 0.16 * w, 0.54 * h);
  }

  static Path _buildDayLeavesPath(Size size) {
    final w = size.width;
    final h = size.height;
    final refSide = math.min(w, h);
    final path = Path();

    for (final leaf in _dayLeaves) {
      final bx = w * leaf.$1;
      final by = h * leaf.$2;
      final len = refSide * leaf.$3;
      final halfW = len * leaf.$4;
      final angle = leaf.$5;

      final cosA = math.cos(angle);
      final sinA = math.sin(angle);
      final nx = -sinA;
      final ny = cosA;

      final tipX = bx + cosA * len;
      final tipY = by + sinA * len;
      final midX = bx + cosA * (len * 0.46);
      final midY = by + sinA * (len * 0.46);

      path
        ..moveTo(bx, by)
        ..quadraticBezierTo(
          midX + nx * halfW,
          midY + ny * halfW,
          tipX,
          tipY,
        )
        ..quadraticBezierTo(
          midX - nx * halfW,
          midY - ny * halfW,
          bx,
          by,
        )
        ..close();
    }
    return path;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final maxSide = math.max(size.width, size.height);
    final minSide = math.min(size.width, size.height);

    if (!isDark) {
      // 日间模式：多层柔和薄荷蓝绿渐变（0 MaskFilter.blur，过渡丝滑无断层）
      final basePaint = Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Color(0xFFD3F1EB),
            Color(0xFFEAF9F6),
            Color(0xFFDDF4F0),
          ],
          stops: <double>[0.0, 0.52, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, basePaint);

      // 右上柔和晴空薄荷蓝光晕
      final skyTopRight = Paint()
        ..shader = const RadialGradient(
          center: Alignment(0.86, -0.78),
          radius: 1.08,
          colors: <Color>[
            Color(0xD9C8EBF8),
            Color(0x66C8EBF8),
            Color(0x00C8EBF8),
          ],
          stops: <double>[0.0, 0.48, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, skyTopRight);

      // 左上柔和薄荷晨雾光晕
      final mintTopLeft = Paint()
        ..shader = const RadialGradient(
          center: Alignment(-0.82, -0.74),
          radius: 0.98,
          colors: <Color>[
            Color(0xA6D3F1EB),
            Color(0x40D3F1EB),
            Color(0x00D3F1EB),
          ],
          stops: <double>[0.0, 0.50, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, mintTopLeft);

      // 中下暖白阳光柔光晕
      final warmGlow = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.18, 0.64),
          radius: 0.92,
          colors: <Color>[
            Colors.white.withValues(alpha: 0.42),
            const Color(0xFFEAF9F6).withValues(alpha: 0.18),
            const Color(0xFFEAF9F6).withValues(alpha: 0.0),
          ],
          stops: const <double>[0.0, 0.52, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, warmGlow);

      // 左上角清新斑驳树阴剪影：3 层轻微偏移与微扩低透明度矢量叠加（零 MaskFilter.blur）
      final branchPath = _buildDayBranchPath(size);
      final leavesPath = _buildDayLeavesPath(size);
      final baseStrokeWidth = (minSide * 0.0042).clamp(1.6, 3.2);

      final layers = <(Offset offset, double scale, Color color, double strokeScale)>[
        (
          const Offset(6, 8),
          1.024,
          const Color(0xFF3E7B6D).withValues(alpha: 0.022),
          1.45,
        ),
        (
          const Offset(3, 4),
          1.012,
          const Color(0xFF3A7366).withValues(alpha: 0.036),
          1.18,
        ),
        (
          Offset.zero,
          1.0,
          const Color(0xFF356B5E).withValues(alpha: 0.050),
          1.0,
        ),
      ];

      for (final layer in layers) {
        canvas.save();
        canvas.translate(layer.$1.dx, layer.$1.dy);
        if (layer.$2 != 1.0) {
          canvas.scale(layer.$2, layer.$2);
        }
        final branchPaint = Paint()
          ..color = layer.$3
          ..style = PaintingStyle.stroke
          ..strokeWidth = baseStrokeWidth * layer.$4
          ..strokeCap = StrokeCap.round;
        final leafPaint = Paint()
          ..color = layer.$3
          ..style = PaintingStyle.fill;
        canvas.drawPath(branchPath, branchPaint);
        canvas.drawPath(leavesPath, leafPaint);
        canvas.restore();
      }

      // 树影缝隙 2 处极淡暖白日光透斑（纯 RadialGradient，无硬边）
      final sunSpot1Center = Offset(size.width * 0.18, size.height * 0.15);
      final sunSpot1Radius = minSide * 0.24;
      canvas.drawCircle(
        sunSpot1Center,
        sunSpot1Radius,
        Paint()
          ..shader = RadialGradient(
            colors: <Color>[
              Colors.white.withValues(alpha: 0.22),
              Colors.white.withValues(alpha: 0.08),
              Colors.white.withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.48, 1.0],
          ).createShader(
            Rect.fromCircle(center: sunSpot1Center, radius: sunSpot1Radius),
          ),
      );

      final sunSpot2Center = Offset(size.width * 0.11, size.height * 0.34);
      final sunSpot2Radius = minSide * 0.19;
      canvas.drawCircle(
        sunSpot2Center,
        sunSpot2Radius,
        Paint()
          ..shader = RadialGradient(
            colors: <Color>[
              Colors.white.withValues(alpha: 0.20),
              Colors.white.withValues(alpha: 0.06),
              Colors.white.withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.48, 1.0],
          ).createShader(
            Rect.fromCircle(center: sunSpot2Center, radius: sunSpot2Radius),
          ),
      );
    } else {
      // 深夜模式：深海夜蓝 (#0B1424) → 平滑 RadialGradient 极光光带（零 MaskFilter.blur）+ 确定性微星
      canvas.drawRect(
        rect,
        Paint()..color = const Color(0xFF0B1424),
      );

      final auroraTop = Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.72, -0.68),
          radius: 1.05,
          colors: <Color>[
            const Color(0xFF144248).withValues(alpha: 0.62),
            const Color(0xFF0F3442).withValues(alpha: 0.28),
            const Color(0xFF0F3442).withValues(alpha: 0.0),
          ],
          stops: const <double>[0.0, 0.52, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, auroraTop);

      final auroraBottom = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.78, 0.72),
          radius: 1.0,
          colors: <Color>[
            const Color(0xFF0F3442).withValues(alpha: 0.58),
            const Color(0xFF144248).withValues(alpha: 0.24),
            const Color(0xFF144248).withValues(alpha: 0.0),
          ],
          stops: const <double>[0.0, 0.50, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, auroraBottom);

      // 斜向柔和暗薄荷极光光带（缩放坐标 + RadialGradient，彻底消除 MaskFilter.blur）
      canvas.save();
      canvas.translate(size.width * 0.48, size.height * 0.26);
      canvas.rotate(-0.24);
      canvas.scale(1.0, 0.22);
      final ribbonRadius = maxSide * 0.48;
      final ribbonCircle = Rect.fromCircle(
        center: Offset.zero,
        radius: ribbonRadius,
      );
      canvas.drawCircle(
        Offset.zero,
        ribbonRadius,
        Paint()
          ..shader = RadialGradient(
            colors: <Color>[
              const Color(0xFF1A585E).withValues(alpha: 0.36),
              const Color(0xFF144248).withValues(alpha: 0.16),
              const Color(0xFF144248).withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.54, 1.0],
          ).createShader(ribbonCircle),
      );
      canvas.restore();

      // 确定性克制星光点缀（零 MaskFilter.blur）
      final starPaint = Paint()..style = PaintingStyle.fill;
      final crossPaint = Paint()
        ..color = const Color(0xFFD8FFF6).withValues(alpha: 0.22)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.7
        ..strokeCap = StrokeCap.round;
      for (final star in _nightStars) {
        final center = Offset(size.width * star.$1, size.height * star.$2);
        starPaint.color = const Color(0xFFD8FFF6).withValues(alpha: star.$4);
        canvas.drawCircle(center, star.$3, starPaint);
        if (star.$5) {
          final arm = star.$3 > 1.3 ? 4.2 : 3.8;
          canvas.drawLine(
            Offset(center.dx - arm, center.dy),
            Offset(center.dx + arm, center.dy),
            crossPaint,
          );
          canvas.drawLine(
            Offset(center.dx, center.dy - arm),
            Offset(center.dx, center.dy + arm),
            crossPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _UtaeAmbientBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}
