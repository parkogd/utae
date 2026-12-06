import 'package:flutter/material.dart';

import '../../models/song_data.dart';
import '../theme/utae_theme.dart';

/// 点击任意歌词分词弹出的原词跟读与语境释义卡片。
/// 优先展示并朗读歌词中实际唱出的原词（`token.surface` / `token.reading` / `token.ttsFile`），
/// 即使 `vocab_id` 为 null 也能正常发声、重听与听本句慢读。
class VocabCardSheet extends StatelessWidget {
  final TokenItem token;
  final VocabItem? vocab;
  final String? resolvedTtsPath;
  final VoidCallback? onReplayTts;
  final String? resolvedLineTtsPath;
  final VoidCallback? onPlayLineTts;

  const VocabCardSheet({
    super.key,
    required this.token,
    required this.vocab,
    required this.resolvedTtsPath,
    this.onReplayTts,
    this.resolvedLineTtsPath,
    this.onPlayLineTts,
  });

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final atejiColor =
        isDark ? const Color(0xFFFB7185) : const Color(0xFFE11D48);

    final vocabItem = vocab;
    final hasWordAudio = resolvedTtsPath != null && onReplayTts != null;
    final hasLineAudio = resolvedLineTtsPath != null && onPlayLineTts != null;

    final displayWord = token.surface.trim().isNotEmpty
        ? token.surface.trim()
        : (vocabItem?.lemma.trim() ?? '');
    final displayReading = token.reading.trim().isNotEmpty
        ? token.reading.trim()
        : (vocabItem?.reading.trim() ?? '');
    final showLemmaRef = vocabItem != null &&
        vocabItem.lemma.trim().isNotEmpty &&
        vocabItem.lemma.trim() != displayWord;

    return SafeArea(
      child: SingleChildScrollView(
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
                        ],
                      ),
                      if (displayReading.isNotEmpty ||
                          token.romaji.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          '读音：$displayReading'
                          '${token.romaji.isNotEmpty ? '   (${token.romaji})' : ''}',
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
                      onPressed: onReplayTts,
                      icon: const Icon(Icons.volume_up_rounded, size: 18),
                      label: const Text('重听原词'),
                    ),
                  if (hasLineAudio)
                    OutlinedButton.icon(
                      onPressed: onPlayLineTts,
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
          ],
        ),
      ),
    );
  }
}
