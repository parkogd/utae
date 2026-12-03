import 'package:flutter/material.dart';

import '../../models/song_data.dart';

/// 单句精读抽屉：展示原文、意译、直译、语法注释列表，以及支持 0.8x / 1.0x 语速切换的单句朗读。
class LineDetailSheet extends StatefulWidget {
  final LineItem line;
  final String? resolvedLineTtsPath;
  final ValueChanged<double>? onPlayLineTts;

  const LineDetailSheet({
    super.key,
    required this.line,
    required this.resolvedLineTtsPath,
    this.onPlayLineTts,
  });

  @override
  State<LineDetailSheet> createState() => _LineDetailSheetState();
}

class _LineDetailSheetState extends State<LineDetailSheet> {
  double _ttsRate = 0.8;

  @override
  Widget build(BuildContext context) {
    final line = widget.line;
    final hasAudio =
        widget.resolvedLineTtsPath != null && widget.onPlayLineTts != null;

    return SafeArea(
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.58,
        minChildSize: 0.35,
        maxChildSize: 0.88,
        builder: (context, scrollController) {
          return ListView(
            controller: scrollController,
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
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
                children: [
                  const Expanded(
                    child: Text(
                      '单句精读',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (hasAudio)
                    FilledButton.tonalIcon(
                      onPressed: () => widget.onPlayLineTts!(_ttsRate),
                      icon: const Icon(Icons.record_voice_over_rounded, size: 18),
                      label: Text(_ttsRate < 0.95 ? '慢速朗读' : '原速朗读'),
                    ),
                ],
              ),
              if (hasAudio) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    const Text(
                      '朗读语速：',
                      style: TextStyle(fontSize: 12.5, color: Colors.white60),
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: const Text('0.8x 慢听', style: TextStyle(fontSize: 12)),
                      selected: (_ttsRate - 0.8).abs() < 0.01,
                      onSelected: (_) => setState(() => _ttsRate = 0.8),
                      visualDensity: VisualDensity.compact,
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: const Text('1.0x 原速', style: TextStyle(fontSize: 12)),
                      selected: (_ttsRate - 1.0).abs() < 0.01,
                      onSelected: (_) => setState(() => _ttsRate = 1.0),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      line.original,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        height: 1.45,
                      ),
                    ),
                    if (line.translationNatural.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '意译：${line.translationNatural}',
                        style: const TextStyle(
                          fontSize: 14,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                    if (line.translationLiteral.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        '直译：${line.translationLiteral}',
                        style: const TextStyle(
                          fontSize: 13,
                          color: Colors.white54,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const Text(
                '语法与表达注释',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 10),
              if (line.grammarNotes.isEmpty)
                const Text(
                  '本句暂无额外语法注释。',
                  style: TextStyle(color: Colors.white54),
                )
              else
                ...line.grammarNotes.map(
                  (note) => Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Padding(
                          padding: EdgeInsets.only(top: 6),
                          child: Icon(
                            Icons.circle,
                            size: 6,
                            color: Color(0xFF818CF8),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            note,
                            style: const TextStyle(fontSize: 14, height: 1.55),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
