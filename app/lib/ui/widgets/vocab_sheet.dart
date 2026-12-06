import 'package:flutter/material.dart';

import '../../models/song_data.dart';
import '../../models/user_notes.dart';
import '../theme/utae_theme.dart';

/// 点击任意歌词分词弹出的原词跟读、语境释义与练唱批注卡片。
/// 优先展示并朗读歌词中实际唱出的原词（`token.surface` / `token.reading` / `token.ttsFile`），
/// 即使 `vocab_id` 为 null 也能正常发声、重听与听本句慢读。
class VocabCardSheet extends StatefulWidget {
  final TokenItem token;
  final VocabItem? vocab;
  final String? resolvedTtsPath;
  final VoidCallback? onReplayTts;
  final String? resolvedLineTtsPath;
  final VoidCallback? onPlayLineTts;

  /// M4.1 练唱批注扩展参数（全部可选，100% 向后兼容）。
  final bool isInVocabBook;
  final VoidCallback? onToggleVocabBook;
  final bool hasBreathMarkAfter;
  final VoidCallback? onToggleBreathMark;
  final ReadingOverride? existingReadingOverride;
  final void Function(String customReading, String customRomaji)?
      onSaveReadingOverride;
  final VoidCallback? onClearReadingOverride;

  const VocabCardSheet({
    super.key,
    required this.token,
    required this.vocab,
    required this.resolvedTtsPath,
    this.onReplayTts,
    this.resolvedLineTtsPath,
    this.onPlayLineTts,
    this.isInVocabBook = false,
    this.onToggleVocabBook,
    this.hasBreathMarkAfter = false,
    this.onToggleBreathMark,
    this.existingReadingOverride,
    this.onSaveReadingOverride,
    this.onClearReadingOverride,
  });

  @override
  State<VocabCardSheet> createState() => _VocabCardSheetState();
}

class _VocabCardSheetState extends State<VocabCardSheet> {
  late bool _isInVocabBook;
  late bool _hasBreathMarkAfter;
  ReadingOverride? _readingOverride;
  bool _showReadingEditor = false;
  late final TextEditingController _readingCtrl;
  late final TextEditingController _romajiCtrl;

  @override
  void initState() {
    super.initState();
    _isInVocabBook = widget.isInVocabBook;
    _hasBreathMarkAfter = widget.hasBreathMarkAfter;
    _readingOverride = widget.existingReadingOverride;
    _readingCtrl = TextEditingController(
      text: _readingOverride?.customReading ?? '',
    );
    _romajiCtrl = TextEditingController(
      text: _readingOverride?.customRomaji ?? '',
    );
  }

  @override
  void dispose() {
    _readingCtrl.dispose();
    _romajiCtrl.dispose();
    super.dispose();
  }

  void _handleSaveReading() {
    final onSave = widget.onSaveReadingOverride;
    if (onSave == null) return;
    final customReading = _readingCtrl.text.trim();
    final customRomaji = _romajiCtrl.text.trim();
    if (customReading.isEmpty && customRomaji.isEmpty) {
      final onClear = widget.onClearReadingOverride;
      if (onClear != null) {
        setState(() {
          _readingOverride = null;
          _showReadingEditor = false;
        });
        onClear();
      }
      return;
    }
    setState(() {
      _readingOverride = ReadingOverride(
        lineId: _readingOverride?.lineId ?? '',
        tokenIndex: _readingOverride?.tokenIndex ?? 0,
        customReading: customReading,
        customRomaji: customRomaji,
      );
      _showReadingEditor = false;
    });
    onSave(customReading, customRomaji);
  }

  void _handleClearReading() {
    final onClear = widget.onClearReadingOverride;
    if (onClear == null) return;
    setState(() {
      _readingOverride = null;
      _readingCtrl.clear();
      _romajiCtrl.clear();
      _showReadingEditor = false;
    });
    onClear();
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final atejiColor =
        isDark ? const Color(0xFFFB7185) : const Color(0xFFE11D48);

    final token = widget.token;
    final vocabItem = widget.vocab;
    final hasWordAudio =
        widget.resolvedTtsPath != null && widget.onReplayTts != null;
    final hasLineAudio =
        widget.resolvedLineTtsPath != null && widget.onPlayLineTts != null;

    final displayWord = token.surface.trim().isNotEmpty
        ? token.surface.trim()
        : (vocabItem?.lemma.trim() ?? '');
    final baseReading = token.reading.trim().isNotEmpty
        ? token.reading.trim()
        : (vocabItem?.reading.trim() ?? '');
    final override = _readingOverride;
    final displayReading =
        (override != null && override.customReading.trim().isNotEmpty)
            ? override.customReading.trim()
            : baseReading;
    final displayRomaji =
        (override != null && override.customRomaji.trim().isNotEmpty)
            ? override.customRomaji.trim()
            : token.romaji.trim();
    final hasCustomReading = override != null &&
        (override.customReading.trim().isNotEmpty ||
            override.customRomaji.trim().isNotEmpty);
    final showLemmaRef = vocabItem != null &&
        vocabItem.lemma.trim().isNotEmpty &&
        vocabItem.lemma.trim() != displayWord;

    final onToggleVocabBook = widget.onToggleVocabBook;
    final onToggleBreathMark = widget.onToggleBreathMark;
    final onSaveReadingOverride = widget.onSaveReadingOverride;
    final onClearReadingOverride = widget.onClearReadingOverride;
    final hasAnnotations = onToggleVocabBook != null ||
        onToggleBreathMark != null ||
        onSaveReadingOverride != null;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 14, 20, 22 + bottomInset),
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
                  color: palette.borderSubtle,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            displayWord,
                            style: TextStyle(
                              fontFamily: 'NotoSansJP',
                              fontFamilyFallback: kUtaeFontFallback,
                              fontSize: 26,
                              fontWeight: FontWeight.w700,
                              color: palette.textPrimary,
                            ),
                          ),
                          if (vocabItem != null && vocabItem.pos.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: palette.accentSoft,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: palette.accentBorder
                                      .withValues(alpha: 0.6),
                                ),
                              ),
                              child: Text(
                                vocabItem.pos,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: palette.accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          if (token.isAteji)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: atejiColor.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '特殊唱音',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: atejiColor,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          if (hasCustomReading)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: palette.accentSoft,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: palette.accentBorder,
                                ),
                              ),
                              child: Text(
                                '已改唱音',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: palette.accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (displayReading.isNotEmpty ||
                          displayRomaji.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          '读音：$displayReading'
                          '${displayRomaji.isNotEmpty ? '   ($displayRomaji)' : ''}',
                          style: TextStyle(
                            fontSize: 15,
                            color: palette.rubyText,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                      if (vocabItem != null && showLemmaRef) ...[
                        const SizedBox(height: 4),
                        Text(
                          '词典原形：${vocabItem.lemma}'
                          '${vocabItem.reading.isNotEmpty && vocabItem.reading != displayReading ? ' [${vocabItem.reading}]' : ''}',
                          style: TextStyle(
                            fontSize: 13,
                            color: palette.textSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (hasWordAudio || hasLineAudio) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (hasWordAudio)
                    FilledButton.tonalIcon(
                      onPressed: widget.onReplayTts,
                      icon: const Icon(Icons.volume_up_rounded, size: 18),
                      label: const Text('重听原词'),
                    ),
                  if (hasLineAudio)
                    OutlinedButton.icon(
                      onPressed: widget.onPlayLineTts,
                      icon: const Icon(
                        Icons.record_voice_over_rounded,
                        size: 18,
                      ),
                      label: const Text('听本句慢读'),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            Divider(height: 1, color: palette.borderSubtle),
            const SizedBox(height: 14),
            if (vocabItem != null && vocabItem.meaningInContext.isNotEmpty) ...[
              Text(
                '本句语境释义',
                style: TextStyle(
                  fontSize: 12,
                  color: palette.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                vocabItem.meaningInContext,
                style: TextStyle(
                  fontSize: 15,
                  height: 1.55,
                  color: palette.textPrimary,
                ),
              ),
            ] else
              Text(
                '该分词为助词或无独立词典条目，可直接点击上方发音按钮跟读原词或慢听本句。',
                style: TextStyle(
                  fontSize: 14,
                  height: 1.5,
                  color: palette.textSecondary,
                ),
              ),
            if (token.rhythmTags.isNotEmpty) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: token.rhythmTags.map((tag) {
                  final (label, color) = switch (tag) {
                    'sokuon' => (
                        '含促音（っ 停顿半拍）',
                        palette.warningFg,
                      ),
                    'chouon' => (
                        '含长音（ー 延长一拍）',
                        palette.accent,
                      ),
                    'hatsuon' => (
                        '含拨音（ん 鼻音收尾）',
                        isDark
                            ? const Color(0xFFC084FC)
                            : const Color(0xFF7C3AED),
                      ),
                    _ => (tag, palette.textSecondary),
                  };
                  return Chip(
                    label: Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        color: color,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    backgroundColor: color.withValues(alpha: 0.12),
                    side: BorderSide(color: color.withValues(alpha: 0.35)),
                    visualDensity: VisualDensity.compact,
                  );
                }).toList(),
              ),
            ],
            if (hasAnnotations) ...[
              const SizedBox(height: 16),
              Divider(height: 1, color: palette.borderSubtle),
              const SizedBox(height: 12),
              Text(
                '练唱批注',
                style: TextStyle(
                  fontSize: 12,
                  color: palette.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (onToggleVocabBook != null)
                    _annotationCapsule(
                      palette: palette,
                      icon: _isInVocabBook
                          ? Icons.bookmark_rounded
                          : Icons.bookmark_add_outlined,
                      label: _isInVocabBook ? '已收藏生词' : '加入生词本',
                      active: _isInVocabBook,
                      onTap: () {
                        setState(() => _isInVocabBook = !_isInVocabBook);
                        onToggleVocabBook();
                      },
                    ),
                  if (onToggleBreathMark != null)
                    _annotationCapsule(
                      palette: palette,
                      icon: Icons.air_rounded,
                      label: _hasBreathMarkAfter ? '已标换气 V' : '词后换气 V',
                      active: _hasBreathMarkAfter,
                      onTap: () {
                        setState(
                          () => _hasBreathMarkAfter = !_hasBreathMarkAfter,
                        );
                        onToggleBreathMark();
                      },
                    ),
                  if (onSaveReadingOverride != null)
                    _annotationCapsule(
                      palette: palette,
                      icon: Icons.edit_note_rounded,
                      label: '修改唱音',
                      active: _showReadingEditor || hasCustomReading,
                      onTap: () {
                        setState(
                          () => _showReadingEditor = !_showReadingEditor,
                        );
                      },
                    ),
                ],
              ),
              if (_showReadingEditor && onSaveReadingOverride != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: palette.surfaceSubtle,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: palette.borderSubtle),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _readingCtrl,
                        style: TextStyle(
                          fontSize: 14,
                          color: palette.textPrimary,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: '自定义假名读音（如 ほし）',
                          labelStyle: TextStyle(
                            fontSize: 12.5,
                            color: palette.textSecondary,
                          ),
                          filled: true,
                          fillColor: palette.surfaceCard,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: palette.borderSubtle),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: palette.borderSubtle),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: _romajiCtrl,
                        style: TextStyle(
                          fontSize: 14,
                          color: palette.textPrimary,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: '自定义罗马音（可选）',
                          labelStyle: TextStyle(
                            fontSize: 12.5,
                            color: palette.textSecondary,
                          ),
                          filled: true,
                          fillColor: palette.surfaceCard,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: palette.borderSubtle),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: palette.borderSubtle),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: _handleSaveReading,
                            icon: const Icon(Icons.check_rounded, size: 16),
                            label: const Text('保存唱音'),
                          ),
                          if (hasCustomReading &&
                              onClearReadingOverride != null)
                            OutlinedButton.icon(
                              onPressed: _handleClearReading,
                              icon: const Icon(
                                Icons.restore_rounded,
                                size: 16,
                              ),
                              label: const Text('恢复原读音'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _annotationCapsule({
    required UtaePalette palette,
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
        decoration: BoxDecoration(
          color: active ? palette.accentSoft : palette.surfaceSubtle,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: active ? palette.accentBorder : palette.borderSubtle,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: active ? palette.accent : palette.textSecondary,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                color: active ? palette.accent : palette.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
