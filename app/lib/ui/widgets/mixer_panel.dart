import 'package:flutter/material.dart';

import '../../services/audio_engine.dart';
import '../theme/utae_theme.dart';

/// 双主题适配的专业练唱调音面板（右侧高级抽屉与独立面板复用）。
/// 支持双轨混音/单轨音量、保调变速、Pre-roll 吸气缓冲、点词发音暂停开关与循环状态管理。
class MixerPanel extends StatelessWidget {
  final AudioEngine engine;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback onClearLoop;
  final bool compact;
  final bool showTransport;
  final bool showMixerAndSpeed;
  final ValueChanged<bool>? onPauseMainOnTtsChanged;
  final ValueChanged<bool>? onResumeMainAfterTtsChanged;

  const MixerPanel({
    super.key,
    required this.engine,
    required this.onSpeedChanged,
    required this.onClearLoop,
    this.compact = false,
    this.showTransport = false,
    this.showMixerAndSpeed = true,
    this.onPauseMainOnTtsChanged,
    this.onResumeMainAfterTtsChanged,
  });

  static String _fmt(Duration d) {
    final totalSec = d.inSeconds;
    final min = totalSec ~/ 60;
    final sec = totalSec % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);

    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final st = engine.state;
        final maxMs = st.duration.inMilliseconds > 0
            ? st.duration.inMilliseconds.toDouble()
            : 1.0;
        final currentMs =
            st.position.inMilliseconds.toDouble().clamp(0.0, maxMs);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showTransport) ...[
              Row(
                children: [
                  Text(
                    _fmt(st.position),
                    style: TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600,
                      color: palette.accent,
                    ),
                  ),
                  Expanded(
                    child: Slider(
                      value: currentMs,
                      min: 0,
                      max: maxMs,
                      onChanged: st.isReady
                          ? (v) =>
                              engine.seek(Duration(milliseconds: v.round()))
                          : null,
                    ),
                  ),
                  Text(
                    _fmt(st.duration),
                    style: TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                      color: palette.textSecondary,
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    tooltip: '后退 5 秒',
                    color: palette.textSecondary,
                    onPressed: st.isReady
                        ? () => engine.seek(
                              Duration(
                                milliseconds:
                                    (st.position.inMilliseconds - 5000)
                                        .clamp(0, maxMs.round()),
                              ),
                            )
                        : null,
                    icon: const Icon(Icons.replay_5_rounded),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: palette.accent,
                      foregroundColor: Colors.white,
                      shape: const CircleBorder(),
                      padding: const EdgeInsets.all(14),
                    ),
                    onPressed: st.isReady ? engine.togglePlayPause : null,
                    child: Icon(
                      st.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      size: 26,
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '前进 5 秒',
                    color: palette.textSecondary,
                    onPressed: st.isReady
                        ? () => engine.seek(
                              Duration(
                                milliseconds:
                                    (st.position.inMilliseconds + 5000)
                                        .clamp(0, maxMs.round()),
                              ),
                            )
                        : null,
                    icon: const Icon(Icons.forward_5_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Divider(height: 1, color: palette.borderSubtle),
              const SizedBox(height: 14),
            ],

            if (showMixerAndSpeed) ...[
              // 双轨混音预设 + 竖直分开编排的人声/伴奏独立音量滑块
              if (st.isDualTrack) ...[
                Text(
                  '双轨混音预设',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: const [
                    MixPreset.original,
                    MixPreset.guide,
                    MixPreset.ktv,
                    MixPreset.acapella,
                  ].map((preset) {
                    final selected = st.mixPreset == preset;
                    return ChoiceChip(
                      label: Text(
                        preset == MixPreset.guide ? '导唱 35%' : preset.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight:
                              selected ? FontWeight.w600 : FontWeight.w500,
                          color: selected
                              ? palette.accent
                              : palette.textSecondary,
                        ),
                      ),
                      selected: selected,
                      selectedColor: palette.accentSoft,
                      backgroundColor: palette.surfaceSubtle,
                      side: BorderSide(
                        color: selected
                            ? palette.accentBorder
                            : palette.borderSubtle,
                      ),
                      showCheckmark: false,
                      onSelected: (_) => engine.applyMixPreset(preset),
                      visualDensity: VisualDensity.compact,
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                _volumeRow(
                  palette: palette,
                  icon: Icons.mic_rounded,
                  label: '人声',
                  value: st.vocalsVolume,
                  onChanged: engine.setVocalsVolume,
                ),
                _volumeRow(
                  palette: palette,
                  icon: Icons.piano_rounded,
                  label: '伴奏',
                  value: st.instrumentalVolume,
                  onChanged: engine.setInstrumentalVolume,
                ),
              ] else ...[
                Text(
                  '单轨体验模式',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '当前歌曲为单轨音频，无独立人声/伴奏分轨调节。',
                  style:
                      TextStyle(fontSize: 11.5, color: palette.textSecondary),
                ),
                const SizedBox(height: 6),
                _volumeRow(
                  palette: palette,
                  icon: Icons.volume_up_rounded,
                  label: '音量',
                  value: st.masterVolume,
                  onChanged: engine.setMasterVolume,
                ),
              ],
              const SizedBox(height: 12),
              Divider(height: 1, color: palette.borderSubtle),
              const SizedBox(height: 12),

              // 保调变速（0.5x ~ 1.5x）
              Row(
                children: [
                  Text(
                    '保调变速',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: palette.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '${st.speed.toStringAsFixed(2)}x',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'monospace',
                      color: palette.accent,
                    ),
                  ),
                ],
              ),
              Slider(
                value:
                    st.speed.clamp(AudioEngine.minSpeed, AudioEngine.maxSpeed),
                min: AudioEngine.minSpeed,
                max: AudioEngine.maxSpeed,
                divisions: 20,
                onChanged: onSpeedChanged,
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: const [0.7, 0.85, 1.0, 1.15].map((sp) {
                  final selected = (st.speed - sp).abs() < 0.01;
                  return ChoiceChip(
                    label: Text(
                      '${sp}x',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                        color:
                            selected ? palette.accent : palette.textSecondary,
                      ),
                    ),
                    selected: selected,
                    selectedColor: palette.accentSoft,
                    backgroundColor: palette.surfaceSubtle,
                    side: BorderSide(
                      color: selected
                          ? palette.accentBorder
                          : palette.borderSubtle,
                    ),
                    showCheckmark: false,
                    onSelected: (_) => onSpeedChanged(sp),
                    visualDensity: VisualDensity.compact,
                  );
                }).toList(),
              ),
              const SizedBox(height: 12),
              Divider(height: 1, color: palette.borderSubtle),
              const SizedBox(height: 12),
            ],

            // 单句循环前置吸气缓冲（Pre-roll）
            Row(
              children: [
                Text(
                  '循环前置吸气缓冲',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                const Spacer(),
                Text(
                  '${st.preRollMs} ms',
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: palette.textSecondary,
                  ),
                ),
              ],
            ),
            Slider(
              value: st.preRollMs.toDouble().clamp(0, 1000),
              min: 0,
              max: 1000,
              divisions: 10,
              onChanged: (v) => engine.setPreRollMs(v.round()),
            ),
            if (st.loopMode != LoopMode.none)
              Container(
                margin: const EdgeInsets.only(top: 4, bottom: 8),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: palette.accentSoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: palette.accentBorder.withValues(alpha: 0.6),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.repeat_rounded, size: 16, color: palette.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        st.loopMode == LoopMode.singleLine
                            ? '单句循环中（第 ${(st.loopLineIndex ?? 0) + 1} 句）'
                            : 'A-B 循环中（第 ${(st.abStartLineIndex ?? 0) + 1} ~ ${(st.abEndLineIndex ?? 0) + 1} 句）',
                        style: TextStyle(
                          fontSize: 12,
                          color: palette.accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: onClearLoop,
                      style: TextButton.styleFrom(
                        foregroundColor: palette.accent,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                      ),
                      child: const Text('清除', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ),
            if (!compact) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  '播词句发音时暂停主音乐',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: palette.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                subtitle: Text(
                  '关闭时默认自动压低主音乐音量',
                  style: TextStyle(fontSize: 11, color: palette.textSecondary),
                ),
                value: st.pauseMainOnTts,
                onChanged:
                    onPauseMainOnTtsChanged ?? engine.setPauseMainOnTts,
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  '朗读结束后保持暂停',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: st.pauseMainOnTts
                        ? palette.textPrimary
                        : palette.textMuted,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                subtitle: Text(
                  '开启后点词/单句朗读将直接暂停主音乐，读完不会自动继续播放',
                  style: TextStyle(
                    fontSize: 11,
                    color: st.pauseMainOnTts
                        ? palette.textSecondary
                        : palette.textMuted,
                  ),
                ),
                value: !st.resumeMainAfterTts,
                onChanged: st.pauseMainOnTts
                    ? (keepPaused) {
                        final resumeAfter = !keepPaused;
                        final callback = onResumeMainAfterTtsChanged;
                        if (callback != null) {
                          callback(resumeAfter);
                        } else {
                          engine.setResumeMainAfterTts(resumeAfter);
                        }
                      }
                    : null,
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _volumeRow({
    required UtaePalette palette,
    required IconData icon,
    required String label,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return Row(
      children: [
        Icon(icon, size: 16, color: palette.textSecondary),
        const SizedBox(width: 6),
        SizedBox(
          width: 34,
          child: Text(
            label,
            style: TextStyle(fontSize: 12.5, color: palette.textPrimary),
          ),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(0, 100),
            min: 0,
            max: 100,
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 38,
          child: Text(
            '${value.round()}%',
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12,
              fontFamily: 'monospace',
              color: palette.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}
