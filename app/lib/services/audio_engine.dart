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

  /// 当前是否正成功运行在 rubberband 保真滤镜模式（供 UI 展示「原声保真」或「基础变调」）。
  bool get isRubberbandActive;

  /// 统一应用变速与升降调：
  /// - `speed == 1.0 && pitchSemitones == 0`：直通原声，清空多余滤镜；
  /// - 优先尝试 `rubberband`（人声轨 `formant=preserved:engine=finer`，伴奏轨 `formant=shifted:engine=finer`），
  ///   不支持时自动安全回退到 `scaletempo2` + `setPitch`。
  Future<void> setTimePitch({
    required double speed,
    required int pitchSemitones,
    bool preserveFormant = false,
  });

  Future<void> dispose();
}

/// 基于 media_kit (libmpv) 的真实音频轨驱动实现。
class MediaKitTrackDriver implements AudioTrackDriver {
  final Player _player;
  final VoidCallback? onFilterFallback;
  StreamSubscription<PlayerLog>? _logSub;
  StreamSubscription<String>? _errorSub;

  bool _rubberbandUnsupported = false;
  bool _rubberbandFinerUnsupported = false;
  bool _rubberbandActive = false;
  bool _fallingBack = false;
  double _lastSpeed = 1.0;
  int _lastPitchSemitones = 0;
  bool _lastPreserveFormant = false;

  /// 构造 libmpv rubberband 滤镜参数：
  /// - 人声轨（`preserveFormant == true`）：`formant=preserved` 保留共振峰避免变男声/娃娃音；
  /// - 伴奏轨（`preserveFormant == false`）：`formant=shifted` 保持乐器清脆自然且与人声轨滤镜延迟一致；
  /// - `useFinerEngine == true`：启用 Rubber Band R3 的 `engine=finer` 高精引擎，旧版不支持时自动降级。
  static String buildRubberbandFilter(
    double pitchFactor, {
    bool preserveFormant = true,
    bool useFinerEngine = true,
  }) {
    final formant = preserveFormant ? 'preserved' : 'shifted';
    final base =
        'rubberband=pitch-scale=${pitchFactor.toStringAsFixed(6)}:formant=$formant';
    return useFinerEngine ? '$base:engine=finer' : base;
  }

  MediaKitTrackDriver({
    bool enablePitch = true,
    this.onFilterFallback,
  }) : _player = Player(
          configuration: PlayerConfiguration(
            pitch: enablePitch,
          ),
        ) {
    _logSub = _player.stream.log.listen(_handlePlayerLog);
    _errorSub = _player.stream.error.listen(_handlePlayerError);
  }

  @override
  bool get isRubberbandActive => _rubberbandActive && !_rubberbandUnsupported;

  void _handlePlayerLog(PlayerLog log) {
    if (!_rubberbandActive || _rubberbandUnsupported) return;
    final text = '${log.prefix} ${log.text}'.toLowerCase();
    if (!text.contains('rubberband')) return;

    // 若仅是旧版 librubberband 不识别 engine=finer 参数，降级到基础 rubberband 仍保留 formant=preserved
    if (!_rubberbandFinerUnsupported &&
        (text.contains('engine') || text.contains('finer') || text.contains('option'))) {
      _rubberbandFinerUnsupported = true;
      debugPrint(
        '[UtaeAudio] 当前 libmpv rubberband 不支持 engine=finer，降级为标准 rubberband: ${log.text}',
      );
      unawaited(
        setTimePitch(
          speed: _lastSpeed,
          pitchSemitones: _lastPitchSemitones,
          preserveFormant: _lastPreserveFormant,
        ),
      );
      return;
    }

    final isFilterError = log.level == 'error' ||
        log.level == 'fatal' ||
        log.level == 'warn' ||
        text.contains('not found') ||
        text.contains('no such') ||
        text.contains('cannot') ||
        text.contains('failed') ||
        text.contains("couldn't") ||
        text.contains('disabling');
    if (isFilterError) {
      _triggerRubberbandFallback('${log.level}: ${log.prefix} ${log.text}');
    }
  }

  void _handlePlayerError(String error) {
    if (!_rubberbandActive || _rubberbandUnsupported) return;
    final lower = error.toLowerCase();
    if (lower.contains('rubberband')) {
      _triggerRubberbandFallback(error);
    }
  }

  void _triggerRubberbandFallback(String reason) {
    if (_rubberbandUnsupported || _fallingBack) return;
    _rubberbandUnsupported = true;
    _rubberbandActive = false;
    _fallingBack = true;
    debugPrint(
      '[UtaeAudio] 当前 libmpv 不支持 rubberband，自动安全回退到 scaletempo2 + setPitch ($reason)',
    );
    unawaited(
      _applyScaletempoFallback(
        speed: _lastSpeed,
        pitchFactor: AudioEngine.semitonesToPitchFactor(_lastPitchSemitones),
      ).whenComplete(() {
        _fallingBack = false;
        onFilterFallback?.call();
      }),
    );
  }

  Future<void> _setNativePropertySafe(String key, String value) async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      await platform.setProperty(key, value);
    }
  }

  Future<void> _applyScaletempoFallback({
    required double speed,
    required double pitchFactor,
  }) async {
    _rubberbandActive = false;
    final platform = _player.platform;
    if (platform is NativePlayer) {
      try {
        await platform.setProperty('audio-pitch-correction', 'yes');
        await platform.setProperty('af', 'scaletempo2');
      } catch (e) {
        debugPrint('[UtaeAudio] 设置 scaletempo2 失败，改用默认 setPitch 管线: $e');
      }
    }
    await _player.setRate(speed);
    await _player.setPitch(pitchFactor);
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
  Future<void> setTimePitch({
    required double speed,
    required int pitchSemitones,
    bool preserveFormant = false,
  }) async {
    _lastSpeed = speed;
    _lastPitchSemitones = pitchSemitones;
    _lastPreserveFormant = preserveFormant;
    final isPassthrough =
        (speed - 1.0).abs() < 0.001 && pitchSemitones == 0;

    // 1. 原速原调：保持直通原声，不叠加多余音频滤镜
    if (isPassthrough) {
      _rubberbandActive = false;
      await _player.setPitch(1.0);
      await _player.setRate(1.0);
      try {
        await _setNativePropertySafe('af', '');
        await _setNativePropertySafe('audio-pitch-correction', 'no');
      } catch (e) {
        debugPrint('[UtaeAudio] 清空直通音频滤镜失败（已忽略）: $e');
      }
      return;
    }

    final pitchFactor = AudioEngine.semitonesToPitchFactor(pitchSemitones);

    // 2. 人声轨与伴奏轨同步使用 rubberband（人声 formant=preserved，伴奏 formant=shifted），
    //    保证双轨滤镜延迟一致、不产生重音，且明确 setPitch(1.0) 防止二次叠加变调。
    if (!_rubberbandUnsupported && _player.platform is NativePlayer) {
      final native = _player.platform as NativePlayer;
      try {
        await _player.setPitch(1.0);
        await native.setProperty('audio-pitch-correction', 'yes');
        final filter = buildRubberbandFilter(
          pitchFactor,
          preserveFormant: preserveFormant,
          useFinerEngine: !_rubberbandFinerUnsupported,
        );
        try {
          await native.setProperty('af', filter);
        } catch (e) {
          if (!_rubberbandFinerUnsupported) {
            _rubberbandFinerUnsupported = true;
            debugPrint(
              '[UtaeAudio] rubberband engine=finer 不可用，自动降级为标准 rubberband: $e',
            );
            await native.setProperty(
              'af',
              buildRubberbandFilter(
                pitchFactor,
                preserveFormant: preserveFormant,
                useFinerEngine: false,
              ),
            );
          } else {
            rethrow;
          }
        }
        await _player.setRate(speed);
        _rubberbandActive = true;
        return;
      } catch (e) {
        _rubberbandUnsupported = true;
        _rubberbandActive = false;
        debugPrint(
          '[UtaeAudio] rubberband 滤镜配置失败，自动回退到 scaletempo2 + setPitch: $e',
        );
      }
    }

    // 3. 不支持 rubberband 的平台（如 Android 默认 LGPL libmpv）：安全回退到 scaletempo2 + setPitch
    await _applyScaletempoFallback(speed: speed, pitchFactor: pitchFactor);
  }

  @override
  Future<void> dispose() async {
    await _logSub?.cancel();
    await _errorSub?.cancel();
    await _player.dispose();
  }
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
  final bool isFormantPreservedActive; // 当前是否成功跑在 rubberband 共振峰保真模式
  final bool pitchInstrumentalOnly; // 仅升降伴奏轨（双轨 KTV 练唱时避开人声变色）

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
    this.isFormantPreservedActive = false,
    this.pitchInstrumentalOnly = false,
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
    bool? isFormantPreservedActive,
    bool? pitchInstrumentalOnly,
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
      isFormantPreservedActive:
          isFormantPreservedActive ?? this.isFormantPreservedActive,
      pitchInstrumentalOnly:
          pitchInstrumentalOnly ?? this.pitchInstrumentalOnly,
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
/// - 播放期间严禁通过高频 `setRate` 微调追赶（避免开启变调/变速时打断缓冲产生电流卡顿），
///   仅在起播/Seek/循环回跳时精确对齐，以及 `|delta| > 120ms` 且距上次纠偏超 `3000ms` 时执行一次 seek 纠偏。
class AudioEngine extends ChangeNotifier {
  static const double minSpeed = 0.5;
  static const double maxSpeed = 1.5;
  static const int minSemitones = -6;
  static const int maxSemitones = 6;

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

  /// 只读保真状态：当前是否正成功运行在 rubberband 共振峰保真模式。
  bool get isFormantPreservedActive => _state.isFormantPreservedActive;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<bool>? _ttsCompletedSub;

  Timer? _driftWatchdogTimer;
  Timer? _loopWatchdogTimer;
  Timer? _ttsSafetyTimer;
  Timer? _speedDebounceTimer;

  bool _isSeeking = false;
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
    Duration filterSwitchSettleDelay = defaultFilterSwitchSettleDelay,
  }) : _filterSwitchSettleDelay = filterSwitchSettleDelay {
    _instDriver = instDriver ??
        MediaKitTrackDriver(
          enablePitch: true,
          onFilterFallback: _handleVocalsFilterFallback,
        );
    _vocalsDriver = vocalsDriver ??
        MediaKitTrackDriver(
          enablePitch: true,
          onFilterFallback: _handleVocalsFilterFallback,
        );
    _ttsDriver = ttsDriver ?? MediaKitTrackDriver(enablePitch: true);
    _bindStreams();
  }

  void _handleVocalsFilterFallback() {
    if (_disposed || !_state.isReady) return;
    _state = _state.copyWith(isFormantPreservedActive: false);
    notifyListeners();
    if (_state.isDualTrack && _state.isPlaying && !_isSeeking) {
      unawaited(_resyncDualTracksAtomically());
    }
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
      await _instDriver.setTimePitch(
        speed: clampedSpeed,
        pitchSemitones: clampedSemi,
        preserveFormant: true,
      );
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
        _instDriver.setTimePitch(
          speed: clampedSpeed,
          pitchSemitones: clampedSemi,
          preserveFormant: false,
        ),
        _vocalsDriver.setTimePitch(
          speed: clampedSpeed,
          pitchSemitones: clampedSemi,
          preserveFormant: true,
        ),
      ]);
    }

    _state = _state.copyWith(
      isReady: true,
      duration: _instDriver.duration,
      position: Duration.zero,
      isFormantPreservedActive: _computeFormantPreservedActive(),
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

  /// 仅供单元测试主动触发一次漂移检测。
  @visibleForTesting
  Future<void> checkDriftNowForTest({DateTime? now}) =>
      _monitorDualTrackDrift(nowOverride: now);

  Future<void> _monitorDualTrackDrift({DateTime? nowOverride}) async {
    if (_disposed || !_state.isReady || !_state.isDualTrack) return;
    if (!_state.isPlaying || _isSeeking) return;

    final instPos = _instDriver.position;
    final vocalsPos = _vocalsDriver.position;
    final absDelta = (vocalsPos.inMilliseconds - instPos.inMilliseconds).abs();
    final now = nowOverride ?? DateTime.now();

    // 仅在严重漂移（|delta| > 120ms）且距上次纠偏超过 3000ms 时执行一次 seek 纠偏
    if (absDelta > hardResyncThresholdMs &&
        now.difference(_lastHardResyncAt) >= hardResyncCooldown) {
      _lastHardResyncAt = now;
      final target = instPos + const Duration(milliseconds: 15);
      await _vocalsDriver.seek(target);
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

  /// 原子重同步双轨（用于滤镜切换或 rubberband 异步回退后消除相位差与重音/回声）。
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

  bool _computeFormantPreservedActive() {
    if (_state.isDualTrack) {
      return _vocalsDriver.isRubberbandActive;
    }
    return _instDriver.isRubberbandActive;
  }

  Future<void> _applyTimePitchToDrivers(double speed, int pitchSemitones) async {
    if (_disposed || !_state.isReady) return;
    if (_state.isDualTrack) {
      final vocalsSemitones =
          _state.pitchInstrumentalOnly ? 0 : pitchSemitones;
      await _resyncDualTracksAtomically(
        beforeResync: () => Future.wait([
          _instDriver.setTimePitch(
            speed: speed,
            pitchSemitones: pitchSemitones,
            preserveFormant: false,
          ),
          _vocalsDriver.setTimePitch(
            speed: speed,
            pitchSemitones: vocalsSemitones,
            preserveFormant: true,
          ),
        ]),
      );
    } else {
      await _instDriver.setTimePitch(
        speed: speed,
        pitchSemitones: pitchSemitones,
        preserveFormant: true,
      );
    }
    if (!_disposed) {
      _state = _state.copyWith(
        isFormantPreservedActive: _computeFormantPreservedActive(),
      );
      notifyListeners();
    }
  }

  /// 开启或关闭「仅升降伴奏」模式（双轨 KTV 练唱时避开基础变调下的人声变色）。
  Future<void> setPitchInstrumentalOnly(bool value) async {
    if (_state.pitchInstrumentalOnly == value) return;
    _state = _state.copyWith(pitchInstrumentalOnly: value);
    notifyListeners();
    if (_state.isReady && _state.isDualTrack) {
      await _applyTimePitchToDrivers(_state.speed, _state.pitchSemitones);
    }
  }

  /// 设置保调变速（0.5x ~ 1.5x）。
  /// [debounce] 为 true 时对连续拖动滑块做 150ms 防抖，避免高频重建滤镜引发卡顿。
  Future<void> setSpeed(double speed, {bool debounce = false}) async {
    final clamped =
        double.parse(speed.clamp(minSpeed, maxSpeed).toStringAsFixed(2));
    _state = _state.copyWith(speed: clamped);
    notifyListeners();

    _speedDebounceTimer?.cancel();
    if (debounce) {
      _speedDebounceTimer = Timer(speedDebounceDuration, () {
        if (_disposed) return;
        unawaited(_applyTimePitchToDrivers(_state.speed, _state.pitchSemitones));
      });
      return;
    }

    await _applyTimePitchToDrivers(clamped, _state.pitchSemitones);
  }

  /// 设置无损升降调（-6 ~ +6 半音）。
  Future<void> setPitchSemitones(int semitones) async {
    final clamped = semitones.clamp(minSemitones, maxSemitones);
    _state = _state.copyWith(pitchSemitones: clamped);
    notifyListeners();
    _speedDebounceTimer?.cancel();
    await _applyTimePitchToDrivers(_state.speed, clamped);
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
    await _ttsDriver.setTimePitch(
      speed: clampedRate,
      pitchSemitones: 0,
      preserveFormant: true,
    );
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
    _speedDebounceTimer?.cancel();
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
