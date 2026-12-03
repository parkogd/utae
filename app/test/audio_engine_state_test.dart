import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:utae/services/audio_engine.dart';

class _MockTrackDriver implements AudioTrackDriver {
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;

  double lastVolume = 100;
  double lastRate = 1.0;
  double lastPitch = 1.0;
  bool lastPreserveFormant = false;
  bool simulateRubberbandSupported = true;
  bool _rubberbandActive = false;
  int setRateCallCount = 0;
  int setTimePitchCallCount = 0;
  int pauseCount = 0;
  int playCount = 0;
  String? openedPath;
  bool? lastOpenPlayFlag;
  int seekCount = 0;

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _playCtrl = StreamController<bool>.broadcast();
  final _compCtrl = StreamController<bool>.broadcast();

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

  void emitPosition(Duration p) {
    _position = p;
    _posCtrl.add(p);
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
  bool get isRubberbandActive => _rubberbandActive;

  @override
  Future<void> setTimePitch({
    required double speed,
    required int pitchSemitones,
    bool preserveFormant = false,
  }) async {
    setTimePitchCallCount++;
    lastRate = speed;
    lastPitch = AudioEngine.semitonesToPitchFactor(pitchSemitones);
    lastPreserveFormant = preserveFormant;
    final isPassthrough =
        (speed - 1.0).abs() < 0.001 && pitchSemitones == 0;
    _rubberbandActive = !isPassthrough && simulateRubberbandSupported;
  }

  @override
  Future<void> dispose() async {
    await _posCtrl.close();
    await _durCtrl.close();
    await _playCtrl.close();
    await _compCtrl.close();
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

    test('双轨加载严格使用 play:false 并支持四套混音预设', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/vocals.opus',
        instrumentalPath: '/tmp/instrumental.opus',
        originalPath: null,
        initialSpeed: 0.85,
        initialPitchSemitones: 2,
      );

      expect(engine.state.isReady, isTrue);
      expect(engine.state.isDualTrack, isTrue);
      expect(inst.lastOpenPlayFlag, isFalse);
      expect(vocals.lastOpenPlayFlag, isFalse);
      expect(inst.lastRate, closeTo(0.85, 0.001));
      expect(vocals.lastRate, closeTo(0.85, 0.001));
      expect(inst.lastPitch, closeTo(AudioEngine.semitonesToPitchFactor(2), 0.0001));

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

      await engine.setMasterVolume(65);
      expect(inst.lastVolume, 65);
    });

    test('变速与升降调范围钳位与半音换算公式校验', () async {
      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
      );

      await engine.setSpeed(2.5);
      expect(engine.state.speed, 1.5);
      await engine.setSpeed(0.2);
      expect(engine.state.speed, 0.5);

      await engine.setPitchSemitones(10);
      expect(engine.state.pitchSemitones, 6);
      await engine.setPitchSemitones(-9);
      expect(engine.state.pitchSemitones, -6);
      expect(AudioEngine.semitonesToPitchFactor(0), closeTo(1.0, 0.0001));
      expect(AudioEngine.semitonesToPitchFactor(6), closeTo(1.4142, 0.001));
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
        initialPitchSemitones: -2,
      );
      expect(vocals.lastPreserveFormant, isTrue);
      expect(inst.lastPreserveFormant, isFalse);
      expect(
        MediaKitTrackDriver.buildRubberbandFilter(
          AudioEngine.semitonesToPitchFactor(-2),
          preserveFormant: true,
          useFinerEngine: true,
        ),
        allOf(contains('formant=preserved'), contains('engine=finer')),
      );
      expect(
        MediaKitTrackDriver.buildRubberbandFilter(
          AudioEngine.semitonesToPitchFactor(-2),
          preserveFormant: false,
          useFinerEngine: true,
        ),
        allOf(contains('formant=shifted'), contains('engine=finer')),
      );
      expect(
        MediaKitTrackDriver.buildRubberbandFilter(
          AudioEngine.semitonesToPitchFactor(-2),
          preserveFormant: true,
          useFinerEngine: false,
        ),
        isNot(contains('engine=finer')),
      );
      expect(engine.isFormantPreservedActive, isTrue);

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
        initialPitchSemitones: 0,
      );
      await engine.play();
      inst.emitPosition(const Duration(milliseconds: 12000));

      final pauseBefore = vocals.pauseCount;
      final seekBefore = vocals.seekCount;
      final playBefore = vocals.playCount;

      // 从 0.7x 切回 1.0x 原速：必须 pause -> 切滤镜 -> 双轨同步 seek -> play
      await engine.setSpeed(1.0);
      expect(vocals.pauseCount, pauseBefore + 1);
      expect(vocals.seekCount, seekBefore + 1);
      expect(vocals.playCount, playBefore + 1);
      expect(vocals.position.inMilliseconds, 12000);
      expect(inst.position.inMilliseconds, 12000);

      // 连续拖动变速滑块防抖：150ms 内多次调用仅触发一次底层滤镜更新
      final callsBeforeDrag = vocals.setTimePitchCallCount;
      unawaited(engine.setSpeed(0.95, debounce: true));
      unawaited(engine.setSpeed(0.85, debounce: true));
      unawaited(engine.setSpeed(0.75, debounce: true));
      expect(engine.state.speed, 0.75);
      expect(vocals.setTimePitchCallCount, callsBeforeDrag);

      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(vocals.setTimePitchCallCount, callsBeforeDrag + 1);
      expect(vocals.lastRate, closeTo(0.75, 0.001));
    });

    test('基础变调回退时暴露 isFormantPreservedActive=false，且「仅升降伴奏」开关保持人声原调', () async {
      vocals.simulateRubberbandSupported = false;
      inst.simulateRubberbandSupported = false;

      await engine.loadSong(
        audioMode: 'dual',
        vocalsPath: '/tmp/v.opus',
        instrumentalPath: '/tmp/i.opus',
        originalPath: null,
        initialSpeed: 1.0,
        initialPitchSemitones: -3,
      );

      expect(engine.isFormantPreservedActive, isFalse);
      expect(
        vocals.lastPitch,
        closeTo(AudioEngine.semitonesToPitchFactor(-3), 0.0001),
      );
      expect(
        inst.lastPitch,
        closeTo(AudioEngine.semitonesToPitchFactor(-3), 0.0001),
      );

      // 开启「仅升降伴奏」：伴奏轨保持 -3 半音，人声轨回归原调 0 半音（1.0）
      await engine.setPitchInstrumentalOnly(true);
      expect(engine.state.pitchInstrumentalOnly, isTrue);
      expect(
        inst.lastPitch,
        closeTo(AudioEngine.semitonesToPitchFactor(-3), 0.0001),
      );
      expect(vocals.lastPitch, closeTo(1.0, 0.0001));
    });
  });
}
