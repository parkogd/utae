import 'package:flutter/material.dart';

import '../../models/song_data.dart';

/// 点击任意歌词分词弹出的语境词典卡片。
/// 当 vocab_id 为 null 或 tts_file 为空/缺失时优雅降级，绝不报错。
class VocabCardSheet extends StatelessWidget {
  final TokenItem token;
  final VocabItem? vocab;
  final String? resolvedTtsPath;
  final VoidCallback? onReplayTts;

  const VocabCardSheet({
    super.key,
    required this.token,
    required this.vocab,
    required this.resolvedTtsPath,
    this.onReplayTts,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final hasAudio = resolvedTtsPath != null && onReplayTts != null;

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
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            vocab?.lemma.isNotEmpty == true
                                ? vocab!.lemma
                                : token.surface,
                            style: const TextStyle(
                              fontSize: 24,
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
                                color: colorScheme.primary.withValues(alpha: 0.2),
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
                                color: Colors.pinkAccent.withValues(alpha: 0.2),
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
                      const SizedBox(height: 6),
                      Text(
                        '读音：${token.reading.isNotEmpty ? token.reading : (vocab?.reading ?? '')}'
                        '${token.romaji.isNotEmpty ? '   (${token.romaji})' : ''}',
                        style: const TextStyle(
                          fontSize: 14,
                          color: Colors.white70,
                        ),
                      ),
                      if (vocab != null &&
                          vocab!.lemma.isNotEmpty &&
                          vocab!.lemma != token.surface) ...[
                        const SizedBox(height: 4),
                        Text(
                          '句中形态：${token.surface}',
                          style: const TextStyle(
                            fontSize: 13,
                            color: Colors.white54,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (hasAudio)
                  FilledButton.tonalIcon(
                    onPressed: onReplayTts,
                    icon: const Icon(Icons.volume_up_rounded, size: 18),
                    label: const Text('重听'),
                  ),
              ],
            ),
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
                '该分词为助词或无独立词典条目，可参考上方读音与罗马音跟唱。',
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
