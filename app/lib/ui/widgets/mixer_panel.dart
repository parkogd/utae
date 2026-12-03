import 'package:flutter/material.dart';

import '../../services/audio_engine.dart';

/// 专业练唱调音台面板（支持双轨混音/单轨音量、保调变速、升降调、Pre-roll 缓冲与循环状态）。
class MixerPanel extends StatelessWidget {
  final AudioEngine engine;
  final ValueChanged<double> onSpeedChanged;
  final ValueChanged<int> onPitchChanged;
  final VoidCallback onClearLoop;
  final bool compact;

  const MixerPanel({
    super.key,
    required this.engine,
    required this.onSpeedChanged,
    required this.onPitchChanged,
    required this.onClearLoop,
    this.compact = false,
  });

  static String _fmt(Duration d) {
    final totalSec = d.inSeconds;
    final min = totalSec ~/ 60;
    final sec = totalSec % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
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
            // 1. 进度条与主控按钮
            Row(
              children: [
                Text(
                  _fmt(st.position),
                  style: const TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: Colors.white70,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: currentMs,
                    min: 0,
                    max: maxMs,
                    onChanged: st.isReady
                        ? (v) => engine.seek(Duration(milliseconds: v.round()))
                        : null,
                  ),
                ),
                Text(
                  _fmt(st.duration),
                  style: const TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: Colors.white54,
                  ),
                ),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: '后退 5 秒',
                  onPressed: st.isReady
                      ? () => engine.seek(
                            Duration(
                              milliseconds:
                                  (st.position.inMilliseconds - 5000).clamp(0, maxMs.round()),
                            ),
                          )
                      : null,
                  icon: const Icon(Icons.replay_5_rounded),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  style: FilledButton.styleFrom(
                    shape: const CircleBorder(),
                    padding: const EdgeInsets.all(14),
                  ),
                  onPressed: st.isReady ? engine.togglePlayPause : null,
                  child: Icon(
                    st.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 28,
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: '前进 5 秒',
                  onPressed: st.isReady
                      ? () => engine.seek(
                            Duration(
                              milliseconds:
                                  (st.position.inMilliseconds + 5000).clamp(0, maxMs.round()),
                            ),
                          )
                      : null,
                  icon: const Icon(Icons.forward_5_rounded),
                ),
              ],
            ),
            const SizedBox(height: 14),
            const Divider(height: 1),
            const SizedBox(height: 14),

            // 2. 双轨混音 / 单轨音量
            if (st.isDualTrack) ...[
              const Text(
                '双轨混音预设',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Colors.white70,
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
                    label: Text(preset.label, style: const TextStyle(fontSize: 12)),
                    selected: selected,
                    onSelected: (_) => engine.applyMixPreset(preset),
                    visualDensity: VisualDensity.compact,
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              _volumeRow(
                icon: Icons.mic_rounded,
                label: '人声',
                value: st.vocalsVolume,
                onChanged: engine.setVocalsVolume,
              ),
              _volumeRow(
                icon: Icons.piano_rounded,
                label: '伴奏',
                value: st.instrumentalVolume,
                onChanged: engine.setInstrumentalVolume,
              ),
            ] else ...[
              const Text(
                '单轨体验模式',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 6),
              _volumeRow(
                icon: Icons.volume_up_rounded,
                label: '音量',
                value: st.masterVolume,
                onChanged: engine.setMasterVolume,
              ),
            ],
            const SizedBox(height: 12),
            const Divider(height: 1),
            const SizedBox(height: 12),

            // 3. 保调变速（0.5x ~ 1.5x）
            Row(
              children: [
                const Text(
                  '保调变速',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.white70,
                  ),
                ),
                const Spacer(),
                Text(
                  '${st.speed.toStringAsFixed(2)}x',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ],
            ),
            Slider(
              value: st.speed,
              min: AudioEngine.minSpeed,
              max: AudioEngine.maxSpeed,
              divisions: 20,
              onChanged: onSpeedChanged,
            ),
            Wrap(
              spacing: 6,
              children: const [0.7, 0.85, 1.0, 1.15].map((sp) {
                final selected = (st.speed - sp).abs() < 0.01;
                return ChoiceChip(
                  label: Text('${sp}x', style: const TextStyle(fontSize: 11)),
                  selected: selected,
                  onSelected: (_) => onSpeedChanged(sp),
                  visualDensity: VisualDensity.compact,
                );
              }).toList(),
            ),
            const SizedBox(height: 14),

            // 4. 升降调（±6 半音）与保真状态提示
            Row(
              children: [
                const Text(
                  '升降调 (Key)',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.white70,
                  ),
                ),
                if (st.pitchSemitones != 0 || (st.speed - 1.0).abs() >= 0.01) ...[
                  const SizedBox(width: 6),
                  _fidelityBadge(st.isFormantPreservedActive),
                ],
                const Spacer(),
                IconButton(
                  tooltip: '降半音',
                  visualDensity: VisualDensity.compact,
                  onPressed: st.pitchSemitones > AudioEngine.minSemitones
                      ? () => onPitchChanged(st.pitchSemitones - 1)
                      : null,
                  icon: const Icon(Icons.remove_circle_outline_rounded),
                ),
                SizedBox(
                  width: 68,
                  child: Center(
                    child: Text(
                      st.pitchSemitones == 0
                          ? '原调 (0)'
                          : '${st.pitchSemitones > 0 ? '+' : ''}${st.pitchSemitones} 半音',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: st.pitchSemitones == 0
                            ? Colors.white
                            : Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '升半音',
                  visualDensity: VisualDensity.compact,
                  onPressed: st.pitchSemitones < AudioEngine.maxSemitones
                      ? () => onPitchChanged(st.pitchSemitones + 1)
                      : null,
                  icon: const Icon(Icons.add_circle_outline_rounded),
                ),
                if (st.pitchSemitones != 0)
                  TextButton(
                    onPressed: () => onPitchChanged(0),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                    ),
                    child: const Text('归零', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
            if (st.isDualTrack &&
                (!st.isFormantPreservedActive && st.pitchSemitones != 0 ||
                    st.pitchInstrumentalOnly))
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text(
                  '仅升降伴奏',
                  style: TextStyle(fontSize: 12.5, color: Colors.white70),
                ),
                subtitle: const Text(
                  '基础变调下仅调伴奏轨，方便 KTV 练唱避开人声变色',
                  style: TextStyle(fontSize: 11, color: Colors.white38),
                ),
                value: st.pitchInstrumentalOnly,
                onChanged: engine.setPitchInstrumentalOnly,
              ),
            const SizedBox(height: 12),
            const Divider(height: 1),
            const SizedBox(height: 12),

            // 5. 循环缓冲与状态
            Row(
              children: [
                const Text(
                  '循环前置吸气缓冲',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.white70,
                  ),
                ),
                const Spacer(),
                Text(
                  '${st.preRollMs} ms',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
              ],
            ),
            Slider(
              value: st.preRollMs.toDouble(),
              min: 0,
              max: 1000,
              divisions: 10,
              onChanged: (v) => engine.setPreRollMs(v.round()),
            ),
            if (st.loopMode != LoopMode.none)
              Container(
                margin: const EdgeInsets.only(top: 4, bottom: 8),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.amber.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.repeat_rounded,
                        size: 16, color: Colors.amber),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        st.loopMode == LoopMode.singleLine
                            ? '单句循环中（第 ${(st.loopLineIndex ?? 0) + 1} 句）'
                            : 'A-B 循环中（第 ${(st.abStartLineIndex ?? 0) + 1} ~ ${(st.abEndLineIndex ?? 0) + 1} 句）',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.amber,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: onClearLoop,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                      ),
                      child: const Text('关闭', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ),
            if (!compact)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text(
                  '播词句发音时暂停主音乐',
                  style: TextStyle(fontSize: 12.5, color: Colors.white70),
                ),
                subtitle: const Text(
                  '关闭时默认自动压低主音乐音量',
                  style: TextStyle(fontSize: 11, color: Colors.white38),
                ),
                value: st.pauseMainOnTts,
                onChanged: engine.setPauseMainOnTts,
              ),
          ],
        );
      },
    );
  }

  Widget _fidelityBadge(bool isPreserved) {
    final color = isPreserved ? Colors.greenAccent : Colors.amber;
    final label = isPreserved ? '原声保真' : '基础变调';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: color.withValues(alpha: 0.45), width: 0.8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  Widget _volumeRow({
    required IconData icon,
    required String label,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return Row(
      children: [
        Icon(icon, size: 17, color: Colors.white60),
        const SizedBox(width: 6),
        SizedBox(
          width: 34,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12.5, color: Colors.white70),
          ),
        ),
        Expanded(
          child: Slider(
            value: value,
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
            style: const TextStyle(
              fontSize: 12,
              fontFamily: 'monospace',
              color: Colors.white70,
            ),
          ),
        ),
      ],
    );
  }
}
