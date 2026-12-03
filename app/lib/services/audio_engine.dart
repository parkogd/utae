import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

/// 双轨混音一键预设。
enum MixPreset {
  original('原唱', 100, 100),
  guide('导唱', 35, 100),
  ktv('纯享 KTV', 0, 100),
  acapella('纯清唱', 100, 0),
  custom('自定义', -1, -1);

  final String label;
  final double vocalsVolume;
  final double instrumentalVolume;

  const MixPreset(this.label, this.vocalsVolume, this.instrumentalVolume);
}

/// 练唱循环模式。
enum LoopMode {
  none,
  singleLine,
  abRange,
}

/// 抽象单轨播放器驱动，便于音频状态机在无原生 libmpv 环境下进行纯 Dart 单元测试。
abstract class AudioTrackDriver {
  Duration get position;
  Duration get duration;
  bool get playing;

  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<bool> get playingStream;
  Stream<bool> get completedStream;

  Future<void> open(String filePath, {bool play = false});
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume); // 0.0 ~ 100.0
  Future<void> setRate(double rate); // 0.5 ~ 1.5
  Future<void> setPitch(double pitch); // 2^(semitones/12)
  Future<void> dispose();
}

/// 基于 media_kit (libmpv) 的真实音频轨驱动实现。
class MediaKitTrackDriver implements AudioTrackDriver {
  final Player _player;

  MediaKitTrackDriver({bool enablePitch = true})
      : _player = Player(
          configuration: PlayerConfiguration(
            pitch: enablePitch,
          ),
        );

  @override
  Duration get position => _player.state.position;

  @override
  Duration get duration => _player.state.duration;

  @override
  bool get playing => _player.state.playing;

  @override
  Stream<Duration> get positionStream => _player.stream.position;

  @override
  Stream<Duration> get durationStream => _player.stream.duration;

  @override
  Stream<bool> get playingStream => _player.stream.playing;

  @override
  Stream<bool> get completedStream => _player.stream.completed;

  @override
  Future<void> open(String filePath, {bool play = false}) async {
    await _player.open(Media(filePath), play: play);
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> setVolume(double volume) =>
      _player.setVolume(volume.clamp(0.0, 100.0));

  @override
  Future<void> setRate(double rate) => _player.setRate(rate);

  @override
  Future<void> setPitch(double pitch) => _player.setPitch(pitch);

  @override
  Future<void> dispose() => _player.dispose();
}

/// 不可变播放器状态快照，驱动 UI 重建。
class AudioEngineState {
  final bool isReady;
  final String audioMode; // 'dual' | 'single'
  final bool isPlaying;
  final Duration position;
  final Duration duration;

  final double vocalsVolume; // 0..100
  final double instrumentalVolume; // 0..100
  final double masterVolume; // 0..100 (single mode)
  final MixPreset mixPreset;

  final double speed; // 0.5..1.5
  final int pitchSemitones; // -6..+6

  final LoopMode loopMode;
  final int preRollMs; // 默认 400ms
  final int? loopStartMs;
  final int? loopEndMs;
  final int? loopLineIndex;
  final int? abStartLineIndex;
  final int? abEndLineIndex;

  final bool isTtsPlaying;
  final bool pauseMainOnTts;

  const AudioEngineState({
    this.isReady = false,
    this.audioMode = 'dual',
    this.isPlaying = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.vocalsVolume = 100,
    this.instrumentalVolume = 100,
    this.masterVolume = 100,
    this.mixPreset = MixPreset.original,
    this.speed = 1.0,
    this.pitchSemitones = 0,
    this.loopMode = LoopMode.none,
    this.preRollMs = 400,
    this.loopStartMs,
    this.loopEndMs,
    this.loopLineIndex,
    this.abStartLineIndex,
    this.abEndLineIndex,
    this.isTtsPlaying = false,
    this.pauseMainOnTts = false,
  });

  bool get isDualTrack => audioMode != 'single';

  AudioEngineState copyWith({
    bool? isReady,
    String? audioMode,
    bool? isPlaying,
    Duration? position,
    Duration? duration,
    double? vocalsVolume,
    double? instrumentalVolume,
    double? masterVolume,
    MixPreset? mixPreset,
    double? speed,
    int? pitchSemitones,
    LoopMode? loopMode,
    int? preRollMs,
    int? loopStartMs,
    bool clearLoopBounds = false,
    int? loopEndMs,
    int? loopLineIndex,
    bool clearLoopLine = false,
    int? abStartLineIndex,
    bool clearAbRange = false,
    int? abEndLineIndex,
    bool? isTtsPlaying,
    bool? pauseMainOnTts,
  }) {
    return AudioEngineState(
      isReady: isReady ?? this.isReady,
      audioMode: audioMode ?? this.audioMode,
      isPlaying: isPlaying ?? this.isPlaying,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      vocalsVolume: vocalsVolume ?? this.vocalsVolume,
      instrumentalVolume: instrumentalVolume ?? this.instrumentalVolume,
      masterVolume: masterVolume ?? this.masterVolume,
      mixPreset: mixPreset ?? this.mixPreset,
      speed: speed ?? this.speed,
      pitchSemitones: pitchSemitones ?? this.pitchSemitones,
      loopMode: loopMode ?? this.loopMode,
      preRollMs: preRollMs ?? this.preRollMs,
      loopStartMs: clearLoopBounds ? null : (loopStartMs ?? this.loopStartMs),
      loopEndMs: clearLoopBounds ? null : (loopEndMs ?? this.loopEndMs),
      loopLineIndex:
          clearLoopLine ? null : (loopLineIndex ?? this.loopLineIndex),
      abStartLineIndex:
          clearAbRange ? null : (abStartLineIndex ?? this.abStartLineIndex),
      abEndLineIndex:
          clearAbRange ? null : (abEndLineIndex ?? this.abEndLineIndex),
      isTtsPlaying: isTtsPlaying ?? this.isTtsPlaying,
      pauseMainOnTts: pauseMainOnTts ?? this.pauseMainOnTts,
    );
  }
}

/// Utae 专业练唱音频引擎：
/// - 双 Player 主从同步（`_instPlayer` 为主时钟，`_vocalsPlayer` 为从时钟），均启用 `pitch: true`；
/// - 独立轻量 `_ttsPlayer` 零延迟播本地预渲染 `.opus` 词句发音，带自动闪避（Ducking）与恢复；
/// - 加载音轨严格采用 `open(..., play: false)` 并等待双轨就绪后再同步起播，防止冷启动错位；
/// - 200ms 漂移监测含滞回区间与最小冷却间隔，避免频繁 `setRate` 引起音质抖动。
class AudioEngine extends ChangeNotifier {
  static const double minSpeed = 0.5;
  static const double maxSpeed = 1.5;
  static const int minSemitones = -6;
  static const int maxSemitones = 6;

  // 漂移纠偏滞回与防颤冷却参数
  static const int _hardResyncThresholdMs = 55;
  static const int _nudgeEnterThresholdMs = 24;
  static const int _nudgeExitThresholdMs = 10;
  static const Duration _nudgeCooldown = Duration(milliseconds: 600);
  static const Duration _hardResyncCooldown = Duration(milliseconds: 1000);
  static const double _duckVolumeFactor = 0.15;

  final AudioTrackDriver _instDriver;
  final AudioTrackDriver _vocalsDriver;
  final AudioTrackDriver _ttsDriver;

  AudioEngineState _state = const AudioEngineState();
  AudioEngineState get state => _state;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<bool>? _ttsCompletedSub;

  Timer? _driftWatchdogTimer;
  Timer? _loopWatchdogTimer;
  Timer? _ttsSafetyTimer;

  bool _isSeeking = false;
  bool _isNudgingSlave = false;
  DateTime _lastNudgeAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastHardResyncAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _wasPlayingBeforeTts = false;
  bool _isDucked = false;
  bool _disposed = false;

  /// 将半音偏移（-6 ~ +6）转换为十二平均律频率比例。
  static double semitonesToPitchFactor(int semitones) {
    final clamped = semitones.clamp(minSemitones, maxSemitones);
    return math.pow(2.0, clamped / 12.0).toDouble();
  }

  AudioEngine({
    AudioTrackDriver? instDriver,
    AudioTrackDriver? vocalsDriver,
    AudioTrackDriver? ttsDriver,
  })  : _instDriver = instDriver ?? MediaKitTrackDriver(enablePitch: true),
        _vocalsDriver = vocalsDriver ?? MediaKitTrackDriver(enablePitch: true),
        _ttsDriver = ttsDriver ?? MediaKitTrackDriver(enablePitch: false) {
    _bindStreams();
  }

  void _bindStreams() {
    _posSub = _instDriver.positionStream.listen((pos) {
      if (_disposed) return;
      _state = _state.copyWith(position: pos);
      notifyListeners();
      _checkLoopBoundary(pos);
    });

    _durSub = _instDriver.durationStream.listen((dur) {
      if (_disposed) return;
      if (dur > Duration.zero) {
        _state = _state.copyWith(duration: dur);
        notifyListeners();
      }
    });

    _playingSub = _instDriver.playingStream.listen((playing) {
      if (_disposed) return;
      _state = _state.copyWith(isPlaying: playing);
      notifyListeners();
    });

    _completedSub = _instDriver.completedStream.listen((completed) {
      if (_disposed || !completed) return;
      if (_state.loopMode != LoopMode.none && _state.loopStartMs != null) {
        unawaited(_jumpToLoopStart());
      } else {
        _state = _state.copyWith(isPlaying: false);
        notifyListeners();
      }
    });

    _ttsCompletedSub = _ttsDriver.completedStream.listen((completed) {
      if (_disposed || !completed) return;
      unawaited(_restoreAfterTts());
    });
  }

  /// 加载歌曲音轨（严格使用 `open(..., play: false)` 并等待准备就绪）。
  Future<void> loadSong({
    required String audioMode,
    required String? vocalsPath,
    required String? instrumentalPath,
    required String? originalPath,
    double initialSpeed = 1.0,
    int initialPitchSemitones = 0,
    Duration readyTimeout = const Duration(seconds: 4),
  }) async {
    await stop();
    final isSingle = audioMode == 'single';
    final clampedSpeed = initialSpeed.clamp(minSpeed, maxSpeed);
    final clampedSemi = initialPitchSemitones.clamp(minSemitones, maxSemitones);
    final pitchFactor = semitonesToPitchFactor(clampedSemi);

    _state = AudioEngineState(
      isReady: false,
      audioMode: isSingle ? 'single' : 'dual',
      speed: clampedSpeed,
      pitchSemitones: clampedSemi,
      preRollMs: _state.preRollMs,
      pauseMainOnTts: _state.pauseMainOnTts,
    );
    notifyListeners();

    if (isSingle) {
      if (originalPath == null || originalPath.isEmpty) {
        throw ArgumentError('单轨模式缺少 original.opus 路径');
      }
      await _instDriver.open(originalPath, play: false);
      await _waitForTrackReady(_instDriver, readyTimeout);
      await _instDriver.setVolume(_state.masterVolume);
      await _instDriver.setRate(clampedSpeed);
      await _instDriver.setPitch(pitchFactor);
    } else {
      if (vocalsPath == null ||
          vocalsPath.isEmpty ||
          instrumentalPath == null ||
          instrumentalPath.isEmpty) {
        throw ArgumentError('双轨模式缺少 vocals.opus 或 instrumental.opus 路径');
      }
      // 并行预加载双轨，绝不立即起播，防止冷启动相位错位
      await Future.wait([
        _instDriver.open(instrumentalPath, play: false),
        _vocalsDriver.open(vocalsPath, play: false),
      ]);
      await Future.wait([
        _waitForTrackReady(_instDriver, readyTimeout),
        _waitForTrackReady(_vocalsDriver, readyTimeout),
      ]);
      await Future.wait([
        _instDriver.setVolume(_state.instrumentalVolume),
        _vocalsDriver.setVolume(_state.vocalsVolume),
        _instDriver.setRate(clampedSpeed),
        _vocalsDriver.setRate(clampedSpeed),
        _instDriver.setPitch(pitchFactor),
        _vocalsDriver.setPitch(pitchFactor),
      ]);
    }

    _state = _state.copyWith(
      isReady: true,
      duration: _instDriver.duration,
      position: Duration.zero,
    );
    _startWatchdogs();
    notifyListeners();
  }

  /// 等待单轨解码器准备就绪（`duration > Duration.zero`），附带超时兜底避免死等。
  Future<void> _waitForTrackReady(
    AudioTrackDriver driver,
    Duration timeout,
  ) async {
    if (driver.duration > Duration.zero) return;
    final completer = Completer<void>();
    late final StreamSubscription<Duration> sub;
    sub = driver.durationStream.listen((dur) {
      if (dur > Duration.zero && !completer.isCompleted) {
        completer.complete();
      }
    });
    try {
      await completer.future.timeout(timeout, onTimeout: () {});
    } finally {
      await sub.cancel();
    }
  }

  void _startWatchdogs() {
    _driftWatchdogTimer?.cancel();
    _loopWatchdogTimer?.cancel();

    // 200ms 主从漂移纠偏（含滞回与防颤冷却）
    _driftWatchdogTimer = Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => unawaited(_monitorDualTrackDrift()),
    );

    // 40ms 高频循环边界兜底
    _loopWatchdogTimer = Timer.periodic(
      const Duration(milliseconds: 40),
      (_) {
        if (_state.isPlaying && _state.loopMode != LoopMode.none) {
          _checkLoopBoundary(_instDriver.position);
        }
      },
    );
  }

  Future<void> _monitorDualTrackDrift() async {
    if (_disposed || !_state.isReady || !_state.isDualTrack) return;
    if (!_state.isPlaying || _isSeeking) return;

    final instPos = _instDriver.position;
    final vocalsPos = _vocalsDriver.position;
    final deltaMs = vocalsPos.inMilliseconds - instPos.inMilliseconds;
    final absDelta = deltaMs.abs();
    final now = DateTime.now();

    // 1. 严重漂移（> 55ms）：受冷却间隔保护执行硬对齐
    if (absDelta > _hardResyncThresholdMs) {
      if (now.difference(_lastHardResyncAt) >= _hardResyncCooldown) {
        _lastHardResyncAt = now;
        if (_isNudgingSlave) {
          _isNudgingSlave = false;
          await _vocalsDriver.setRate(_state.speed);
        }
        final target = instPos + const Duration(milliseconds: 15);
        await _vocalsDriver.seek(target);
      }
      return;
    }

    // 2. 滞回微调：进入阈值 > 24ms，退出阈值 <= 10ms，且受 600ms 冷却间隔保护
    if (!_isNudgingSlave && absDelta > _nudgeEnterThresholdMs) {
      if (now.difference(_lastNudgeAt) >= _nudgeCooldown) {
        _lastNudgeAt = now;
        _isNudgingSlave = true;
        final factor = deltaMs > 0 ? 0.985 : 1.015;
        await _vocalsDriver.setRate(_state.speed * factor);
      }
    } else if (_isNudgingSlave && absDelta <= _nudgeExitThresholdMs) {
      _lastNudgeAt = now;
      _isNudgingSlave = false;
      await _vocalsDriver.setRate(_state.speed);
    }
  }

  Future<void> play() async {
    if (!_state.isReady) return;
    if (_state.isDualTrack) {
      await Future.wait([
        _instDriver.play(),
        _vocalsDriver.play(),
      ]);
    } else {
      await _instDriver.play();
    }
    _state = _state.copyWith(isPlaying: true);
    notifyListeners();
  }

  Future<void> pause() async {
    if (!_state.isReady) return;
    if (_state.isDualTrack) {
      await Future.wait([
        _instDriver.pause(),
        _vocalsDriver.pause(),
      ]);
    } else {
      await _instDriver.pause();
    }
    _state = _state.copyWith(isPlaying: false);
    notifyListeners();
  }

  Future<void> togglePlayPause() async {
    if (_state.isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> stop() async {
    _driftWatchdogTimer?.cancel();
    _loopWatchdogTimer?.cancel();
    _ttsSafetyTimer?.cancel();
    _isNudgingSlave = false;
    _isDucked = false;
    await Future.wait([
      _instDriver.stop(),
      _vocalsDriver.stop(),
      _ttsDriver.stop(),
    ]);
    _state = _state.copyWith(
      isPlaying: false,
      position: Duration.zero,
      isTtsPlaying: false,
    );
    notifyListeners();
  }

  /// 精准双轨同步 Seek：先停再双轨同步跳转，避免起播错位。
  Future<void> seek(Duration target) async {
    if (!_state.isReady) return;
    final clampedMs = target.inMilliseconds.clamp(
      0,
      _state.duration.inMilliseconds > 0
          ? _state.duration.inMilliseconds
          : 1 << 30,
    );
    final safeTarget = Duration(milliseconds: clampedMs);
    final resumeAfter = _state.isPlaying;

    _isSeeking = true;
    try {
      if (_state.isDualTrack) {
        if (resumeAfter) {
          await Future.wait([_instDriver.pause(), _vocalsDriver.pause()]);
        }
        if (_isNudgingSlave) {
          _isNudgingSlave = false;
          await _vocalsDriver.setRate(_state.speed);
        }
        await Future.wait([
          _instDriver.seek(safeTarget),
          _vocalsDriver.seek(safeTarget),
        ]);
        if (resumeAfter) {
          await Future.wait([_instDriver.play(), _vocalsDriver.play()]);
        }
      } else {
        await _instDriver.seek(safeTarget);
      }
      _state = _state.copyWith(position: safeTarget);
      notifyListeners();
    } finally {
      _isSeeking = false;
    }
  }

  /// 设置人声轨音量（0..100，仅双轨模式生效）。
  Future<void> setVocalsVolume(double volume) async {
    final v = volume.clamp(0.0, 100.0);
    _state = _state.copyWith(
      vocalsVolume: v,
      mixPreset: _matchPreset(v, _state.instrumentalVolume),
    );
    if (_state.isReady && _state.isDualTrack) {
      await _vocalsDriver.setVolume(_effectiveVolume(v));
    }
    notifyListeners();
  }

  /// 设置伴奏轨音量（0..100，仅双轨模式生效）。
  Future<void> setInstrumentalVolume(double volume) async {
    final v = volume.clamp(0.0, 100.0);
    _state = _state.copyWith(
      instrumentalVolume: v,
      mixPreset: _matchPreset(_state.vocalsVolume, v),
    );
    if (_state.isReady && _state.isDualTrack) {
      await _instDriver.setVolume(_effectiveVolume(v));
    }
    notifyListeners();
  }

  /// 设置单轨总音量（0..100，仅单轨模式生效）。
  Future<void> setMasterVolume(double volume) async {
    final v = volume.clamp(0.0, 100.0);
    _state = _state.copyWith(masterVolume: v);
    if (_state.isReady && !_state.isDualTrack) {
      await _instDriver.setVolume(_effectiveVolume(v));
    }
    notifyListeners();
  }

  /// 一键切换双轨预设（原唱 100/100、导唱 35/100、纯享 KTV 0/100、纯清唱 100/0）。
  Future<void> applyMixPreset(MixPreset preset) async {
    if (preset == MixPreset.custom || !_state.isDualTrack) return;
    _state = _state.copyWith(
      vocalsVolume: preset.vocalsVolume,
      instrumentalVolume: preset.instrumentalVolume,
      mixPreset: preset,
    );
    if (_state.isReady) {
      await Future.wait([
        _vocalsDriver.setVolume(_effectiveVolume(preset.vocalsVolume)),
        _instDriver.setVolume(_effectiveVolume(preset.instrumentalVolume)),
      ]);
    }
    notifyListeners();
  }

  MixPreset _matchPreset(double vocals, double inst) {
    for (final preset in const [
      MixPreset.original,
      MixPreset.guide,
      MixPreset.ktv,
      MixPreset.acapella,
    ]) {
      if ((vocals - preset.vocalsVolume).abs() < 0.5 &&
          (inst - preset.instrumentalVolume).abs() < 0.5) {
        return preset;
      }
    }
    return MixPreset.custom;
  }

  double _effectiveVolume(double raw) =>
      _isDucked ? (raw * _duckVolumeFactor) : raw;

  /// 设置保调变速（0.5x ~ 1.5x）。
  Future<void> setSpeed(double speed) async {
    final clamped =
        double.parse(speed.clamp(minSpeed, maxSpeed).toStringAsFixed(2));
    _isNudgingSlave = false;
    _state = _state.copyWith(speed: clamped);
    if (_state.isReady) {
      if (_state.isDualTrack) {
        await Future.wait([
          _instDriver.setRate(clamped),
          _vocalsDriver.setRate(clamped),
        ]);
      } else {
        await _instDriver.setRate(clamped);
      }
    }
    notifyListeners();
  }

  /// 设置无损升降调（-6 ~ +6 半音）。
  Future<void> setPitchSemitones(int semitones) async {
    final clamped = semitones.clamp(minSemitones, maxSemitones);
    final factor = semitonesToPitchFactor(clamped);
    _state = _state.copyWith(pitchSemitones: clamped);
    if (_state.isReady) {
      if (_state.isDualTrack) {
        await Future.wait([
          _instDriver.setPitch(factor),
          _vocalsDriver.setPitch(factor),
        ]);
      } else {
        await _instDriver.setPitch(factor);
      }
    }
    notifyListeners();
  }

  /// 调整前置吸气缓冲（0 ~ 1000ms，默认 400ms）。
  void setPreRollMs(int ms) {
    final clamped = ms.clamp(0, 1000);
    _state = _state.copyWith(preRollMs: clamped);
    notifyListeners();
  }

  void setPauseMainOnTts(bool value) {
    _state = _state.copyWith(pauseMainOnTts: value);
    notifyListeners();
  }

  /// 开启单句循环（自动叠加 preRollMs 吸气缓冲）并立即跳转起播。
  Future<void> startSingleLineLoop({
    required int lineIndex,
    required int effectiveStartMs,
    required int effectiveEndMs,
    bool autoPlay = true,
  }) async {
    final startWithPreRoll = math.max(0, effectiveStartMs - _state.preRollMs);
    final safeEnd = math.max(startWithPreRoll + 200, effectiveEndMs);
    _state = _state.copyWith(
      loopMode: LoopMode.singleLine,
      loopLineIndex: lineIndex,
      clearAbRange: true,
      loopStartMs: startWithPreRoll,
      loopEndMs: safeEnd,
    );
    notifyListeners();

    await seek(Duration(milliseconds: startWithPreRoll));
    if (autoPlay && !_state.isPlaying) {
      await play();
    }
  }

  /// 开启区间 A-B 多句循环（自动叠加 preRollMs 吸气缓冲）。
  Future<void> startAbRangeLoop({
    required int startLineIndex,
    required int endLineIndex,
    required int rangeStartMs,
    required int rangeEndMs,
    bool autoPlay = true,
  }) async {
    final a = math.min(startLineIndex, endLineIndex);
    final b = math.max(startLineIndex, endLineIndex);
    final startWithPreRoll = math.max(0, rangeStartMs - _state.preRollMs);
    final safeEnd = math.max(startWithPreRoll + 200, rangeEndMs);

    _state = _state.copyWith(
      loopMode: LoopMode.abRange,
      clearLoopLine: true,
      abStartLineIndex: a,
      abEndLineIndex: b,
      loopStartMs: startWithPreRoll,
      loopEndMs: safeEnd,
    );
    notifyListeners();

    await seek(Duration(milliseconds: startWithPreRoll));
    if (autoPlay && !_state.isPlaying) {
      await play();
    }
  }

  /// 当用户手动微调时间轴后，实时更新当前激活循环的起止毫秒。
  void refreshLoopBounds({
    required int rangeStartMs,
    required int rangeEndMs,
  }) {
    if (_state.loopMode == LoopMode.none) return;
    final startWithPreRoll = math.max(0, rangeStartMs - _state.preRollMs);
    final safeEnd = math.max(startWithPreRoll + 200, rangeEndMs);
    _state = _state.copyWith(
      loopStartMs: startWithPreRoll,
      loopEndMs: safeEnd,
    );
    notifyListeners();
  }

  /// 取消所有循环。
  void clearLoop() {
    _state = _state.copyWith(
      loopMode: LoopMode.none,
      clearLoopBounds: true,
      clearLoopLine: true,
      clearAbRange: true,
    );
    notifyListeners();
  }

  void _checkLoopBoundary(Duration pos) {
    if (_isSeeking || _state.loopMode == LoopMode.none) return;
    final endMs = _state.loopEndMs;
    final startMs = _state.loopStartMs;
    if (endMs == null || startMs == null) return;
    if (pos.inMilliseconds >= endMs) {
      unawaited(_jumpToLoopStart());
    }
  }

  Future<void> _jumpToLoopStart() async {
    if (_isSeeking || _state.loopStartMs == null) return;
    await seek(Duration(milliseconds: _state.loopStartMs!));
    if (!_state.isPlaying && _state.loopMode != LoopMode.none) {
      await play();
    }
  }

  /// 零延迟播放本地预渲染单词/单句发音（`tts/v_xxx.opus` / `tts/l_xxx.opus`）。
  /// 播音时自动压低（或暂停）主音乐，播完自然恢复。
  Future<void> playTts(String? absFilePath) async {
    if (absFilePath == null || absFilePath.trim().isEmpty) return;
    if (!File(absFilePath).existsSync()) return;

    _ttsSafetyTimer?.cancel();
    if (!_state.isTtsPlaying) {
      _wasPlayingBeforeTts = _state.isPlaying;
      await _applyDuckOrPauseForTts();
    }

    _state = _state.copyWith(isTtsPlaying: true);
    notifyListeners();

    await _ttsDriver.setVolume(100.0);
    await _ttsDriver.open(absFilePath, play: true);

    // 兜底定时器：防止极端情况下 completed 事件未触发导致主音乐一直静音
    _ttsSafetyTimer = Timer(const Duration(seconds: 15), () {
      if (_state.isTtsPlaying) {
        unawaited(_restoreAfterTts());
      }
    });
  }

  Future<void> _applyDuckOrPauseForTts() async {
    if (!_state.isReady) return;
    if (_state.pauseMainOnTts) {
      if (_state.isPlaying) {
        await pause();
      }
    } else {
      _isDucked = true;
      if (_state.isDualTrack) {
        await Future.wait([
          _vocalsDriver.setVolume(_effectiveVolume(_state.vocalsVolume)),
          _instDriver.setVolume(_effectiveVolume(_state.instrumentalVolume)),
        ]);
      } else {
        await _instDriver.setVolume(_effectiveVolume(_state.masterVolume));
      }
    }
  }

  Future<void> _restoreAfterTts() async {
    _ttsSafetyTimer?.cancel();
    if (!_state.isTtsPlaying) return;

    _isDucked = false;
    _state = _state.copyWith(isTtsPlaying: false);

    if (_state.isReady) {
      if (_state.pauseMainOnTts) {
        if (_wasPlayingBeforeTts) {
          await play();
        }
      } else {
        if (_state.isDualTrack) {
          await Future.wait([
            _vocalsDriver.setVolume(_state.vocalsVolume),
            _instDriver.setVolume(_state.instrumentalVolume),
          ]);
        } else {
          await _instDriver.setVolume(_state.masterVolume);
        }
      }
    }
    _wasPlayingBeforeTts = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _driftWatchdogTimer?.cancel();
    _loopWatchdogTimer?.cancel();
    _ttsSafetyTimer?.cancel();
    unawaited(_posSub?.cancel());
    unawaited(_durSub?.cancel());
    unawaited(_playingSub?.cancel());
    unawaited(_completedSub?.cancel());
    unawaited(_ttsCompletedSub?.cancel());
    unawaited(_instDriver.dispose());
    unawaited(_vocalsDriver.dispose());
    unawaited(_ttsDriver.dispose());
    super.dispose();
  }
}
