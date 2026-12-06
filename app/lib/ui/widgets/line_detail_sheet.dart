import 'package:flutter/material.dart';

import '../../models/song_data.dart';
import '../theme/utae_theme.dart';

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
    final palette = UtaePalette.of(context);
    final line = widget.line;
    final onPlayLineTts = widget.onPlayLineTts;
    final hasAudio = widget.resolvedLineTtsPath != null && onPlayLineTts != null;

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
                    color: palette.borderSubtle,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '单句精读',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  if (hasAudio)
                    FilledButton.tonalIcon(
                      onPressed: () => onPlayLineTts?.call(_ttsRate),
                      icon:
                          const Icon(Icons.record_voice_over_rounded, size: 18),
                      label: Text(_ttsRate < 0.95 ? '慢速朗读' : '原速朗读'),
                    ),
                ],
              ),
              if (hasAudio) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '朗读语速：',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: palette.textSecondary,
                      ),
                    ),
                    ChoiceChip(
                      label: Text(
                        '0.8x 慢听',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: (_ttsRate - 0.8).abs() < 0.01
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: (_ttsRate - 0.8).abs() < 0.01
                              ? palette.accent
                              : palette.textSecondary,
                        ),
                      ),
                      selected: (_ttsRate - 0.8).abs() < 0.01,
                      selectedColor: palette.accentSoft,
                      backgroundColor: palette.surfaceSubtle,
                      side: BorderSide(
                        color: (_ttsRate - 0.8).abs() < 0.01
                            ? palette.accentBorder
                            : palette.borderSubtle,
                      ),
                      showCheckmark: false,
                      onSelected: (_) => setState(() => _ttsRate = 0.8),
                      visualDensity: VisualDensity.compact,
                    ),
                    ChoiceChip(
                      label: Text(
                        '1.0x 原速',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: (_ttsRate - 1.0).abs() < 0.01
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: (_ttsRate - 1.0).abs() < 0.01
                              ? palette.accent
                              : palette.textSecondary,
                        ),
                      ),
                      selected: (_ttsRate - 1.0).abs() < 0.01,
                      selectedColor: palette.accentSoft,
                      backgroundColor: palette.surfaceSubtle,
                      side: BorderSide(
                        color: (_ttsRate - 1.0).abs() < 0.01
                            ? palette.accentBorder
                            : palette.borderSubtle,
                      ),
                      showCheckmark: false,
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
                  color: palette.surfaceSubtle,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: palette.borderSubtle),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      line.original,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        height: 1.45,
                        color: palette.textPrimary,
                      ),
                    ),
                    if (line.translationNatural.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '意译：${line.translationNatural}',
                        style: TextStyle(
                          fontSize: 14,
                          height: 1.5,
                          color: palette.textPrimary.withValues(alpha: 0.85),
                        ),
                      ),
                    ],
                    if (line.translationLiteral.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        '直译：${line.translationLiteral}',
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 18),
              Text(
                '语法与表达注释',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              if (line.grammarNotes.isEmpty)
                Text(
                  '本句暂无额外语法注释。',
                  style: TextStyle(color: palette.textSecondary),
                )
              else
                ...line.grammarNotes.map(
                  (note) => Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 7),
                          child: Icon(
                            Icons.circle,
                            size: 6,
                            color: palette.accent,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            note,
                            style: TextStyle(
                              fontSize: 14,
                              height: 1.55,
                              color: palette.textPrimary,
                            ),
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
