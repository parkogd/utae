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
  Stream<String> get errorStream => const Stream<String>.empty();

  Future<void> open(String filePath, {bool play = false});
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume); // 0.0 ~ 100.0
  Future<void> setRate(double rate); // 0.5 ~ 1.5
  Future<void> setPitch(double pitch); // 固定 1.0（仅原调保调变速）

  /// 统一应用保调变速（0.5x ~ 1.5x）：固定开启 `audio-pitch-correction = 'yes'` 与 `setPitch(1.0)`。
  Future<void> setPlaybackSpeed(double speed);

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
        ) {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      unawaited(
        platform
            .setProperty('audio-fallback-to-null', 'yes')
            .catchError((_) {}),
      );
    }
  }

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
  Stream<String> get errorStream => _player.stream.error;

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
  Future<void> setPlaybackSpeed(double speed) async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      try {
        await platform.setProperty('audio-pitch-correction', 'yes');
      } catch (e) {
        debugPrint('[UtaeAudio] 设置 audio-pitch-correction 失败（已忽略）: $e');
      }
    }
    await _player.setPitch(1.0);
    await _player.setRate(speed);
  }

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

  final LoopMode loopMode;
  final int preRollMs; // 默认 400ms
  final int? loopStartMs;
  final int? loopEndMs;
  final int? loopLineIndex;
  final int? abStartLineIndex;
  final int? abEndLineIndex;

  final bool isTtsPlaying;
  final bool pauseMainOnTts;
  final bool resumeMainAfterTts;
  final String? audioOutputWarning;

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
    this.loopMode = LoopMode.none,
    this.preRollMs = 400,
    this.loopStartMs,
    this.loopEndMs,
    this.loopLineIndex,
    this.abStartLineIndex,
    this.abEndLineIndex,
    this.isTtsPlaying = false,
    this.pauseMainOnTts = true,
    this.resumeMainAfterTts = false,
    this.audioOutputWarning,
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
    bool? resumeMainAfterTts,
    String? audioOutputWarning,
    bool clearAudioOutputWarning = false,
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
      resumeMainAfterTts: resumeMainAfterTts ?? this.resumeMainAfterTts,
      audioOutputWarning: clearAudioOutputWarning
          ? null
          : (audioOutputWarning ?? this.audioOutputWarning),
    );
  }
}

/// Utae 专业练唱音频引擎：
/// - 双 Player 主从同步（`_instPlayer` 为主时钟，`_vocalsPlayer` 为从时钟），均启用 `pitch: true`；
/// - 独立轻量 `_ttsPlayer` 零延迟播本地预渲染 `.opus` 词句发音，带自动闪避（Ducking）与恢复；
/// - 加载音轨严格采用 `open(..., play: false)` 并等待双轨就绪后再同步起播，防止冷启动错位；
/// - 播放期间严禁通过高频 `setRate` 微调追赶（避免开启变调/变速时打断缓冲产生电流卡顿），
///   仅在起播/Seek/循环回跳时精确对齐，以及 `|delta| > 120ms` 且距上次纠偏超 `3000ms` 时执行一次 seek 纠偏。
class AudioEngine extends ChangeNotifier {
  static const double minSpeed = 0.5;
  static const double maxSpeed = 1.5;

  // 漂移纠偏阈值与冷却间隔：仅大幅漂移（> 120ms）且间隔 > 3000ms 才执行一次 seek 纠偏
  static const int hardResyncThresholdMs = 120;
  static const Duration hardResyncCooldown = Duration(milliseconds: 3000);
  static const Duration speedDebounceDuration = Duration(milliseconds: 150);
  static const Duration defaultFilterSwitchSettleDelay =
      Duration(milliseconds: 60);
  static const double _duckVolumeFactor = 0.15;

  late final AudioTrackDriver _instDriver;
  late final AudioTrackDriver _vocalsDriver;
  late final AudioTrackDriver _ttsDriver;
  final Duration _filterSwitchSettleDelay;

  AudioEngineState _state = const AudioEngineState();
  AudioEngineState get state => _state;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<bool>? _ttsCompletedSub;
  StreamSubscription<String>? _instErrorSub;
  StreamSubscription<String>? _vocalsErrorSub;

  Timer? _driftWatchdogTimer;
  Timer? _loopWatchdogTimer;
  Timer? _ttsSafetyTimer;
  Timer? _speedDebounceTimer;

  bool _isSeeking = false;
  bool _isJumpingLoop = false;
  DateTime _lastHardResyncAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _wasPlayingBeforeTts = false;
  bool _isDucked = false;
  bool _disposed = false;

  final StreamController<int> _loopCycleController =
      StreamController<int>.broadcast();
  int _loopCycleCount = 0;

  /// 单句或 A-B 区间循环每次回跳起点后广播当前累计完成的循环遍数（只读流）。
  Stream<int> get loopCycleStream => _loopCycleController.stream;

  AudioEngine({
    AudioTrackDriver? instDriver,
    AudioTrackDriver? vocalsDriver,
    AudioTrackDriver? ttsDriver,
    Duration filterSwitchSettleDelay = defaultFilterSwitchSettleDelay,
  }) : _filterSwitchSettleDelay = filterSwitchSettleDelay {
    _instDriver = instDriver ?? MediaKitTrackDriver(enablePitch: true);
    _vocalsDriver = vocalsDriver ?? MediaKitTrackDriver(enablePitch: true);
    _ttsDriver = ttsDriver ?? MediaKitTrackDriver(enablePitch: true);
    _bindStreams();
  }

  void _bindStreams() {
    _posSub = _instDriver.positionStream.listen((pos) {
      if (_disposed || _isSeeking || _isJumpingLoop) return;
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

    _instErrorSub = _instDriver.errorStream.listen(_handleDriverError);
    _vocalsErrorSub = _vocalsDriver.errorStream.listen(_handleDriverError);
  }

  static const List<String> _audioDeviceErrorPatterns = <String>[
    'audio device',
    'no playback device',
    'wasapi',
    'ao=',
    'could not open/initialize audio',
    'cannot open audio',
  ];

  void _handleDriverError(String message) {
    if (_disposed || _state.audioOutputWarning != null) return;
    final lower = message.toLowerCase();
    final matched = _audioDeviceErrorPatterns.any(lower.contains);
    if (!matched) return;
    _state = _state.copyWith(
      audioOutputWarning:
          '未检测到可用音频输出设备，当前为静音推进（请检查耳机/扬声器或虚拟机音频设置）',
    );
    notifyListeners();
  }

  /// 加载歌曲音轨（严格使用 `open(..., play: false)` 并等待准备就绪）。
  Future<void> loadSong({
    required String audioMode,
    required String? vocalsPath,
    required String? instrumentalPath,
    required String? originalPath,
    double initialSpeed = 1.0,
    Duration readyTimeout = const Duration(seconds: 4),
  }) async {
    await stop();
    _loopCycleCount = 0;
    final isSingle = audioMode == 'single';
    final clampedSpeed = initialSpeed.clamp(minSpeed, maxSpeed);

    _state = AudioEngineState(
      isReady: false,
      audioMode: isSingle ? 'single' : 'dual',
      speed: clampedSpeed,
      preRollMs: _state.preRollMs,
      pauseMainOnTts: _state.pauseMainOnTts,
      resumeMainAfterTts: _state.resumeMainAfterTts,
    ).copyWith(clearAudioOutputWarning: true);
    notifyListeners();

    if (isSingle) {
      if (originalPath == null || originalPath.isEmpty) {
        throw ArgumentError('单轨模式缺少 original.opus 路径');
      }
      await _instDriver.open(originalPath, play: false);
      await _waitForTrackReady(_instDriver, readyTimeout);
      await _instDriver.setVolume(_state.masterVolume);
      await _instDriver.setPlaybackSpeed(clampedSpeed);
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
        _instDriver.setPlaybackSpeed(clampedSpeed),
        _vocalsDriver.setPlaybackSpeed(clampedSpeed),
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

    // 低打扰漂移监测：平时让双轨自然同速播放，仅在 |delta| > 120ms 且间隔 > 3000ms 时 seek 纠偏
    _driftWatchdogTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => unawaited(_monitorDualTrackDrift()),
    );

    // 25ms 高频循环边界兜底，配合单句循环提前回弹避免串入下一句开头
    _loopWatchdogTimer = Timer.periodic(
      const Duration(milliseconds: 25),
      (_) {
        if (_state.isPlaying && _state.loopMode != LoopMode.none) {
          _checkLoopBoundary(_instDriver.position);
        }
      },
    );
  }

  /// 仅供单元测试主动触发一次漂移检测。
  @visibleForTesting
  Future<void> checkDriftNowForTest({DateTime? now}) =>
      _monitorDualTrackDrift(nowOverride: now);

  Future<void> _monitorDualTrackDrift({DateTime? nowOverride}) async {
    if (_disposed || !_state.isReady || !_state.isDualTrack) return;
    if (!_state.isPlaying || _isSeeking || _isJumpingLoop) return;

    final instPos = _instDriver.position;
    final vocalsPos = _vocalsDriver.position;
    final absDelta = (vocalsPos.inMilliseconds - instPos.inMilliseconds).abs();
    final now = nowOverride ?? DateTime.now();

    // 仅在严重漂移（|delta| > 120ms）且距上次纠偏超过 3000ms 时执行一次 seek 纠偏
    if (absDelta > hardResyncThresholdMs &&
        now.difference(_lastHardResyncAt) >= hardResyncCooldown) {
      _lastHardResyncAt = now;
      final sw = Stopwatch()..start();
      // 按当前倍速估算单次异步 seek 期间伴奏轨前进量，降低长时纠偏残差
      final preCompMs = (25 * _state.speed).round().clamp(15, 40);
      await _vocalsDriver.seek(instPos + Duration(milliseconds: preCompMs));
      sw.stop();
      if (sw.elapsedMilliseconds > preCompMs + 60 && !_disposed) {
        debugPrint(
          '[UtaeAudio] 双轨硬纠偏耗时较长: ${sw.elapsedMilliseconds}ms (delta=${absDelta}ms)',
        );
      }
    }
  }

  Future<void> play() async {
    if (!_state.isReady) return;
    if (_state.isDualTrack) {
      // 起播前若双轨位置有偏差，先将人声轨精确对齐伴奏轨
      final instPos = _instDriver.position;
      final vocalsPos = _vocalsDriver.position;
      if ((vocalsPos.inMilliseconds - instPos.inMilliseconds).abs() > 20) {
        await _vocalsDriver.seek(instPos);
      }
      _lastHardResyncAt = DateTime.now();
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
    _speedDebounceTimer?.cancel();
    _loopCycleCount = 0;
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
        await Future.wait([
          _instDriver.seek(safeTarget),
          _vocalsDriver.seek(safeTarget),
        ]);
        _lastHardResyncAt = DateTime.now();
        if (resumeAfter) {
          await Future.wait([_instDriver.play(), _vocalsDriver.play()]);
        }
      } else {
        await _instDriver.seek(safeTarget);
      }
      if (!_disposed) {
        _state = _state.copyWith(position: safeTarget);
        notifyListeners();
      }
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

  /// 原子重同步双轨（用于变速切换时消除双轨缓冲延迟差导致的相位错位与重音/回声）。
  Future<void> _resyncDualTracksAtomically({
    Future<void> Function()? beforeResync,
  }) async {
    if (_disposed || !_state.isReady || !_state.isDualTrack) {
      if (beforeResync != null) {
        await beforeResync();
      }
      return;
    }

    final resumeAfter = _state.isPlaying;
    _isSeeking = true;
    try {
      if (resumeAfter) {
        await Future.wait([_instDriver.pause(), _vocalsDriver.pause()]);
      }
      if (beforeResync != null) {
        await beforeResync();
      }
      if (resumeAfter) {
        final pos = _instDriver.position;
        await Future.wait([
          _instDriver.seek(pos),
          _vocalsDriver.seek(pos),
        ]);
        if (_filterSwitchSettleDelay > Duration.zero) {
          await Future<void>.delayed(_filterSwitchSettleDelay);
        }
        _lastHardResyncAt = DateTime.now();
        if (!_disposed) {
          await Future.wait([_instDriver.play(), _vocalsDriver.play()]);
        }
      }
    } finally {
      _isSeeking = false;
    }
  }

  Future<void> _applySpeedToDrivers(double speed) async {
    if (_disposed || !_state.isReady) return;
    if (_state.isDualTrack) {
      await _resyncDualTracksAtomically(
        beforeResync: () => Future.wait([
          _instDriver.setPlaybackSpeed(speed),
          _vocalsDriver.setPlaybackSpeed(speed),
        ]),
      );
    } else {
      await _instDriver.setPlaybackSpeed(speed);
    }
  }

  /// 设置保调变速（0.5x ~ 1.5x）。
  /// [debounce] 为 true 时对连续拖动滑块做 150ms 防抖，避免高频重建音频缓冲引发卡顿。
  Future<void> setSpeed(double speed, {bool debounce = false}) async {
    final clamped =
        double.parse(speed.clamp(minSpeed, maxSpeed).toStringAsFixed(2));
    _state = _state.copyWith(speed: clamped);
    notifyListeners();

    _speedDebounceTimer?.cancel();
    if (debounce) {
      _speedDebounceTimer = Timer(speedDebounceDuration, () {
        if (_disposed) return;
        unawaited(_applySpeedToDrivers(_state.speed));
      });
      return;
    }

    await _applySpeedToDrivers(clamped);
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

  void setResumeMainAfterTts(bool value) {
    _state = _state.copyWith(resumeMainAfterTts: value);
    notifyListeners();
  }

  /// 开启单句循环（自动叠加 preRollMs 吸气缓冲，且在提供 [prevLineEndMs] 时绝不侵入上一句尾音）并立即跳转起播。
  Future<void> startSingleLineLoop({
    required int lineIndex,
    required int effectiveStartMs,
    required int effectiveEndMs,
    int? prevLineEndMs,
    bool autoPlay = true,
  }) async {
    _loopCycleCount = 0;
    final int startWithPreRoll;
    if (prevLineEndMs != null) {
      final safeFloor = prevLineEndMs <= effectiveStartMs
          ? math.min(effectiveStartMs, prevLineEndMs + 20)
          : effectiveStartMs;
      startWithPreRoll =
          math.max(safeFloor, math.max(0, effectiveStartMs - _state.preRollMs));
    } else {
      startWithPreRoll = math.max(0, effectiveStartMs - _state.preRollMs);
    }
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
    _loopCycleCount = 0;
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
    _loopCycleCount = 0;
    _state = _state.copyWith(
      loopMode: LoopMode.none,
      clearLoopBounds: true,
      clearLoopLine: true,
      clearAbRange: true,
    );
    notifyListeners();
  }

  void _checkLoopBoundary(Duration pos) {
    if (_isSeeking || _isJumpingLoop || _state.loopMode == LoopMode.none) {
      return;
    }
    final endMs = _state.loopEndMs;
    final startMs = _state.loopStartMs;
    if (endMs == null || startMs == null) return;
    final leadMs =
        (_state.loopMode == LoopMode.singleLine && (endMs - startMs) >= 350)
            ? (60 * _state.speed).round().clamp(45, 110)
            : 0;
    if (pos.inMilliseconds >= endMs - leadMs) {
      unawaited(_jumpToLoopStart());
    }
  }

  Future<void> _jumpToLoopStart() async {
    final loopStartMs = _state.loopStartMs;
    if (_isSeeking || _isJumpingLoop || loopStartMs == null) return;
    _isJumpingLoop = true;
    try {
      await seek(Duration(milliseconds: loopStartMs));
      if (!_disposed) {
        ++_loopCycleCount;
        _loopCycleController.add(_loopCycleCount);
      }
      if (!_disposed && !_state.isPlaying && _state.loopMode != LoopMode.none) {
        await play();
      }
    } finally {
      _isJumpingLoop = false;
    }
  }

  /// 零延迟播放本地预渲染单词/单句发音（`tts/t_xxx.opus` / `tts/v_xxx.opus` / `tts/l_xxx.opus`）。
  /// 支持自定义播放倍率 [rate]（如精读抽屉切换 0.8x / 1.0x，兼容旧歌包慢速精听）；
  /// 播音时自动压低（或暂停）主音乐，播完自然恢复。
  Future<void> playTts(String? absFilePath, {double rate = 1.0}) async {
    if (absFilePath == null || absFilePath.trim().isEmpty) return;
    if (!File(absFilePath).existsSync()) return;

    final clampedRate = rate.clamp(0.5, 1.5);
    _ttsSafetyTimer?.cancel();
    if (!_state.isTtsPlaying) {
      _wasPlayingBeforeTts = _state.isPlaying;
      await _applyDuckOrPauseForTts();
    }

    _state = _state.copyWith(isTtsPlaying: true);
    notifyListeners();

    await _ttsDriver.setVolume(100.0);
    await _ttsDriver.setPlaybackSpeed(clampedRate);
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
        if (_wasPlayingBeforeTts && _state.resumeMainAfterTts) {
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
    _speedDebounceTimer?.cancel();
    unawaited(_posSub?.cancel());
    unawaited(_durSub?.cancel());
    unawaited(_playingSub?.cancel());
    unawaited(_completedSub?.cancel());
    unawaited(_ttsCompletedSub?.cancel());
    unawaited(_instErrorSub?.cancel());
    unawaited(_vocalsErrorSub?.cancel());
    unawaited(_instDriver.dispose());
    unawaited(_vocalsDriver.dispose());
    unawaited(_ttsDriver.dispose());
    unawaited(_loopCycleController.close());
    super.dispose();
  }
}
