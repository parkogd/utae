import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/engine_models.dart';
import '../services/engine_runner.dart';
import '../services/storage.dart';
import 'engine_task_dialog.dart';
import 'practice_page.dart';
import 'settings_page.dart';
import 'theme/utae_theme.dart';

enum _SourceMode { url, localAudio }

enum _LyricsStrategy { candidate, manual, auto }

/// Windows / 桌面端专属：新建歌曲工作台（音源探测 → 多源歌词勾选防错版 → 流式制歌与取消）。
class CreateSongPage extends StatefulWidget {
  final StorageService storage;
  final EngineRunner? engineRunner;
  final bool? isDesktopOverride;

  const CreateSongPage({
    super.key,
    required this.storage,
    this.engineRunner,
    this.isDesktopOverride,
  });

  @override
  State<CreateSongPage> createState() => _CreateSongPageState();
}

class _CreateSongPageState extends State<CreateSongPage> {
  late final EngineRunner _runner;

  bool get _isDesktop => widget.isDesktopOverride ?? _runner.isDesktopPlatform;

  EngineEnvironmentStatus? _envStatus;
  bool _checkingEnv = true;

  // Step 1: 音源与基础信息
  _SourceMode _sourceMode = _SourceMode.url;
  final _urlController = TextEditingController();
  final _titleController = TextEditingController();
  final _artistController = TextEditingController();
  String? _localAudioPath;
  String? _coverPath;
  double? _detectedDurationSec;
  bool _inspecting = false;
  bool _skipTts = false;
  bool _allowWhisperFallback = false;
  String? _demucsModelOverride;

  // Step 2: 多源搜歌词与策略
  final _lyricsQueryController = TextEditingController();
  final _manualLyricsController = TextEditingController();
  _LyricsStrategy _lyricsStrategy = _LyricsStrategy.candidate;
  bool _searchingLyrics = false;
  List<LyricsCandidate> _candidates = const [];
  Map<String, String> _sourceErrors = const {};
  String? _selectedCandidateId;
  bool _hasSearchedLyrics = false;

  // Step 3: 制歌任务状态
  StreamSubscription<EngineProgressEvent>? _taskSub;
  bool _creating = false;
  bool _createdAnySong = false;
  double _progress = 0.0;
  String _stage = '';
  String _statusMessage = '';
  String? _taskError;
  String? _completedSongId;
  bool _lyricsDurationMismatchWarning = false;
  bool _showLogs = false;
  final List<String> _logs = <String>[];
  final ScrollController _logScrollController = ScrollController();

  /// 仅追踪 Utae 自己在系统临时目录中生成的临时 `.lrc` 文件；绝不指向用户本地原文件。
  String? _tempLyricsFilePath;

  @override
  void initState() {
    super.initState();
    _runner = widget.engineRunner ?? EngineRunner(storage: widget.storage);
    if (!_isDesktop) {
      _checkingEnv = false;
      return;
    }
    _loadEnv();
  }

  @override
  void dispose() {
    _taskSub?.cancel();
    if (_creating) {
      _runner.cancelActiveProcess();
    }
    _cleanupTempLyricsFileSync();
    _urlController.dispose();
    _titleController.dispose();
    _artistController.dispose();
    _lyricsQueryController.dispose();
    _manualLyricsController.dispose();
    _logScrollController.dispose();
    super.dispose();
  }

  Future<void> _loadEnv() async {
    setState(() => _checkingEnv = true);
    await _runner.loadOverrides();
    final status = _runner.detectEnvironment();
    if (!mounted) return;
    setState(() {
      _envStatus = status;
      _checkingEnv = false;
    });
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(storage: widget.storage),
      ),
    );
    if (!mounted) return;
    await _loadEnv();
  }

  void _showSnack(String msg, {bool isError = false}) {
    final palette = UtaePalette.of(context);
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 140),
          child: SingleChildScrollView(
            child: SelectableText(
              msg,
              style: isError ? TextStyle(color: palette.dangerFg) : null,
            ),
          ),
        ),
        backgroundColor: isError ? palette.dangerBg : null,
      ),
    );
  }

  void _appendLog(String line) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _logs.add('[$hh:$mm:$ss] $line');
  }

  static String _formatSeconds(double sec) {
    final total = sec.round();
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String _sourceLabel(String source) {
    switch (source) {
      case 'netease':
        return '网易云音乐';
      case 'lrclib':
        return 'LRCLIB';
      case 'utaten':
        return 'UtaTen';
      case 'utanet':
        return 'Uta-Net';
      default:
        return source;
    }
  }

  static ({Color bg, Color fg}) _sourceColors(
    String source,
    UtaePalette palette,
  ) {
    switch (source) {
      case 'netease':
        return (bg: palette.dangerBg, fg: palette.dangerFg);
      case 'lrclib':
        return (bg: palette.infoBg, fg: palette.infoFg);
      case 'utaten':
        return (bg: palette.accentSoft, fg: palette.accent);
      case 'utanet':
        return (bg: palette.successBg, fg: palette.successFg);
      default:
        return (bg: palette.surfaceSubtle, fg: palette.textSecondary);
    }
  }

  /// 创建由 Utae 托管的系统临时 `.lrc` 文件（显式 UTF-8 编码）。
  Future<String> _createManagedTempLyricsFile(String content) async {
    _cleanupTempLyricsFileSync();
    final tempDir = Directory.systemTemp;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final tmpPath = p.join(tempDir.path, 'utae_lyrics_$stamp.lrc');
    final file = File(tmpPath);
    await file.writeAsString(content, encoding: utf8, flush: true);
    _tempLyricsFilePath = tmpPath;
    return tmpPath;
  }

  /// 仅清理 Utae 自己创建在系统临时目录中的 `.lrc` 文件，严禁删除用户本地原始文件。
  void _cleanupTempLyricsFileSync() {
    final path = _tempLyricsFilePath;
    _tempLyricsFilePath = null;
    if (path == null || path.trim().isEmpty) return;
    try {
      final normTemp = p.normalize(Directory.systemTemp.absolute.path);
      final normTarget = p.normalize(File(path).absolute.path);
      if (!p.isWithin(normTemp, normTarget)) return;
      final f = File(normTarget);
      if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (_) {
      // 忽略清理异常
    }
  }

  Future<void> _pickLocalAudio() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择本地音频文件',
      type: FileType.custom,
      allowedExtensions: const [
        'mp3',
        'flac',
        'wav',
        'm4a',
        'ogg',
        'opus',
        'aac',
        'wma',
      ],
    );
    if (result == null || result.files.isEmpty) return;
    final picked = result.files.single.path;
    if (picked == null || picked.trim().isEmpty) return;
    if (!mounted) return;
    setState(() {
      _localAudioPath = picked;
      if (_titleController.text.trim().isEmpty) {
        _titleController.text = p.basenameWithoutExtension(picked);
      }
    });
  }

  Future<void> _pickCoverImage() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择歌曲封面图片',
      type: FileType.image,
    );
    if (result == null || result.files.isEmpty) return;
    final picked = result.files.single.path;
    if (picked == null || picked.trim().isEmpty) return;
    if (!mounted) return;
    setState(() {
      _coverPath = picked;
    });
  }

  Future<void> _inspectMedia() async {
    if (!_isDesktop) return;
    final env = _envStatus;
    if (env == null || !env.isReady) {
      _showSnack('引擎环境未就绪，请先前往引擎设置完成配置', isError: true);
      return;
    }

    final url = _sourceMode == _SourceMode.url ? _urlController.text.trim() : '';
    final audio =
        _sourceMode == _SourceMode.localAudio ? (_localAudioPath ?? '').trim() : '';
    if (url.isEmpty && audio.isEmpty) {
      _showSnack(
        _sourceMode == _SourceMode.url ? '请先输入在线视频链接' : '请先选择本地音频文件',
        isError: true,
      );
      return;
    }

    setState(() => _inspecting = true);
    try {
      final info = await _runner.inspectMedia(
        url: url.isNotEmpty ? url : null,
        audioPath: audio.isNotEmpty ? audio : null,
      );
      if (!mounted) return;
      setState(() {
        if (info.title.trim().isNotEmpty) {
          _titleController.text = info.title.trim();
        }
        if (info.artist.trim().isNotEmpty) {
          _artistController.text = info.artist.trim();
        }
        _detectedDurationSec = info.durationSec;
        if (_lyricsQueryController.text.trim().isEmpty) {
          _lyricsQueryController.text = _buildDefaultLyricsQuery();
        }
      });
      final detectedDur = info.durationSec;
      final durDesc = detectedDur != null
          ? '，时长 ${_formatSeconds(detectedDur)}'
          : '';
      _showSnack('已识别元数据：${info.title.isEmpty ? '（无标题）' : info.title}$durDesc');
    } catch (e) {
      if (!mounted) return;
      _showSnack('自动识别失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _inspecting = false);
      }
    }
  }

  String _buildDefaultLyricsQuery() {
    final title = _titleController.text.trim();
    final artist = _artistController.text.trim();
    if (title.isNotEmpty && artist.isNotEmpty) {
      return '$title $artist';
    }
    return title.isNotEmpty ? title : artist;
  }

  Future<void> _searchLyrics() async {
    if (!_isDesktop) return;
    final env = _envStatus;
    if (env == null || !env.isReady) {
      _showSnack('引擎环境未就绪，请先前往引擎设置完成配置', isError: true);
      return;
    }

    var query = _lyricsQueryController.text.trim();
    if (query.isEmpty) {
      query = _buildDefaultLyricsQuery();
      if (query.isNotEmpty) {
        _lyricsQueryController.text = query;
      }
    }
    final title = _titleController.text.trim();
    final artist = _artistController.text.trim();
    if (query.isEmpty && title.isEmpty && artist.isEmpty) {
      _showSnack('请先填写歌名/歌手或输入歌词检索词', isError: true);
      return;
    }

    setState(() {
      _searchingLyrics = true;
      _sourceErrors = const {};
    });

    try {
      final result = await _runner.searchLyrics(
        query: query,
        title: title,
        artist: artist,
        durationSec: _detectedDurationSec,
        limit: 10,
      );
      if (!mounted) return;
      String? autoSelectedId;
      if (result.candidates.isNotEmpty) {
        final preferred = result.candidates.where(
          (c) => c.durationMismatchWarning != true,
        );
        autoSelectedId = preferred.isNotEmpty
            ? preferred.first.id
            : result.candidates.first.id;
      }
      setState(() {
        _hasSearchedLyrics = true;
        _candidates = result.candidates;
        _sourceErrors = result.sourceErrors;
        _selectedCandidateId = autoSelectedId;
        if (result.candidates.isNotEmpty &&
            _lyricsStrategy == _LyricsStrategy.auto) {
          _lyricsStrategy = _LyricsStrategy.candidate;
        }
      });
      if (result.candidates.isEmpty) {
        _showSnack('未检索到候选歌词，可调整关键词或切换为手动粘贴歌词');
      }
    } catch (e) {
      if (!mounted) return;
      _showSnack('搜索多源歌词失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _searchingLyrics = false);
      }
    }
  }

  Future<void> _importLocalLyricsToEditor() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '导入本地歌词文件（.lrc / .txt）',
      type: FileType.custom,
      allowedExtensions: const ['lrc', 'txt'],
    );
    if (result == null || result.files.isEmpty) return;
    final pickedPath = result.files.single.path;
    if (pickedPath == null || pickedPath.trim().isEmpty) return;

    try {
      final content = await File(pickedPath).readAsString(encoding: utf8);
      if (!mounted) return;
      setState(() {
        _manualLyricsController.text = content;
        _lyricsStrategy = _LyricsStrategy.manual;
      });
      _showSnack('已载入本地歌词内容（不会修改原文件）');
    } catch (e) {
      if (!mounted) return;
      _showSnack('读取本地歌词文件失败（请确认 UTF-8 编码）：$e', isError: true);
    }
  }

  Future<void> _showFullLyricsDialog(LyricsCandidate candidate) async {
    final palette = UtaePalette.of(context);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              candidate.title.isEmpty ? '候选歌词全文' : candidate.title,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${_sourceLabel(candidate.source)}'
              '${candidate.artist.isNotEmpty ? ' · ${candidate.artist}' : ''}'
              ' · ${candidate.lineCount} 句',
              style: TextStyle(fontSize: 12, color: palette.textSecondary),
            ),
          ],
        ),
        content: SizedBox(
          width: 560,
          height: 420,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: palette.surfaceSubtle,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: palette.borderSubtle),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                candidate.lrcText.trim().isEmpty
                    ? '（无全文内容）'
                    : candidate.lrcText,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.65,
                  color: palette.textPrimary,
                ),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: () {
              setState(() {
                _selectedCandidateId = candidate.id;
                _lyricsStrategy = _LyricsStrategy.candidate;
              });
              Navigator.of(ctx).pop();
            },
            child: const Text('选中此版本'),
          ),
        ],
      ),
    );
  }

  LyricsCandidate? get _selectedCandidate {
    final targetId = _selectedCandidateId;
    if (targetId == null) return null;
    for (final c in _candidates) {
      if (c.id == targetId) return c;
    }
    return null;
  }

  Future<void> _startCreation() async {
    if (!_isDesktop) return;
    if (_creating) return;
    final env = _envStatus;
    if (env == null || !env.isReady) {
      _showSnack('引擎环境未就绪，请先前往引擎设置完成配置', isError: true);
      return;
    }
    if (!widget.storage.hasConfiguredDataDir) {
      _showSnack('请先在曲库页或设置页选择 Utae_Data 数据目录', isError: true);
      return;
    }

    final url = _sourceMode == _SourceMode.url ? _urlController.text.trim() : '';
    final audio =
        _sourceMode == _SourceMode.localAudio ? (_localAudioPath ?? '').trim() : '';
    if (url.isEmpty && audio.isEmpty) {
      _showSnack(
        _sourceMode == _SourceMode.url ? '请先输入在线视频链接' : '请先选择本地音频文件',
        isError: true,
      );
      return;
    }

    String? lyricsPathToUse;
    if (_lyricsStrategy == _LyricsStrategy.candidate) {
      final chosen = _selectedCandidate;
      if (chosen == null) {
        _showSnack('请先搜索并勾选一条候选歌词，或切换为手动粘贴 / 自动抓取模式', isError: true);
        return;
      }
      if (chosen.lrcText.trim().isEmpty) {
        _showSnack('所选候选歌词正文为空，请选择其他版本', isError: true);
        return;
      }
      try {
        lyricsPathToUse = await _createManagedTempLyricsFile(chosen.lrcText);
      } catch (e) {
        if (!mounted) return;
        _showSnack('写入临时歌词文件失败：$e', isError: true);
        return;
      }
    } else if (_lyricsStrategy == _LyricsStrategy.manual) {
      final manualText = _manualLyricsController.text.trim();
      if (manualText.isEmpty) {
        _showSnack('请先粘贴歌词文本或导入本地歌词文件', isError: true);
        return;
      }
      try {
        lyricsPathToUse = await _createManagedTempLyricsFile(manualText);
      } catch (e) {
        if (!mounted) return;
        _showSnack('写入临时歌词文件失败：$e', isError: true);
        return;
      }
    }

    if (!mounted) {
      _cleanupTempLyricsFileSync();
      return;
    }

    setState(() {
      _creating = true;
      _progress = 0.0;
      _stage = '';
      _statusMessage = '正在启动制歌引擎...';
      _taskError = null;
      _completedSongId = null;
      _lyricsDurationMismatchWarning = false;
      _logs.clear();
      _appendLog('启动单曲制作任务');
    });

    final stream = _runner.createSongStream(
      url: url.isNotEmpty ? url : null,
      audioPath: audio.isNotEmpty ? audio : null,
      lyricsPath: lyricsPathToUse,
      title: _titleController.text.trim().isEmpty
          ? null
          : _titleController.text.trim(),
      artist: _artistController.text.trim().isEmpty
          ? null
          : _artistController.text.trim(),
      coverPath: _coverPath,
      skipTts: _skipTts,
      allowWhisperFallback: _allowWhisperFallback,
      demucsModel: _demucsModelOverride,
    );

    _taskSub = stream.listen(
      (evt) {
        if (!mounted) return;
        setState(() {
          _stage = evt.stage;
          _progress = evt.progress.clamp(0.0, 1.0);
          if (evt.message.trim().isNotEmpty) {
            _statusMessage = evt.message.trim();
            _appendLog('[${engineStageLabelZh(evt.stage)}] $_statusMessage');
          }
          if (evt.lyricsDurationMismatch == true) {
            _lyricsDurationMismatchWarning = true;
          }
          if (evt.isCompleted) {
            _completedSongId = evt.songId?.trim();
            _createdAnySong = true;
            _progress = 1.0;
          } else if (evt.isLyricsMissing) {
            _taskError = evt.message.trim().isNotEmpty
                ? evt.message.trim()
                : '全部词源均未命中有效日语歌词，请手动粘贴歌词或勾选「允许 Whisper 纯听写兜底」。';
          } else if (evt.isFailed) {
            final evtErr = evt.error?.trim();
            _taskError = (evtErr != null && evtErr.isNotEmpty)
                ? evtErr
                : evt.message;
          }
        });
      },
      onError: (Object err) {
        _cleanupTempLyricsFileSync();
        if (!mounted) return;
        setState(() {
          _creating = false;
          _taskError = err.toString();
          _statusMessage = '制歌失败';
          _appendLog('异常终止：$err');
        });
      },
      onDone: () {
        _cleanupTempLyricsFileSync();
        if (!mounted) return;
        setState(() {
          _creating = false;
        });
      },
      cancelOnError: false,
    );
  }

  Future<void> _cancelCreation() async {
    if (!_creating) return;
    await _taskSub?.cancel();
    _taskSub = null;
    await _runner.cancelActiveProcess();
    _cleanupTempLyricsFileSync();
    if (!mounted) return;
    setState(() {
      _creating = false;
      _statusMessage = '已取消制作任务';
      _appendLog('用户主动取消任务，已终止子进程并清理临时歌词文件');
    });
  }

  Future<void> _openCompletedSong() async {
    final songId = _completedSongId;
    if (songId == null || songId.isEmpty) return;
    try {
      final bundle = await widget.storage.loadSongBundle(songId);
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PracticePage(
            storage: widget.storage,
            initialBundle: bundle,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('打开新歌失败：$e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    if (!_isDesktop) {
      return Scaffold(
        backgroundColor: palette.canvasBg,
        appBar: AppBar(
          backgroundColor: palette.surfaceCard,
          surfaceTintColor: Colors.transparent,
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(height: 1, color: palette.borderSubtle),
          ),
          title: Text(
            '桌面端制歌工作台',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Card(
              margin: const EdgeInsets.all(24),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.desktop_windows_rounded,
                      size: 48,
                      color: palette.accent,
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '桌面端专属功能',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '移动端仅提供纯离线练唱播放，桌面制歌工作台仅在 Windows 桌面端可用',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.5,
                        color: palette.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.arrow_back_rounded, size: 18),
                      label: const Text('返回'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final env = _envStatus;
    final envReady = env?.isReady ?? false;

    return PopScope(
      canPop: !_creating,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _creating) {
          _showSnack('任务正在运行，请先点击「取消任务」再离开页面');
        }
      },
      child: Scaffold(
        backgroundColor: palette.canvasBg,
        appBar: AppBar(
          backgroundColor: palette.surfaceCard,
          surfaceTintColor: Colors.transparent,
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(height: 1, color: palette.borderSubtle),
          ),
          title: Text(
            '桌面端制歌工作台',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
          leading: IconButton(
            tooltip: '返回曲库',
            onPressed: _creating
                ? null
                : () => Navigator.of(context).pop(_createdAnySong),
            icon: const Icon(Icons.arrow_back_rounded),
          ),
          actions: [
            TextButton.icon(
              onPressed: _creating ? null : _openSettings,
              icon: const Icon(Icons.settings_rounded, size: 18),
              label: const Text('引擎设置'),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: _checkingEnv
            ? const Center(
                child: RepaintBoundary(child: CircularProgressIndicator()),
              )
            : Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 960),
                  child: ListView(
                    padding: const EdgeInsets.all(20),
                    children: [
                      if (!envReady) _buildEnvNotReadyBanner(env, palette),
                      _buildStep1SourceCard(envReady, palette),
                      const SizedBox(height: 16),
                      _buildStep2LyricsCard(envReady, palette),
                      const SizedBox(height: 16),
                      _buildStep3ExecutionCard(envReady, palette),
                      const SizedBox(height: 28),
                    ],
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildEnvNotReadyBanner(
    EngineEnvironmentStatus? env,
    UtaePalette palette,
  ) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.warningBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.warningFg.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, color: palette.warningFg),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Python 制歌引擎环境未就绪',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: palette.warningFg,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  (env != null && env.guidanceMessage.isNotEmpty)
                      ? env.guidanceMessage
                      : '请先前往设置页配置本机 engine/.venv/Scripts/python.exe。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: palette.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          FilledButton.icon(
            onPressed: _openSettings,
            icon: const Icon(Icons.settings_rounded, size: 18),
            label: const Text('前往设置'),
          ),
        ],
      ),
    );
  }

  Widget _buildStep1SourceCard(bool envReady, UtaePalette palette) {
    final durSec = _detectedDurationSec;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _buildStepNumber(1, palette),
                const SizedBox(width: 10),
                Text(
                  '选择音源与基础信息',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                const Spacer(),
                if (durSec != null)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: palette.infoBg,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: palette.infoFg.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      '目标时长 ${_formatSeconds(durSec)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: palette.infoFg,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            SegmentedButton<_SourceMode>(
              segments: const [
                ButtonSegment<_SourceMode>(
                  value: _SourceMode.url,
                  icon: Icon(Icons.link_rounded, size: 18),
                  label: Text('在线链接（B 站等）'),
                ),
                ButtonSegment<_SourceMode>(
                  value: _SourceMode.localAudio,
                  icon: Icon(Icons.audio_file_rounded, size: 18),
                  label: Text('本地音频文件'),
                ),
              ],
              selected: {_sourceMode},
              onSelectionChanged: _creating
                  ? null
                  : (sel) {
                      setState(() {
                        _sourceMode = sel.first;
                        _detectedDurationSec = null;
                      });
                    },
            ),
            const SizedBox(height: 14),
            if (_sourceMode == _SourceMode.url)
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _urlController,
                      enabled: !_creating,
                      decoration: const InputDecoration(
                        labelText: '视频/音频链接',
                        hintText: '粘贴 B 站 BV 链接或其他 yt-dlp 支持的链接',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.tonalIcon(
                    onPressed: (_creating || _inspecting || !envReady)
                        ? null
                        : _inspectMedia,
                    icon: _inspecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: RepaintBoundary(
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : const Icon(Icons.auto_fix_high_rounded, size: 18),
                    label: const Text('自动识别标题与时长'),
                  ),
                ],
              )
            else
              Row(
                children: [
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: palette.surfaceSubtle,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: palette.borderSubtle),
                      ),
                      child: Text(
                        _localAudioPath ?? '尚未选择本地音频（支持 MP3 / FLAC / WAV / M4A / OPUS 等）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: _localAudioPath == null
                              ? palette.textMuted
                              : palette.textPrimary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    onPressed: _creating ? null : _pickLocalAudio,
                    icon: const Icon(Icons.folder_open_rounded, size: 18),
                    label: const Text('选择音频'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    onPressed: (_creating ||
                            _inspecting ||
                            !envReady ||
                            _localAudioPath == null)
                        ? null
                        : _inspectMedia,
                    icon: _inspecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: RepaintBoundary(
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : const Icon(Icons.auto_fix_high_rounded, size: 18),
                    label: const Text('识别时长'),
                  ),
                ],
              ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _titleController,
                    enabled: !_creating,
                    decoration: const InputDecoration(
                      labelText: '歌名（可手动修改）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _artistController,
                    enabled: !_creating,
                    decoration: const InputDecoration(
                      labelText: '歌手（可选）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: _creating ? null : _pickCoverImage,
                  icon: const Icon(Icons.image_outlined, size: 18),
                  label: Text(
                    _coverPath == null ? '选择自定义封面（可选）' : '更换封面',
                  ),
                ),
                if (_coverPath != null) ...[
                  const SizedBox(width: 10),
                  Expanded(
                      child: Text(
                        p.basename(_coverPath ?? ''),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: palette.textSecondary,
                          fontSize: 13,
                        ),
                      ),
                  ),
                  IconButton(
                    tooltip: '清除自定义封面',
                    onPressed:
                        _creating ? null : () => setState(() => _coverPath = null),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 18,
              runSpacing: 4,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _skipTts,
                      onChanged: _creating
                          ? null
                          : (v) => setState(() => _skipTts = v ?? false),
                    ),
                    const Text('跳过 TTS 预渲染（加快制歌）', style: TextStyle(fontSize: 13)),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _allowWhisperFallback,
                      onChanged: _creating
                          ? null
                          : (v) => setState(
                                () => _allowWhisperFallback = v ?? false,
                              ),
                    ),
                    const Text(
                      '允许 Whisper 纯听写兜底（无词源时）',
                      style: TextStyle(fontSize: 13),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            InputDecorator(
              decoration: const InputDecoration(
                labelText: '人声分离模式',
                border: OutlineInputBorder(),
                isDense: true,
                contentPadding:
                    EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String?>(
                  value: _demucsModelOverride,
                  isExpanded: true,
                  items: const <DropdownMenuItem<String?>>[
                    DropdownMenuItem<String?>(
                      value: null,
                      child: Text(
                        '跟随全局设置',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem<String?>(
                      value: 'htdemucs',
                      child: Text(
                        '标准人声（真人 / 流行推荐）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem<String?>(
                      value: 'bs_roformer',
                      child: Text(
                        '歌姬 / 二次元增强（初音 / Vocaloid 推荐）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem<String?>(
                      value: 'htdemucs_ft',
                      child: Text(
                        '精细多轨增强（复杂编曲推荐）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                  onChanged: _creating
                      ? null
                      : (v) => setState(() => _demucsModelOverride = v),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStep2LyricsCard(bool envReady, UtaePalette palette) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _buildStepNumber(2, palette),
                const SizedBox(width: 10),
                Text(
                  '多源搜歌词与版本锁定（防片段错版）',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('勾选上方候选版本（推荐）'),
                  selected: _lyricsStrategy == _LyricsStrategy.candidate,
                  onSelected: _creating
                      ? null
                      : (_) => setState(
                            () => _lyricsStrategy = _LyricsStrategy.candidate,
                          ),
                ),
                ChoiceChip(
                  label: const Text('手动粘贴 / 导入本地歌词'),
                  selected: _lyricsStrategy == _LyricsStrategy.manual,
                  onSelected: _creating
                      ? null
                      : (_) => setState(
                            () => _lyricsStrategy = _LyricsStrategy.manual,
                          ),
                ),
                ChoiceChip(
                  label: const Text('跳过预览，交给引擎自动抓取'),
                  selected: _lyricsStrategy == _LyricsStrategy.auto,
                  onSelected: _creating
                      ? null
                      : (_) => setState(
                            () => _lyricsStrategy = _LyricsStrategy.auto,
                          ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (_lyricsStrategy == _LyricsStrategy.candidate) ...[
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _lyricsQueryController,
                      enabled: !_creating,
                      decoration: const InputDecoration(
                        labelText: '歌词检索词（留空则自动使用歌名 + 歌手）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      onSubmitted: (_) {
                        if (!_creating && !_searchingLyrics && envReady) {
                          _searchLyrics();
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    onPressed: (_creating || _searchingLyrics || !envReady)
                        ? null
                        : _searchLyrics,
                    icon: _searchingLyrics
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: RepaintBoundary(
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : const Icon(Icons.search_rounded, size: 18),
                    label: const Text('搜索多源歌词'),
                  ),
                ],
              ),
              if (_sourceErrors.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '部分词源暂不可用：${_sourceErrors.keys.map(_sourceLabel).join('、')}',
                  style: TextStyle(fontSize: 12, color: palette.warningFg),
                ),
              ],
              const SizedBox(height: 12),
              if (!_hasSearchedLyrics)
                Text(
                  '点击「搜索多源歌词」即可并发检索网易云、LRCLIB、UtaTen、Uta-Net 候选歌词。勾选后将在制歌时 100% 锁定所选版本，不会二次抓错。',
                  style: TextStyle(color: palette.textSecondary, fontSize: 13),
                )
              else if (_candidates.isEmpty)
                Text(
                  '未检索到候选日语歌词，可调整关键词重试，或切换为「手动粘贴 / 导入本地歌词」。',
                  style: TextStyle(color: palette.textSecondary, fontSize: 13),
                )
              else
                Column(
                  children: _candidates
                      .map((c) => _buildCandidateCard(c, palette))
                      .toList(),
                ),
            ] else if (_lyricsStrategy == _LyricsStrategy.manual) ...[
              Row(
                children: [
                  Text(
                    '支持 LRC 带时间轴歌词或纯文本日语歌词：',
                    style: TextStyle(color: palette.textSecondary, fontSize: 13),
                  ),
                  const Spacer(),
                  OutlinedButton.icon(
                    onPressed: _creating ? null : _importLocalLyricsToEditor,
                    icon: const Icon(Icons.upload_file_rounded, size: 18),
                    label: const Text('导入本地 .lrc / .txt'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _manualLyricsController,
                enabled: !_creating,
                minLines: 6,
                maxLines: 12,
                decoration: const InputDecoration(
                  hintText: '在此粘贴日语歌词全文，或点击右上角导入本地歌词文件...',
                  border: OutlineInputBorder(),
                ),
              ),
            ] else
              Text(
                '将直接由引擎内置多源瀑布流（网易云 → LRCLIB → UtaTen → Uta-Net → B 站简介/字幕）自动检索歌词。若歌曲存在 Game size / TV size 多个版本，建议优先使用「勾选上方候选版本」以防错版。',
                style: TextStyle(
                  color: palette.textSecondary,
                  fontSize: 13,
                  height: 1.5,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCandidateCard(LyricsCandidate c, UtaePalette palette) {
    final isSelected = _selectedCandidateId == c.id;
    final srcColors = _sourceColors(c.source, palette);
    final isMismatch = c.durationMismatchWarning == true;
    final durMs = c.durationMs;
    final preview = c.previewLines.take(5).join('\n');

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: isSelected ? palette.accentSoft : palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isSelected
              ? palette.accentBorder
              : isMismatch
                  ? palette.dangerFg.withValues(alpha: 0.5)
                  : palette.borderSubtle,
          width: isSelected ? 1.5 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: _creating
            ? null
            : () => setState(() => _selectedCandidateId = c.id),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    isSelected
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    size: 20,
                    color: isSelected ? palette.accent : palette.textMuted,
                  ),
                  const SizedBox(width: 8),
                  _buildTag(
                    _sourceLabel(c.source),
                    bg: srcColors.bg,
                    fg: srcColors.fg,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${c.title}${c.artist.isNotEmpty ? ' — ${c.artist}' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => _showFullLyricsDialog(c),
                    child: const Text('查看全文'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (c.album.isNotEmpty)
                    _buildTag(
                      '专辑：${c.album}',
                      bg: palette.surfaceCard,
                      fg: palette.textSecondary,
                      borderColor: palette.borderSubtle,
                    ),
                  if (durMs != null && durMs > 0)
                    _buildTag(
                      '时长 ${_formatSeconds(durMs / 1000.0)}',
                      bg: palette.surfaceCard,
                      fg: palette.textSecondary,
                      borderColor: palette.borderSubtle,
                    ),
                  _buildTag(
                    '${c.lineCount} 句',
                    bg: palette.surfaceCard,
                    fg: palette.textSecondary,
                    borderColor: palette.borderSubtle,
                  ),
                  _buildTag(
                    c.hasTimestamps ? '带时间轴' : '纯文本',
                    bg: c.hasTimestamps ? palette.successBg : palette.warningBg,
                    fg: c.hasTimestamps ? palette.successFg : palette.warningFg,
                  ),
                  if (isMismatch)
                    _buildTag(
                      '错版预警：疑似 Game/TV size 片段',
                      bg: palette.dangerBg,
                      fg: palette.dangerFg,
                    ),
                ],
              ),
              if (preview.trim().isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: palette.canvasBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: palette.borderSubtle),
                  ),
                  child: Text(
                    preview,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: palette.textSecondary,
                      height: 1.45,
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

  Widget _buildStep3ExecutionCard(bool envReady, UtaePalette palette) {
    final pct = (_progress * 100).round();
    final err = _taskError;
    final doneId = _completedSongId;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _buildStepNumber(3, palette),
                const SizedBox(width: 10),
                Text(
                  '执行制歌与实时进度监控',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                const Spacer(),
                if (_creating)
                  OutlinedButton.icon(
                    onPressed: _cancelCreation,
                    icon: const Icon(Icons.stop_circle_outlined, size: 18),
                    label: const Text('取消任务'),
                  )
                else
                  FilledButton.icon(
                    onPressed: envReady ? _startCreation : null,
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: const Text('开始制作'),
                  ),
              ],
            ),
            if (_creating || _statusMessage.isNotEmpty || _logs.isNotEmpty) ...[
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
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    minHeight: 8,
                    value: _creating && _progress <= 0 ? null : _progress,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _statusMessage,
                style: TextStyle(fontSize: 13, color: palette.textSecondary),
              ),
            ],
            if (_lyricsDurationMismatchWarning) ...[
              const SizedBox(height: 10),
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
                  '提示：引擎检测到歌词总跨度明显短于音频时长，疑似片段版歌词配全曲音频。如歌词不完整，可重新勾选完整版歌词制作。',
                  style: TextStyle(fontSize: 12.5, color: palette.warningFg),
                ),
              ),
            ],
            if (err != null && err.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: palette.dangerBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: palette.dangerFg.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.error_outline_rounded,
                          size: 16,
                          color: palette.dangerFg,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '错误信息',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: palette.dangerFg,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '复制报错',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          onPressed: () async {
                            await Clipboard.setData(ClipboardData(text: err));
                            if (!mounted) return;
                            _showSnack('已复制报错信息');
                          },
                          icon: Icon(
                            Icons.copy_rounded,
                            size: 16,
                            color: palette.dangerFg,
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: '关闭提示',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          onPressed: () => setState(() => _taskError = null),
                          icon: Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: palette.dangerFg,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 160),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          err,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: palette.dangerFg,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (doneId != null && doneId.isNotEmpty && !_creating) ...[
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: palette.successBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: palette.successFg.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.check_circle_rounded,
                      color: palette.successFg,
                      size: 28,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '歌曲制作完成，已写入离线曲库',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: palette.successFg,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '歌曲 ID：$doneId'
                            '${_titleController.text.trim().isNotEmpty ? ' · ${_titleController.text.trim()}' : ''}',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: palette.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      child: const Text('返回曲库'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: _openCompletedSong,
                      icon: const Icon(Icons.headphones_rounded, size: 18),
                      label: const Text('立即去练唱'),
                    ),
                  ],
                ),
              ),
            ],
            if (_logs.isNotEmpty) ...[
              const SizedBox(height: 12),
              InkWell(
                onTap: () => setState(() => _showLogs = !_showLogs),
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(
                        _showLogs
                            ? Icons.keyboard_arrow_down_rounded
                            : Icons.keyboard_arrow_right_rounded,
                        size: 20,
                        color: palette.textSecondary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '详细日志（${_logs.length} 条）',
                        style: TextStyle(
                          fontSize: 13,
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_showLogs)
                RepaintBoundary(
                  child: Container(
                    width: double.infinity,
                    height: 200,
                    margin: const EdgeInsets.only(top: 6),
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
                            controller: _logScrollController,
                            thumbVisibility: true,
                            child: ListView.builder(
                              controller: _logScrollController,
                              padding: const EdgeInsets.all(10),
                              physics: const ClampingScrollPhysics(),
                              itemCount: _logs.isEmpty ? 1 : _logs.length,
                              itemBuilder: (context, index) {
                                final lineText =
                                    _logs.isEmpty ? '暂无日志' : _logs[index];
                                return Text(
                                  lineText,
                                  softWrap: true,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontFamily: 'Consolas',
                                    fontFamilyFallback: const ['monospace'],
                                    color: _logs.isEmpty
                                        ? palette.textMuted
                                        : palette.textPrimary,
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
          ],
        ),
      ),
    );
  }

  Widget _buildStepNumber(int num, UtaePalette palette) {
    return Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: palette.accentSoft,
        shape: BoxShape.circle,
        border: Border.all(color: palette.accentBorder),
      ),
      child: Text(
        '$num',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: palette.accent,
        ),
      ),
    );
  }

  Widget _buildTag(
    String label, {
    required Color bg,
    required Color fg,
    Color? borderColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: borderColor ?? fg.withValues(alpha: 0.35),
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}
