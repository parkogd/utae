import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:utae/services/audio_engine.dart';

class _MockTrackDriver implements AudioTrackDriver {
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;

  double lastVolume = 100;
  double lastRate = 1.0;
  double lastPitch = 1.0;
  String? lastAudioPitchCorrection;
  int setRateCallCount = 0;
  int setPlaybackSpeedCallCount = 0;
  int pauseCount = 0;
  int playCount = 0;
  String? openedPath;
  bool? lastOpenPlayFlag;
  int seekCount = 0;
  Completer<void>? seekGate;

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _playCtrl = StreamController<bool>.broadcast();
  final _compCtrl = StreamController<bool>.broadcast();
  final _errCtrl = StreamController<String>.broadcast();

  @override
  Duration get position => _position;
  @override
  Duration get duration => _duration;
  @override
  bool get playing => _playing;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;
  @override
  Stream<Duration> get durationStream => _durCtrl.stream;
  @override
  Stream<bool> get playingStream => _playCtrl.stream;
  @override
  Stream<bool> get completedStream => _compCtrl.stream;
  @override
  Stream<String> get errorStream => _errCtrl.stream;

  void emitPosition(Duration p) {
    _position = p;
    _posCtrl.add(p);
  }

  void emitError(String message) {
    _errCtrl.add(message);
  }

  void emitCompleted() {
    _playing = false;
    _playCtrl.add(false);
    _compCtrl.add(true);
  }

  @override
  Future<void> open(String filePath, {bool play = false}) async {
    openedPath = filePath;
    lastOpenPlayFlag = play;
    _duration = const Duration(minutes: 3);
    _durCtrl.add(_duration);
    _playing = play;
    _playCtrl.add(play);
  }

  @override
  Future<void> play() async {
    playCount++;
    _playing = true;
    _playCtrl.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    _playing = false;
    _playCtrl.add(false);
  }

  @override
  Future<void> stop() async {
    _playing = false;
    _position = Duration.zero;
    _playCtrl.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    final gate = seekGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    seekCount++;
    _position = position;
    _posCtrl.add(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    lastVolume = volume;
  }

  @override
  Future<void> setRate(double rate) async {
    setRateCallCount++;
    lastRate = rate;
  }

  @override
  Future<void> setPitch(double pitch) async {
    lastPitch = pitch;
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    setPlaybackSpeedCallCount++;
    lastAudioPitchCorrection = 'yes';
    lastPitch = 1.0;
    lastRate = speed;
  }

  @override
  Future<void> dispose() async {
    await _posCtrl.close();
    await _durCtrl.close();
    await _playCtrl.close();
    await _compCtrl.close();
    await _errCtrl.close();
  }
}

void main() {
  group('AudioEngine 双轨/单轨状态机测试', () {
    late _MockTrackDriver inst;
    late _MockTrackDriver vocals;
    late _MockTrackDriver tts;
    late AudioEngine engine;

    setUp(() {
      inst = _MockTrackDriver();
      vocals = _MockTrackDriver();
      tts = _MockTrackDriver();
      engine = AudioEngine(
        instDriver: inst,
        vocalsDriver: vocals,
        ttsDriver: tts,
      );
    });

    tearDown(() {
      engine.dispose();
    });

    test('双轨加载严格使用 play:false、开启保调变速并支持四套混音预设', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/vocals.opus',
        instrumentalPath: '/tmp/instrumental.opus',
        originalPath: null,
        initialSpeed: 0.85,
      );

      expect(engine.state.isReady, isTrue);
      expect(engine.state.isDualTrack, isTrue);
      expect(inst.lastOpenPlayFlag, isFalse);
      expect(vocals.lastOpenPlayFlag, isFalse);
      expect(inst.lastRate, closeTo(0.85, 0.001));
      expect(vocals.lastRate, closeTo(0.85, 0.001));
      expect(inst.lastAudioPitchCorrection, 'yes');
      expect(vocals.lastAudioPitchCorrection, 'yes');
      expect(inst.lastPitch, closeTo(1.0, 0.0001));
      expect(vocals.lastPitch, closeTo(1.0, 0.0001));

      await engine.applyMixPreset(MixPreset.guide);
      expect(vocals.lastVolume, 35);
      expect(inst.lastVolume, 100);
      expect(engine.state.mixPreset, MixPreset.guide);

      await engine.applyMixPreset(MixPreset.ktv);
      expect(vocals.lastVolume, 0);
      expect(inst.lastVolume, 100);

      await engine.applyMixPreset(MixPreset.acapella);
      expect(vocals.lastVolume, 100);
      expect(inst.lastVolume, 0);
    });

    test('单轨模式仅加载 original.opus 并使用总音量控制', () async {
      await engine.loadSong(
        audioMode: 'single',
        vocalsPath: null,
        instrumentalPath: null,
        originalPath: '/tmp/original.opus',
      );

      expect(engine.state.isDualTrack, isFalse);
      expect(inst.openedPath, '/tmp/original.opus');
      expect(vocals.openedPath, isNull);
      expect(inst.lastAudioPitchCorrection, 'yes');
      expect(inst.lastPitch, closeTo(1.0, 0.0001));

      await engine.setMasterVolume(65);
      expect(inst.lastVolume, 65);
    });

    test('保调变速范围钳位（0.5x~1.5x）、双轨同步速率且保持原调 pitch=1.0', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );

      await engine.setSpeed(2.5);
      expect(engine.state.speed, 1.5);
      expect(inst.lastRate, closeTo(1.5, 0.001));
      expect(vocals.lastRate, closeTo(1.5, 0.001));
      expect(inst.lastAudioPitchCorrection, 'yes');
      expect(vocals.lastAudioPitchCorrection, 'yes');
      expect(inst.lastPitch, closeTo(1.0, 0.0001));
      expect(vocals.lastPitch, closeTo(1.0, 0.0001));

      await engine.setSpeed(0.2);
      expect(engine.state.speed, 0.5);
      expect(inst.lastRate, closeTo(0.5, 0.001));
      expect(vocals.lastRate, closeTo(0.5, 0.001));
    });

    test('单句循环自动叠加 400ms Pre-roll 并在到达句末时回跳', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );

      await engine.startSingleLineLoop(
        lineIndex: 2,
        effectiveStartMs: 5000,
        effectiveEndMs: 8000,
      );

      expect(engine.state.loopMode, LoopMode.singleLine);
      expect(engine.state.loopStartMs, 4600);
      expect(engine.state.loopEndMs, 8000);
      expect(inst.position.inMilliseconds, 4600);

      final beforeCount = inst.seekCount;
      inst.emitPosition(const Duration(milliseconds: 8050));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(inst.seekCount, greaterThan(beforeCount));
      expect(inst.position.inMilliseconds, 4600);
    });

    test('播放期间绝不通过 setRate 追赶；仅 |delta|>120ms 且间隔>3000ms 时 seek 纠偏', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
        initialSpeed: 0.7,
      );

      await engine.play();
      final baseVocalsSeek = vocals.seekCount;
      final baseRateCalls = vocals.setRateCallCount;

      // 80ms 轻微漂移：不改 rate、也不 seek
      inst.emitPosition(const Duration(milliseconds: 10000));
      vocals.emitPosition(const Duration(milliseconds: 10080));
      final t1 = DateTime.now().add(const Duration(seconds: 5));
      await engine.checkDriftNowForTest(now: t1);
      expect(vocals.setRateCallCount, baseRateCalls);
      expect(vocals.seekCount, baseVocalsSeek);

      // 180ms 严重漂移且冷却已满（>3000ms）：触发一次 seek 纠偏，仍不调用 setRate
      vocals.emitPosition(const Duration(milliseconds: 10180));
      await engine.checkDriftNowForTest(now: t1);
      expect(vocals.setRateCallCount, baseRateCalls);
      expect(vocals.seekCount, baseVocalsSeek + 1);

      // 冷却未满（仅过 1500ms）：即使再次出现 >120ms 漂移也不重复 seek
      vocals.emitPosition(const Duration(milliseconds: 10200));
      await engine.checkDriftNowForTest(
        now: t1.add(const Duration(milliseconds: 1500)),
      );
      expect(vocals.seekCount, baseVocalsSeek + 1);

      // 冷却再次满足（3500ms 后）：允许再次 seek 纠偏
      await engine.checkDriftNowForTest(
        now: t1.add(const Duration(milliseconds: 3500)),
      );
      expect(vocals.seekCount, baseVocalsSeek + 2);
    });

    test('播放中切换变速触发原子双轨重同步，且连续拖动支持 150ms 防抖', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
        initialSpeed: 0.7,
      );
      await engine.play();
      inst.emitPosition(const Duration(milliseconds: 12000));

      final pauseBefore = vocals.pauseCount;
      final seekBefore = vocals.seekCount;
      final playBefore = vocals.playCount;

      // 从 0.7x 切回 1.0x 原速：必须 pause -> 设速率 -> 双轨同步 seek -> play
      await engine.setSpeed(1.0);
      expect(vocals.pauseCount, pauseBefore + 1);
      expect(vocals.seekCount, seekBefore + 1);
      expect(vocals.playCount, playBefore + 1);
      expect(vocals.position.inMilliseconds, 12000);
      expect(inst.position.inMilliseconds, 12000);
      expect(inst.lastRate, closeTo(1.0, 0.001));
      expect(vocals.lastRate, closeTo(1.0, 0.001));

      // 连续拖动变速滑块防抖：150ms 内多次调用仅触发一次底层速率更新
      final callsBeforeDrag = vocals.setPlaybackSpeedCallCount;
      unawaited(engine.setSpeed(0.95, debounce: true));
      unawaited(engine.setSpeed(0.85, debounce: true));
      unawaited(engine.setSpeed(0.75, debounce: true));
      expect(engine.state.speed, 0.75);
      expect(vocals.setPlaybackSpeedCallCount, callsBeforeDrag);

      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(vocals.setPlaybackSpeedCallCount, callsBeforeDrag + 1);
      expect(inst.lastRate, closeTo(0.75, 0.001));
      expect(vocals.lastRate, closeTo(0.75, 0.001));
      expect(vocals.lastAudioPitchCorrection, 'yes');
      expect(vocals.lastPitch, closeTo(1.0, 0.0001));
    });

    test('新初始化引擎默认开启点词暂停主音乐与朗读结束后保持暂停', () {
      expect(engine.state.pauseMainOnTts, isTrue);
      expect(engine.state.resumeMainAfterTts, isFalse);
    });

    test('pauseMainOnTts 为 true 且显式开启 resumeMainAfterTts 时，TTS 播完自动恢复主音乐',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('utae_tts_resume_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });
      final ttsFile = File('${tempDir.path}/sample.opus')
        ..writeAsBytesSync(<int>[1, 2, 3, 4]);

      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );
      expect(engine.state.pauseMainOnTts, isTrue);
      expect(engine.state.resumeMainAfterTts, isFalse);
      engine.setResumeMainAfterTts(true);
      expect(engine.state.resumeMainAfterTts, isTrue);

      await engine.play();
      expect(engine.state.isPlaying, isTrue);

      await engine.playTts(ttsFile.path);
      expect(engine.state.isTtsPlaying, isTrue);
      expect(engine.state.isPlaying, isFalse);

      tts.emitCompleted();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(engine.state.isTtsPlaying, isFalse);
      expect(engine.state.isPlaying, isTrue);
    });

    test('默认状态下（pauseMainOnTts 为 true 且 resumeMainAfterTts 为 false），TTS 播完保持暂停不自动续播',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('utae_tts_stay_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });
      final ttsFile = File('${tempDir.path}/sample.opus')
        ..writeAsBytesSync(<int>[1, 2, 3, 4]);

      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );
      expect(engine.state.pauseMainOnTts, isTrue);
      expect(engine.state.resumeMainAfterTts, isFalse);

      await engine.play();
      final playCountAfterStart = inst.playCount;

      await engine.playTts(ttsFile.path);
      expect(engine.state.isTtsPlaying, isTrue);
      expect(engine.state.isPlaying, isFalse);

      tts.emitCompleted();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(engine.state.isTtsPlaying, isFalse);
      expect(engine.state.isPlaying, isFalse);
      expect(inst.playCount, playCountAfterStart);

      // 切换歌曲后仍保留 pauseMainOnTts / resumeMainAfterTts 偏好
      await engine.loadSong(
        audioMode: 'single',
        vocalsPath: null,
        instrumentalPath: null,
        originalPath: '/tmp/original.opus',
      );
      expect(engine.state.pauseMainOnTts, isTrue);
      expect(engine.state.resumeMainAfterTts, isFalse);
    });

    test('单句循环传入 prevLineEndMs 时绝不侵入上一句尾音，并安全利用句间空隙', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );

      // 紧邻句（prevLineEndMs == effectiveStartMs）：loopStartMs 严格等于 effectiveStartMs
      await engine.startSingleLineLoop(
        lineIndex: 3,
        effectiveStartMs: 5000,
        effectiveEndMs: 8000,
        prevLineEndMs: 5000,
      );
      expect(engine.state.loopStartMs, 5000);
      expect(engine.state.loopEndMs, 8000);
      expect(inst.position.inMilliseconds, 5000);

      // 两句间存在 150ms 空隙：安全下界为 prevLineEndMs + 20，不侵入上一句尾音
      await engine.startSingleLineLoop(
        lineIndex: 4,
        effectiveStartMs: 10000,
        effectiveEndMs: 13000,
        prevLineEndMs: 9850,
      );
      expect(engine.state.loopStartMs, greaterThanOrEqualTo(9850 + 20));
      expect(engine.state.loopStartMs, 9870);
      expect(inst.position.inMilliseconds, 9870);
    });

    test('单句循环末尾提前回弹窗口及时回跳，且 seek 过渡期忽略旧位置流帧', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );

      await engine.startSingleLineLoop(
        lineIndex: 2,
        effectiveStartMs: 5000,
        effectiveEndMs: 8000,
        prevLineEndMs: 5000,
      );
      expect(engine.state.loopStartMs, 5000);
      expect(engine.state.loopEndMs, 8000);

      // 1.0x 下提前回弹余量 leadMs = 60ms，7950ms 已进入 [7940, 8000] 回弹窗口
      final seekBeforeBoundary = inst.seekCount;
      inst.emitPosition(const Duration(milliseconds: 7950));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(inst.seekCount, greaterThan(seekBeforeBoundary));
      expect(inst.position.inMilliseconds, 5000);

      // 关闭循环后测试 seek 异步过渡期（_isSeeking == true）冒泡旧时间戳帧，绝不污染 state.position
      engine.clearLoop();
      final gate = Completer<void>();
      inst.seekGate = gate;
      final seekFuture = engine.seek(const Duration(milliseconds: 12000));
      await Future<void>.delayed(Duration.zero);

      inst.emitPosition(const Duration(milliseconds: 3000));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(engine.state.position.inMilliseconds, isNot(3000));

      gate.complete();
      await seekFuture;
      inst.seekGate = null;
      expect(engine.state.position.inMilliseconds, 12000);
    });

    test('底层音频设备错误流自动触发友好无声卡提示，且重新 loadSong 时清空', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );
      expect(engine.state.audioOutputWarning, isNull);

      inst.emitError('Failed to open/initialize audio device (wasapi)');
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(engine.state.audioOutputWarning, isNotNull);
      expect(engine.state.audioOutputWarning, contains('未检测到可用音频输出设备'));

      await engine.loadSong(
        audioMode: 'single',
        vocalsPath: null,
        instrumentalPath: null,
        originalPath: '/tmp/original.opus',
      );
      expect(engine.state.audioOutputWarning, isNull);
    });
  });
}
