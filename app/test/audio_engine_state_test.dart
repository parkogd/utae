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
    _playing = true;
    _playCtrl.add(true);
  }

  @override
  Future<void> pause() async {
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
    lastRate = rate;
  }

  @override
  Future<void> setPitch(double pitch) async {
    lastPitch = pitch;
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
  });
}
