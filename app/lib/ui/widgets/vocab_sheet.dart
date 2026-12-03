import 'package:flutter/material.dart';

import '../../models/song_data.dart';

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
    final colorScheme = Theme.of(context).colorScheme;
    final hasWordAudio = resolvedTtsPath != null && onReplayTts != null;
    final hasLineAudio = resolvedLineTtsPath != null && onPlayLineTts != null;

    final displayWord = token.surface.trim().isNotEmpty
        ? token.surface.trim()
        : (vocab?.lemma.trim() ?? '');
    final displayReading = token.reading.trim().isNotEmpty
        ? token.reading.trim()
        : (vocab?.reading.trim() ?? '');
    final showLemmaRef = vocab != null &&
        vocab!.lemma.trim().isNotEmpty &&
        vocab!.lemma.trim() != displayWord;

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
                  color: Colors.white24,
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
                            style: const TextStyle(
                              fontSize: 26,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (vocab != null && vocab!.pos.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color:
                                    colorScheme.primary.withValues(alpha: 0.2),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                vocab!.pos,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: colorScheme.primary,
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
                                color:
                                    Colors.pinkAccent.withValues(alpha: 0.2),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Text(
                                '特殊唱音',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.pinkAccent,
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
                          style: const TextStyle(
                            fontSize: 15,
                            color: Colors.white70,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                      if (showLemmaRef) ...[
                        const SizedBox(height: 4),
                        Text(
                          '词典原形：${vocab!.lemma}'
                          '${vocab!.reading.isNotEmpty && vocab!.reading != displayReading ? ' [${vocab!.reading}]' : ''}',
                          style: const TextStyle(
                            fontSize: 13,
                            color: Colors.white54,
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
            const Divider(height: 1),
            const SizedBox(height: 14),
            if (vocab != null && vocab!.meaningInContext.isNotEmpty) ...[
              const Text(
                '本句语境释义',
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.white54,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                vocab!.meaningInContext,
                style: const TextStyle(fontSize: 15, height: 1.55),
              ),
            ] else
              const Text(
                '该分词为助词或无独立词典条目，可直接点击上方发音按钮跟读原词或慢听本句。',
                style: TextStyle(fontSize: 14, color: Colors.white60),
              ),
            if (token.rhythmTags.isNotEmpty) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                children: token.rhythmTags.map((tag) {
                  final (label, color) = switch (tag) {
                    'sokuon' => ('含促音（っ 停顿半拍）', Colors.amber),
                    'chouon' => ('含长音（ー 延长一拍）', Colors.cyanAccent),
                    'hatsuon' => ('含拨音（ん 鼻音收尾）', Colors.purpleAccent),
                    _ => (tag, Colors.white70),
                  };
                  return Chip(
                    label: Text(
                      label,
                      style: TextStyle(fontSize: 12, color: color),
                    ),
                    backgroundColor: color.withValues(alpha: 0.14),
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
