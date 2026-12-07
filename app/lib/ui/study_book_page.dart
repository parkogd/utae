import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;

import '../models/library_index.dart';
import '../models/song_data.dart';
import '../models/vocab_book.dart';
import '../services/storage.dart';
import 'practice_page.dart';
import 'theme/utae_theme.dart';

class _StarredLineItem {
  final String songId;
  final String songTitle;
  final String artist;
  final int lineIndex;
  final LineItem line;
  final String memo;
  final LoadedSongBundle bundle;

  const _StarredLineItem({
    required this.songId,
    required this.songTitle,
    required this.artist,
    required this.lineIndex,
    required this.line,
    required this.memo,
    required this.bundle,
  });
}

/// 跨歌曲学习本页（双端通用）：
/// - Tab 1「难句错题本」：汇总全部歌曲的标星难句与个人练唱备注，一键跳回原曲定位精练；
/// - Tab 2「生词本」：汇总跨歌曲收藏生词，支持搜索过滤、按需离线发音、跳回原曲与软删除移出。
class StudyBookPage extends StatefulWidget {
  const StudyBookPage({
    super.key,
    required this.storage,
    this.onPlayTtsOverride,
  });

  final StorageService storage;
  final Future<void> Function(String absPath)? onPlayTtsOverride;

  @override
  State<StudyBookPage> createState() => _StudyBookPageState();
}

class _StudyBookPageState extends State<StudyBookPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  bool _loading = true;
  String? _errorMessage;

  List<_StarredLineItem> _starredLines = const [];
  VocabBook _vocabBook = VocabBook.empty();

  /// 按需懒初始化的轻量单轨 TTS 播放器（绝不在 initState 中创建）。
  Player? _ttsPlayer;

  @override
  void initState() {
    super.initState();
    unawaited(_loadAll());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    final player = _ttsPlayer;
    if (player != null) {
      unawaited(player.dispose());
    }
    super.dispose();
  }

  Future<void> _loadAll() async {
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final library = await widget.storage.loadLibrary();
      final allNotes = await widget.storage.loadAllUserNotes();
      final vocabBook = await widget.storage.loadVocabBook();

      final metaById = <String, LibraryIndexEntry>{
        for (final entry in library) entry.songId: entry,
      };

      final starredItems = <_StarredLineItem>[];
      for (final entry in allNotes.entries) {
        final songId = entry.key;
        final notes = entry.value;
        if (notes.starredLines.isEmpty) continue;

        LoadedSongBundle bundle;
        try {
          bundle = await widget.storage.loadSongBundle(songId);
        } catch (_) {
          // 跳过已删除或损坏的歌曲包
          continue;
        }

        final indexMeta = metaById[songId];
        final songTitle = (indexMeta != null && indexMeta.title.isNotEmpty)
            ? indexMeta.title
            : bundle.songData.meta.title;
        final artist = (indexMeta != null && indexMeta.artist.isNotEmpty)
            ? indexMeta.artist
            : bundle.songData.meta.artist;

        final lineIndexById = <String, int>{};
        for (var i = 0; i < bundle.songData.lines.length; i++) {
          lineIndexById[bundle.songData.lines[i].id] = i;
        }

        for (final lineId in notes.starredLines) {
          final idx = lineIndexById[lineId];
          if (idx == null) continue;
          final line = bundle.songData.lines[idx];
          final memo = notes.lineMemos[lineId]?.trim() ?? '';
          starredItems.add(
            _StarredLineItem(
              songId: songId,
              songTitle: songTitle,
              artist: artist,
              lineIndex: idx,
              line: line,
              memo: memo,
              bundle: bundle,
            ),
          );
        }
      }

      if (!mounted) return;
      setState(() {
        _starredLines = starredItems;
        _vocabBook = vocabBook;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = '读取学习本失败：$e';
        _loading = false;
      });
    }
  }

  String? _resolveVocabTtsPath(VocabBookEntry entry) {
    final rel = entry.ttsFile.trim();
    if (rel.isEmpty) return null;
    final normalizedRel = rel.replaceAll('\\', '/');
    if (normalizedRel.startsWith('/') || normalizedRel.contains('..')) {
      return null;
    }
    try {
      final songDir = widget.storage.songDirPath(entry.songId);
      final candidate = p.normalize(p.join(songDir, normalizedRel));
      if (!p.isWithin(p.normalize(songDir), candidate)) {
        return null;
      }
      if (widget.onPlayTtsOverride != null) {
        return candidate;
      }
      final file = File(candidate);
      if (file.existsSync() && file.lengthSync() > 0) {
        return candidate;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  Future<void> _playTts(String absPath) async {
    final override = widget.onPlayTtsOverride;
    if (override != null) {
      await override(absPath);
      return;
    }
    try {
      final player = _ttsPlayer ??= Player();
      await player.open(Media(absPath), play: true);
    } catch (e) {
      if (!mounted) return;
      _showSnack('发音播放失败：$e', isError: true);
    }
  }

  Future<void> _unstarLine(_StarredLineItem item) async {
    try {
      final latest = await widget.storage.loadUserNotes(item.songId);
      final nextStarred = latest.starredLines
          .where((id) => id != item.line.id)
          .toList(growable: false);
      await widget.storage.saveUserNotes(
        latest.copyWith(starredLines: List.unmodifiable(nextStarred)),
      );
      if (!mounted) return;
      setState(() {
        _starredLines = _starredLines
            .where(
              (x) => !(x.songId == item.songId && x.line.id == item.line.id),
            )
            .toList(growable: false);
      });
      _showSnack('已取消标星');
    } catch (e) {
      if (!mounted) return;
      _showSnack('取消标星失败：$e', isError: true);
    }
  }

  Future<void> _removeVocabEntry(VocabBookEntry entry) async {
    try {
      final updated = _vocabBook.softDelete(entry.id);
      await widget.storage.saveVocabBook(updated);
      if (!mounted) return;
      setState(() => _vocabBook = updated);
      _showSnack('已从生词本移出「${entry.surface}」');
    } catch (e) {
      if (!mounted) return;
      _showSnack('移出生词失败：$e', isError: true);
    }
  }

  Future<void> _jumpToPractice({
    required LoadedSongBundle bundle,
    int? lineIndex,
  }) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PracticePage(
          storage: widget.storage,
          initialBundle: bundle,
          initialLineIndex: lineIndex,
        ),
      ),
    );
    if (mounted) {
      await _loadAll();
    }
  }

  Future<void> _jumpToVocabSong(VocabBookEntry entry) async {
    try {
      final bundle = await widget.storage.loadSongBundle(entry.songId);
      if (!mounted) return;
      int? lineIdx;
      if (entry.lineId.isNotEmpty) {
        final found = bundle.songData.lines
            .indexWhere((line) => line.id == entry.lineId);
        if (found >= 0) {
          lineIdx = found;
        }
      }
      await _jumpToPractice(bundle: bundle, lineIndex: lineIdx);
    } catch (e) {
      if (!mounted) return;
      _showSnack('无法打开原曲：$e', isError: true);
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    final palette = UtaePalette.of(context);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            msg,
            style: isError ? TextStyle(color: palette.dangerFg) : null,
          ),
          backgroundColor: isError ? palette.dangerBg : null,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  List<_StarredLineItem> get _filteredStarredLines {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _starredLines;
    return _starredLines.where((item) {
      return item.songTitle.toLowerCase().contains(q) ||
          item.artist.toLowerCase().contains(q) ||
          item.line.original.toLowerCase().contains(q) ||
          item.line.translationNatural.toLowerCase().contains(q) ||
          item.memo.toLowerCase().contains(q);
    }).toList(growable: false);
  }

  List<VocabBookEntry> get _filteredVocabEntries {
    final active = _vocabBook.activeEntries;
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return active;
    return active.where((entry) {
      return entry.surface.toLowerCase().contains(q) ||
          entry.lemma.toLowerCase().contains(q) ||
          entry.reading.toLowerCase().contains(q) ||
          entry.romaji.toLowerCase().contains(q) ||
          entry.meaningInContext.toLowerCase().contains(q) ||
          entry.songTitle.toLowerCase().contains(q) ||
          entry.lineOriginal.toLowerCase().contains(q);
    }).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    final starredCount = _starredLines.length;
    final vocabCount = _vocabBook.activeEntries.length;

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        backgroundColor: palette.canvasBg,
        appBar: AppBar(
          backgroundColor: palette.surfaceCard,
          surfaceTintColor: Colors.transparent,
          title: Text(
            '学习本',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
          actions: [
            IconButton(
              tooltip: '刷新学习本',
              onPressed: _loadAll,
              icon: const Icon(Icons.refresh_rounded, size: 20),
            ),
          ],
          bottom: TabBar(
            labelColor: palette.accent,
            unselectedLabelColor: palette.textSecondary,
            indicatorColor: palette.accent,
            tabs: [
              Tab(text: '难句错题本 ($starredCount)'),
              Tab(text: '生词本 ($vocabCount)'),
            ],
          ),
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 780),
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (v) => setState(() => _query = v),
                    style: TextStyle(fontSize: 14, color: palette.textPrimary),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '搜索歌名、歌词、生词、读音或释义…',
                      hintStyle: TextStyle(
                        fontSize: 13.5,
                        color: palette.textMuted,
                      ),
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        size: 20,
                        color: palette.textSecondary,
                      ),
                      suffixIcon: _query.isNotEmpty
                          ? IconButton(
                              tooltip: '清空搜索',
                              icon: Icon(
                                Icons.close_rounded,
                                size: 18,
                                color: palette.textSecondary,
                              ),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                              },
                            )
                          : null,
                      filled: true,
                      fillColor: palette.surfaceCard,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(color: palette.borderSubtle),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(color: palette.borderSubtle),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: _loading
                  ? const Center(
                      child: RepaintBoundary(
                        child: CircularProgressIndicator(),
                      ),
                    )
                  : _errorMessage != null
                      ? _buildErrorView(palette)
                      : TabBarView(
                          children: [
                            _buildStarredLinesTab(palette),
                            _buildVocabBookTab(palette),
                          ],
                        ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorView(UtaePalette palette) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.error_outline_rounded,
              size: 40,
              color: palette.dangerFg,
            ),
            const SizedBox(height: 12),
            Text(
              _errorMessage ?? '加载失败',
              textAlign: TextAlign.center,
              style: TextStyle(color: palette.textPrimary),
            ),
            const SizedBox(height: 14),
            FilledButton.tonalIcon(
              onPressed: _loadAll,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStarredLinesTab(UtaePalette palette) {
    final items = _filteredStarredLines;
    if (items.isEmpty) {
      return _buildEmptyState(
        palette: palette,
        icon: Icons.star_outline_rounded,
        title: _query.trim().isEmpty ? '还没有收藏难句' : '没有匹配的难句记录',
        subtitle: _query.trim().isEmpty
            ? '在练唱页点击当前句的「标星难句」或在单句精读中点亮星标，就会自动汇总到这里。'
            : '请尝试更换关键词或清空搜索条件。',
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780),
            child: Card(
              margin: const EdgeInsets.only(bottom: 12),
              color: palette.surfaceCard,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: palette.borderSubtle),
              ),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: palette.accentSoft,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: palette.accentBorder.withValues(alpha: 0.7),
                            ),
                          ),
                          child: Text(
                            item.songTitle,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: palette.accent,
                            ),
                          ),
                        ),
                        if (item.artist.isNotEmpty)
                          Text(
                            item.artist,
                            style: TextStyle(
                              fontSize: 12,
                              color: palette.textSecondary,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      item.line.original,
                      style: TextStyle(
                        fontFamily: 'NotoSansJP',
                        fontFamilyFallback: kUtaeFontFallback,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                        height: 1.45,
                        color: palette.textPrimary,
                      ),
                    ),
                    if (item.line.translationNatural.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        item.line.translationNatural,
                        style: TextStyle(
                          fontSize: 14,
                          height: 1.45,
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                    if (item.memo.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: palette.surfaceSubtle,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: palette.borderSubtle),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.edit_note_rounded,
                              size: 16,
                              color: palette.accent,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                item.memo,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.4,
                                  color: palette.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () => _jumpToPractice(
                            bundle: item.bundle,
                            lineIndex: item.lineIndex,
                          ),
                          icon: const Icon(Icons.play_arrow_rounded, size: 18),
                          label: const Text('去练这句'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => _unstarLine(item),
                          icon: Icon(
                            Icons.star_rounded,
                            size: 17,
                            color: palette.warningFg,
                          ),
                          label: const Text('取消标星'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildVocabBookTab(UtaePalette palette) {
    final entries = _filteredVocabEntries;
    if (entries.isEmpty) {
      return _buildEmptyState(
        palette: palette,
        icon: Icons.bookmark_border_rounded,
        title: _query.trim().isEmpty ? '生词本还是空的' : '没有匹配的生词',
        subtitle: _query.trim().isEmpty
            ? '在练唱页点击任意日语分词，点「加入生词本」即可跨歌曲复习与离线听发音。'
            : '请尝试更换关键词或清空搜索条件。',
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        final ttsPath = _resolveVocabTtsPath(entry);
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780),
            child: Card(
              margin: const EdgeInsets.only(bottom: 12),
              color: palette.surfaceCard,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: palette.borderSubtle),
              ),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          entry.surface,
                          style: TextStyle(
                            fontFamily: 'NotoSansJP',
                            fontFamilyFallback: kUtaeFontFallback,
                            fontSize: 21,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                        if (entry.reading.isNotEmpty)
                          Text(
                            entry.reading,
                            style: TextStyle(
                              fontFamily: 'NotoSansJP',
                              fontFamilyFallback: kUtaeFontFallback,
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: palette.rubyText,
                            ),
                          ),
                        if (entry.romaji.isNotEmpty)
                          Text(
                            '(${entry.romaji})',
                            style: TextStyle(
                              fontSize: 13,
                              color: palette.textSecondary,
                            ),
                          ),
                        if (entry.pos.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: palette.accentSoft,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color:
                                    palette.accentBorder.withValues(alpha: 0.6),
                              ),
                            ),
                            child: Text(
                              entry.pos,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: palette.accent,
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (entry.meaningInContext.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        entry.meaningInContext,
                        style: TextStyle(
                          fontSize: 14.5,
                          height: 1.5,
                          color: palette.textPrimary,
                        ),
                      ),
                    ],
                    if (entry.songTitle.isNotEmpty ||
                        entry.lineOriginal.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: palette.surfaceSubtle,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: palette.borderSubtle),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (entry.songTitle.isNotEmpty)
                              Text(
                                '出自《${entry.songTitle}》',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: palette.accent,
                                ),
                              ),
                            if (entry.lineOriginal.isNotEmpty) ...[
                              if (entry.songTitle.isNotEmpty)
                                const SizedBox(height: 3),
                              Text(
                                entry.lineOriginal,
                                style: TextStyle(
                                  fontFamily: 'NotoSansJP',
                                  fontFamilyFallback: kUtaeFontFallback,
                                  fontSize: 13,
                                  height: 1.4,
                                  color: palette.textSecondary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        if (ttsPath != null)
                          FilledButton.tonalIcon(
                            onPressed: () => _playTts(ttsPath),
                            icon: const Icon(Icons.volume_up_rounded, size: 17),
                            label: const Text('发音'),
                          ),
                        OutlinedButton.icon(
                          onPressed: () => _jumpToVocabSong(entry),
                          icon: const Icon(Icons.music_note_rounded, size: 17),
                          label: const Text('去原曲'),
                        ),
                        TextButton.icon(
                          onPressed: () => _removeVocabEntry(entry),
                          icon: Icon(
                            Icons.delete_outline_rounded,
                            size: 17,
                            color: palette.textSecondary,
                          ),
                          label: Text(
                            '移出',
                            style: TextStyle(color: palette.textSecondary),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildEmptyState({
    required UtaePalette palette,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 46, color: palette.textMuted),
              const SizedBox(height: 12),
              Text(
                title,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.5,
                  color: palette.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
