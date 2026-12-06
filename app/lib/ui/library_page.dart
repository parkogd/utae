import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/library_index.dart';
import '../services/engine_runner.dart';
import '../services/storage.dart';
import 'create_song_page.dart';
import 'engine_task_dialog.dart';
import 'practice_page.dart';
import 'settings_page.dart';

enum _DesktopSongAction {
  exportUtae,
  realign,
  upgradeAudio,
  upgradeAnalysis,
}

/// 曲库首页：适配 Windows 宽屏网格与 Android 竖屏列表。
class LibraryPage extends StatefulWidget {
  final StorageService storage;

  const LibraryPage({super.key, required this.storage});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  bool _loading = true;
  bool _importing = false;
  bool _exporting = false;
  String? _errorMessage;
  List<LibraryIndexEntry> _songs = const [];

  bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    _initAndLoad();
  }

  Future<void> _initAndLoad() async {
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final dir = await widget.storage.initDataDir();
      if (dir != null) {
        final list = await widget.storage.loadLibrary();
        if (!mounted) return;
        setState(() {
          _songs = list;
          _loading = false;
        });
      } else {
        if (!mounted) return;
        setState(() {
          _songs = const [];
          _loading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = '读取曲库失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _pickDataDirectory() async {
    final selected = await FilePicker.platform.getDirectoryPath(
      dialogTitle: '选择 Utae_Data 外部数据目录',
    );
    if (selected == null || selected.trim().isEmpty) return;

    await widget.storage.setDataDir(selected);
    await _refreshLibrary();
  }

  Future<void> _refreshLibrary() async {
    if (!widget.storage.hasConfiguredDataDir) {
      setState(() => _songs = const []);
      return;
    }
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final list = await widget.storage.loadLibrary();
      if (!mounted) return;
      setState(() {
        _songs = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = '刷新曲库失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _importUtae() async {
    if (!widget.storage.hasConfiguredDataDir) {
      _showSnack('请先选择 Utae_Data 数据目录后再导入歌曲包');
      return;
    }

    // Android 端部分文件管理器未注册 .utae MIME 类型，使用 FileType.any 更稳妥
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 .utae 歌曲包文件',
      type: Platform.isAndroid ? FileType.any : FileType.custom,
      allowedExtensions: Platform.isAndroid ? null : const ['utae', 'zip'],
    );
    if (result == null || result.files.isEmpty) return;
    final pickedPath = result.files.single.path;
    if (pickedPath == null || pickedPath.isEmpty) {
      _showSnack('无法获取所选文件的本地路径');
      return;
    }

    setState(() => _importing = true);
    try {
      final imported = await widget.storage.importUtaeFile(pickedPath);
      await _refreshLibrary();
      if (!mounted) return;
      _showSnack('已导入：《${imported.meta.title}》');
    } catch (e) {
      if (!mounted) return;
      _showSnack('导入失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _importing = false);
      }
    }
  }

  Future<void> _openSettings() async {
    final prevDir = widget.storage.dataDir;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(storage: widget.storage),
      ),
    );
    if (!mounted) return;
    if (widget.storage.dataDir != prevDir) {
      await _refreshLibrary();
    } else {
      setState(() {});
    }
  }

  Future<void> _openCreateSong() async {
    if (!_isDesktop) return;
    if (!widget.storage.hasConfiguredDataDir) {
      _showSnack('请先选择 Utae_Data 数据目录后再制作新歌');
      return;
    }
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => CreateSongPage(storage: widget.storage),
      ),
    );
    if (!mounted) return;
    await _refreshLibrary();
  }

  static String _sanitizeFileName(String rawName, {required String fallback}) {
    final cleaned = rawName
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final trimmedDots = cleaned.replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
    return trimmedDots.isEmpty ? fallback : trimmedDots;
  }

  Future<EngineRunner?> _prepareDesktopRunner() async {
    if (!_isDesktop) return null;
    final runner = EngineRunner(storage: widget.storage);
    await runner.loadOverrides();
    final status = runner.detectEnvironment();
    if (!mounted) return null;
    if (!status.isReady) {
      _showSnack(
        status.guidanceMessage.isNotEmpty
            ? status.guidanceMessage
            : 'Python 制歌引擎未就绪，请先前往「引擎设置」完成配置',
        isError: true,
      );
      return null;
    }
    return runner;
  }

  Future<void> _handleDesktopSongAction(
    LibraryIndexEntry entry,
    _DesktopSongAction action,
  ) async {
    if (!_isDesktop) return;
    switch (action) {
      case _DesktopSongAction.exportUtae:
        await _exportSongUtae(entry);
      case _DesktopSongAction.realign:
        await _realignSong(entry);
      case _DesktopSongAction.upgradeAudio:
        await _upgradeSongAudio(entry);
      case _DesktopSongAction.upgradeAnalysis:
        await _upgradeSongAnalysis(entry);
    }
  }

  Future<void> _exportSongUtae(LibraryIndexEntry entry) async {
    if (_exporting) return;
    final runner = await _prepareDesktopRunner();
    if (runner == null || !mounted) return;

    final safeBase = _sanitizeFileName(entry.title, fallback: entry.songId);
    final selectedPath = await FilePicker.platform.saveFile(
      dialogTitle: '导出 .utae 分享包',
      fileName: '$safeBase.utae',
      type: FileType.custom,
      allowedExtensions: const ['utae'],
    );
    if (selectedPath == null || selectedPath.trim().isEmpty) return;

    var outPath = selectedPath.trim();
    if (!outPath.toLowerCase().endsWith('.utae')) {
      outPath = '$outPath.utae';
    }

    if (!mounted) return;
    setState(() => _exporting = true);
    try {
      await runner.exportUtae(entry.songId, outPath);
      if (!mounted) return;
      _showSnack('已导出 .utae 分享包：$outPath');
    } catch (e) {
      if (!mounted) return;
      _showSnack('导出失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _exporting = false);
      }
    }
  }

  Future<void> _realignSong(LibraryIndexEntry entry) async {
    final runner = await _prepareDesktopRunner();
    if (runner == null || !mounted) return;

    final result = await EngineTaskDialog.show(
      context,
      title: '重新对轴 · ${entry.title}',
      subtitle: '仅复用已有音轨与解析资产重跑语音对齐（数秒完成，不重下音频也不消耗 LLM 额度）',
      runner: runner,
      streamBuilder: () => runner.realignSongStream(songId: entry.songId),
    );
    if (!mounted) return;
    if (result != null && result.succeeded) {
      await _refreshLibrary();
      if (!mounted) return;
      if (result.notesMayBeStale) {
        _showSnack(
          '已完成重新对轴！若您此前对该曲设置过手动偏移或单句覆写，请进入练唱页点击「重置对齐」以体验新版自动对轴效果。',
        );
      } else {
        _showSnack('《${entry.title}》已完成重新对轴');
      }
    }
  }

  Future<void> _upgradeSongAudio(LibraryIndexEntry entry) async {
    final runner = await _prepareDesktopRunner();
    if (runner == null || !mounted) return;

    final result = await EngineTaskDialog.show(
      context,
      title: '升级为双轨人声分离',
      subtitle: '歌曲：《${entry.title}》（${entry.songId}）· 保留原翻译、词典与个人笔记',
      runner: runner,
      streamBuilder: () => runner.upgradeAudioStream(entry.songId),
    );
    if (!mounted) return;
    if (result != null && result.succeeded) {
      await _refreshLibrary();
      if (!mounted) return;
      _showSnack('《${entry.title}》已无损升级为双轨混音');
    }
  }

  Future<void> _upgradeSongAnalysis(LibraryIndexEntry entry) async {
    final runner = await _prepareDesktopRunner();
    if (runner == null || !mounted) return;

    final result = await EngineTaskDialog.show(
      context,
      title: '无损重新解析歌词',
      subtitle: '歌曲：《${entry.title}》（${entry.songId}）· 复用现有音轨与时间轴，绝不触碰个人笔记',
      runner: runner,
      streamBuilder: () => runner.upgradeAnalysisStream(entry.songId),
    );
    if (!mounted) return;
    if (result != null && result.succeeded) {
      await _refreshLibrary();
      if (!mounted) return;
      _showSnack('《${entry.title}》歌词解析已无损更新');
    }
  }

  Future<void> _openSong(LibraryIndexEntry entry) async {
    try {
      final bundle = await widget.storage.loadSongBundle(entry.songId);
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PracticePage(
            storage: widget.storage,
            initialBundle: bundle,
          ),
        ),
      );
      if (mounted) {
        await _refreshLibrary();
      }
    } catch (e) {
      if (!mounted) return;
      _showSnack('打开歌曲失败：$e', isError: true);
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError ? Colors.red.shade800 : null,
      ),
    );
  }

  static String _formatDuration(int durationMs) {
    final totalSec = (durationMs / 1000).round();
    final min = totalSec ~/ 60;
    final sec = totalSec % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final hasDir = widget.storage.hasConfiguredDataDir;
    final isDesktop = _isDesktop;

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const Icon(Icons.music_note_rounded, size: 22),
            const SizedBox(width: 8),
            const Text(
              'Utae 练唱曲库',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            if (hasDir && isDesktop) ...[
              const SizedBox(width: 12),
              Flexible(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    widget.storage.dataDir ?? '',
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Colors.white70,
                        ),
                  ),
                ),
              ),
            ],
          ],
        ),
        actions: [
          if (isDesktop && hasDir)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: FilledButton.tonalIcon(
                onPressed: _openCreateSong,
                icon: const Icon(Icons.add_circle_outline_rounded, size: 18),
                label: const Text('制作新歌'),
              ),
            ),
          if (_importing || _exporting)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            TextButton.icon(
              onPressed: _importUtae,
              icon: const Icon(Icons.file_open_rounded, size: 18),
              label: const Text('导入 .utae'),
            ),
          if (isDesktop)
            IconButton(
              tooltip: '切换 Utae_Data 目录',
              onPressed: _pickDataDirectory,
              icon: const Icon(Icons.folder_open_rounded),
            ),
          if (isDesktop)
            IconButton(
              tooltip: '引擎设置与体检中心',
              onPressed: _openSettings,
              icon: const Icon(Icons.settings_rounded),
            ),
          IconButton(
            tooltip: '刷新曲库',
            onPressed: _refreshLibrary,
            icon: const Icon(Icons.refresh_rounded),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: _buildBody(hasDir),
    );
  }

  Widget _buildBody(bool hasDir) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (!hasDir) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.folder_special_rounded,
                    size: 56,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    '欢迎使用 Utae（歌え）',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '请选择您的外部 Utae_Data 数据目录（包含 songs/ 与 user_data/）。\n'
                    '曲库与个人笔记均独立外置存储，不会写死在 C 盘或安装目录。',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white70, height: 1.5),
                  ),
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    onPressed: _pickDataDirectory,
                    icon: const Icon(Icons.folder_open_rounded),
                    label: const Text('选择 Utae_Data 目录'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (_errorMessage != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded,
                size: 48, color: Colors.redAccent),
            const SizedBox(height: 12),
            Text(_errorMessage!),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _refreshLibrary,
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }

    if (_songs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.library_music_outlined,
                size: 56,
                color: Colors.white.withValues(alpha: 0.35),
              ),
              const SizedBox(height: 14),
              const Text(
                '当前曲库为空',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              const Text(
                '点击右上角「导入 .utae」添加离线歌曲包，或在电脑端选择已制歌的 Utae_Data 目录。',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white60),
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  if (_isDesktop)
                    FilledButton.icon(
                      onPressed: _openCreateSong,
                      icon: const Icon(Icons.add_circle_outline_rounded),
                      label: const Text('制作新歌'),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: _importUtae,
                    icon: const Icon(Icons.file_open_rounded),
                    label: const Text('导入 .utae 歌曲包'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (width >= 720) {
          final crossAxisCount = width >= 1200 ? 3 : 2;
          return GridView.builder(
            padding: const EdgeInsets.all(20),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: crossAxisCount,
              mainAxisSpacing: 14,
              crossAxisSpacing: 14,
              mainAxisExtent: 126,
            ),
            itemCount: _songs.length,
            itemBuilder: (_, idx) => _buildSongCard(_songs[idx]),
          );
        }

        return ListView.separated(
          padding: const EdgeInsets.all(14),
          itemCount: _songs.length,
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (_, idx) => _buildSongCard(_songs[idx]),
        );
      },
    );
  }

  Widget _buildSongCard(LibraryIndexEntry entry) {
    final coverPath = widget.storage.coverPathFor(
      entry.songId,
      coverFile: entry.coverFile,
    );
    final coverFile = File(coverPath);
    final hasCover = coverFile.existsSync();

    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _openSong(entry),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 92,
                  height: 92,
                  child: hasCover
                      ? Image.file(coverFile, fit: BoxFit.cover)
                      : Container(
                          color: Colors.white.withValues(alpha: 0.06),
                          child: const Icon(
                            Icons.music_note_rounded,
                            size: 36,
                            color: Colors.white38,
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${entry.artist}  ·  ${_formatDuration(entry.durationMs)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        color: Colors.white70,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        _buildBadge(
                          label: entry.isDualTrack ? '双轨混音' : '单轨体验',
                          color: entry.isDualTrack
                              ? const Color(0xFF4F46E5)
                              : const Color(0xFF475569),
                        ),
                        _buildAlignmentBadge(entry.alignmentQuality),
                      ],
                    ),
                  ],
                ),
              ),
              if (_isDesktop)
                PopupMenuButton<_DesktopSongAction>(
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert_rounded, color: Colors.white60),
                  onSelected: (action) => _handleDesktopSongAction(entry, action),
                  itemBuilder: (_) => [
                    const PopupMenuItem<_DesktopSongAction>(
                      value: _DesktopSongAction.exportUtae,
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.ios_share_rounded, size: 20),
                        title: Text('导出 .utae 分享包'),
                      ),
                    ),
                    const PopupMenuItem<_DesktopSongAction>(
                      value: _DesktopSongAction.realign,
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.sync_alt_rounded, size: 20),
                        title: Text('重新对轴'),
                      ),
                    ),
                    if (!entry.isDualTrack)
                      const PopupMenuItem<_DesktopSongAction>(
                        value: _DesktopSongAction.upgradeAudio,
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            Icons.graphic_eq_rounded,
                            size: 20,
                            color: Color(0xFF818CF8),
                          ),
                          title: Text('升级为双轨人声分离'),
                        ),
                      ),
                    const PopupMenuItem<_DesktopSongAction>(
                      value: _DesktopSongAction.upgradeAnalysis,
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.auto_awesome_rounded, size: 20),
                        title: Text('无损重新解析歌词'),
                      ),
                    ),
                  ],
                )
              else
                const Icon(Icons.chevron_right_rounded, color: Colors.white38),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAlignmentBadge(String quality) {
    switch (quality) {
      case 'unaligned_estimate':
        return _buildBadge(
          label: '估算时间轴',
          color: const Color(0xFFD97706),
        );
      case 'synced_lyrics':
        return _buildBadge(
          label: '歌词时间轴',
          color: const Color(0xFF0284C7),
        );
      default:
        return _buildBadge(
          label: '精准对轴',
          color: const Color(0xFF059669),
        );
    }
  }

  Widget _buildBadge({required String label, required Color color}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.22),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.55)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color.withValues(alpha: 0.95),
        ),
      ),
    );
  }
}
