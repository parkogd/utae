import 'dart:async';

import 'package:flutter/material.dart';

import '../models/engine_models.dart';
import '../services/engine_runner.dart';
import 'theme/utae_theme.dart';

/// 将引擎 JSONL 进度流的 stage 映射为中文阶段说明。
String engineStageLabelZh(String stage) {
  switch (stage) {
    case 'downloading':
      return '获取音源与封面';
    case 'fetching_lyrics':
      return '检索多源歌词';
    case 'separating':
      return '人声与伴奏分离';
    case 'aligning':
      return '歌词时间轴对齐';
    case 'analyzing':
      return '歌词解析与词典生成';
    case 'tts':
      return '预渲染真人发音';
    case 'packaging':
      return '组装歌曲包与更新索引';
    case 'completed':
      return '任务已完成';
    case 'lyrics_missing':
      return '未命中有效日语歌词';
    case 'failed':
      return '任务执行失败';
    default:
      return stage.isEmpty ? '准备中' : stage;
  }
}

class EngineTaskDialogResult {
  final bool succeeded;
  final bool cancelled;
  final bool notesMayBeStale;
  final String? songId;
  final String message;

  const EngineTaskDialogResult({
    required this.succeeded,
    this.cancelled = false,
    this.notesMayBeStale = false,
    this.songId,
    this.message = '',
  });
}

/// 桌面端可复用的流式引擎任务进度弹窗（用于单曲升级双轨、无损重解析歌词等）。
class EngineTaskDialog extends StatefulWidget {
  final String title;
  final String subtitle;
  final EngineRunner runner;
  final Stream<EngineProgressEvent> Function() streamBuilder;
  final bool? isDesktopOverride;

  const EngineTaskDialog({
    super.key,
    required this.title,
    required this.subtitle,
    required this.runner,
    required this.streamBuilder,
    this.isDesktopOverride,
  });

  static Future<EngineTaskDialogResult?> show(
    BuildContext context, {
    required String title,
    required String subtitle,
    required EngineRunner runner,
    required Stream<EngineProgressEvent> Function() streamBuilder,
    bool? isDesktopOverride,
  }) {
    return showDialog<EngineTaskDialogResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => EngineTaskDialog(
        title: title,
        subtitle: subtitle,
        runner: runner,
        streamBuilder: streamBuilder,
        isDesktopOverride: isDesktopOverride,
      ),
    );
  }

  @override
  State<EngineTaskDialog> createState() => _EngineTaskDialogState();
}

class _EngineTaskDialogState extends State<EngineTaskDialog> {
  static const Duration _logFlushInterval = Duration(milliseconds: 50);

  StreamSubscription<EngineProgressEvent>? _sub;
  final ScrollController _scrollController = ScrollController();
  Timer? _logFlushTimer;
  bool _logDirty = false;
  bool _running = true;
  bool _succeeded = false;
  bool _cancelled = false;
  bool _notesMayBeStale = false;
  double _progress = 0.0;
  String _stage = '';
  String _message = '正在启动引擎任务...';
  String? _errorMessage;
  String? _songId;
  final List<String> _logs = <String>[];

  bool get _isDesktop =>
      widget.isDesktopOverride ?? widget.runner.isDesktopPlatform;

  @override
  void initState() {
    super.initState();
    if (!_isDesktop) {
      _running = false;
      _message = '该桌面引擎任务仅在 Windows 桌面端可用';
      return;
    }
    _startTask();
  }

  @override
  void dispose() {
    _cancelLogFlushTimer();
    _sub?.cancel();
    if (_running) {
      widget.runner.cancelActiveProcess();
    }
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollLogToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.jumpTo(
        _scrollController.position.maxScrollExtent,
      );
    });
  }

  void _scheduleLogFlush() {
    _logDirty = true;
    if (_logFlushTimer?.isActive ?? false) return;
    _logFlushTimer = Timer(_logFlushInterval, () {
      _logFlushTimer = null;
      if (!mounted || !_logDirty) return;
      _logDirty = false;
      setState(() {});
      _scrollLogToBottom();
    });
  }

  void _cancelLogFlushTimer() {
    _logFlushTimer?.cancel();
    _logFlushTimer = null;
    _logDirty = false;
  }

  void _appendLog(String text) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _logs.add('[$hh:$mm:$ss] $text');
  }

  void _startTask() {
    if (!_isDesktop) return;
    _appendLog('开始执行：${widget.title}');
    final stream = widget.streamBuilder();
    _sub = stream.listen(
      (evt) {
        if (!mounted) return;
        _stage = evt.stage;
        _progress = evt.progress.clamp(0.0, 1.0);
        if (evt.message.trim().isNotEmpty) {
          _message = evt.message.trim();
          _appendLog('[${engineStageLabelZh(evt.stage)}] $_message');
        }
        final evtSongId = evt.songId?.trim();
        if (evtSongId != null && evtSongId.isNotEmpty) {
          _songId = evtSongId;
        }
        if (evt.notesMayBeStale == true) {
          _notesMayBeStale = true;
        }
        if (evt.isCompleted) {
          _succeeded = true;
          _progress = 1.0;
          _cancelLogFlushTimer();
          setState(() {});
          _scrollLogToBottom();
        } else if (evt.isFailed) {
          _succeeded = false;
          final evtErr = evt.error?.trim();
          _errorMessage = (evtErr != null && evtErr.isNotEmpty)
              ? evtErr
              : evt.message;
          _cancelLogFlushTimer();
          setState(() {});
          _scrollLogToBottom();
        } else {
          _scheduleLogFlush();
        }
      },
      onError: (Object err) {
        if (!mounted) return;
        _cancelLogFlushTimer();
        setState(() {
          _running = false;
          _succeeded = false;
          _errorMessage = err.toString();
          _message = '任务执行失败';
          _appendLog('错误：$err');
        });
        _scrollLogToBottom();
      },
      onDone: () {
        if (!mounted) return;
        _cancelLogFlushTimer();
        setState(() {
          _running = false;
          if (!_cancelled && _errorMessage == null && _stage == 'completed') {
            _succeeded = true;
          }
        });
        _scrollLogToBottom();
      },
      cancelOnError: false,
    );
  }

  Future<void> _cancelTask() async {
    if (!_running) return;
    _cancelLogFlushTimer();
    setState(() {
      _cancelled = true;
      _running = false;
      _message = '正在取消任务...';
      _appendLog('用户已取消任务');
    });
    _scrollLogToBottom();
    await _sub?.cancel();
    _sub = null;
    await widget.runner.cancelActiveProcess();
    if (!mounted) return;
    setState(() {
      _message = '任务已取消';
    });
  }

  void _closeDialog() {
    Navigator.of(context).pop(
      EngineTaskDialogResult(
        succeeded: _succeeded,
        cancelled: _cancelled,
        notesMayBeStale: _notesMayBeStale,
        songId: _songId,
        message: _errorMessage ?? _message,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    if (!_isDesktop) {
      return AlertDialog(
        title: Row(
          children: [
            Icon(Icons.desktop_windows_rounded, color: palette.accent),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                widget.title,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          '该桌面引擎任务仅在 Windows 桌面端可用',
          style: TextStyle(
            fontSize: 14,
            height: 1.5,
            color: palette.textSecondary,
          ),
        ),
        actions: [
          FilledButton(
            onPressed: _closeDialog,
            child: const Text('关闭'),
          ),
        ],
      );
    }

    final pct = (_progress * 100).round();
    final err = _errorMessage;

    return PopScope(
      canPop: !_running,
      child: AlertDialog(
        title: Row(
          children: [
            RepaintBoundary(
              child: Icon(
                _running
                    ? Icons.autorenew_rounded
                    : _succeeded
                        ? Icons.check_circle_rounded
                        : Icons.error_outline_rounded,
                color: _running
                    ? palette.accent
                    : _succeeded
                        ? palette.successFg
                        : palette.dangerFg,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                widget.title,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.subtitle,
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Text(
                      engineStageLabelZh(_stage),
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: palette.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '$pct%',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        color: palette.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                RepaintBoundary(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      minHeight: 8,
                      value: _running && _progress <= 0 ? null : _progress,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  _message,
                  style: TextStyle(
                    fontSize: 13,
                    color: palette.textSecondary,
                  ),
                ),
                if (err != null && err.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: palette.dangerBg,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: palette.dangerFg.withValues(alpha: 0.45),
                      ),
                    ),
                    child: SelectableText(
                      err,
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.dangerFg,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
                if (_succeeded && _notesMayBeStale) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: palette.warningBg,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: palette.warningFg.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      '提示：本次升级已保留你的个人笔记文件，但由于时间轴或分词已更新，建议进入练唱页复核既有的手动对轴与换气点标记。',
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.warningFg,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(top: 6),
                  title: Text(
                    '详细进度日志（${_logs.length} 条）',
                    style: TextStyle(
                      fontSize: 13,
                      color: palette.textSecondary,
                    ),
                  ),
                  children: [
                    RepaintBoundary(
                      child: Container(
                        width: double.infinity,
                        height: 160,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: palette.borderSubtle),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(7),
                          child: Material(
                            color: palette.surfaceSubtle,
                            child: SelectionArea(
                              child: Scrollbar(
                                controller: _scrollController,
                                thumbVisibility: true,
                                child: ListView.builder(
                                  controller: _scrollController,
                                  padding: const EdgeInsets.all(10),
                                  physics: const ClampingScrollPhysics(),
                                  itemCount: _logs.isEmpty ? 1 : _logs.length,
                                  itemBuilder: (context, index) {
                                    final lineText = _logs.isEmpty
                                        ? '暂无进度日志'
                                        : _logs[index];
                                    return Text(
                                      lineText,
                                      softWrap: true,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontFamily: 'Consolas',
                                        fontFamilyFallback: const ['monospace'],
                                        color: palette.textPrimary,
                                        height: 1.45,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        actions: [
          if (_running)
            OutlinedButton.icon(
              onPressed: _cancelTask,
              icon: const Icon(Icons.stop_circle_outlined, size: 18),
              label: const Text('取消任务'),
            )
          else
            FilledButton(
              onPressed: _closeDialog,
              child: Text(_succeeded ? '完成并刷新曲库' : '关闭'),
            ),
        ],
      ),
    );
  }
}
