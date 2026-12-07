import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:utae/models/song_data.dart';
import 'package:utae/models/user_notes.dart';
import 'package:utae/services/alignment_calculator.dart';
import 'package:utae/services/audio_engine.dart';
import 'package:utae/services/storage.dart';
import 'package:utae/ui/practice_page.dart';
import 'package:utae/ui/theme/utae_theme.dart';
import 'package:utae/ui/widgets/line_detail_sheet.dart';
import 'package:utae/ui/widgets/lyrics_view.dart';
import 'package:utae/ui/widgets/vocab_sheet.dart';

class _FakeAudioTrackDriver implements AudioTrackDriver {
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;

  int seekCalls = 0;

  final StreamController<Duration> _posCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration> _durCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<bool> _playingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<bool> _completedCtrl =
      StreamController<bool>.broadcast();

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
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Stream<String> get errorStream => const Stream<String>.empty();

  @override
  Stream<bool> get completedStream => _completedCtrl.stream;

  @override
  Future<void> open(String filePath, {bool play = false}) async {
    _duration = const Duration(seconds: 120);
    _position = Duration.zero;
    _playing = play;
    _durCtrl.add(_duration);
    _posCtrl.add(_position);
    _playingCtrl.add(_playing);
  }

  @override
  Future<void> play() async {
    _playing = true;
    _playingCtrl.add(true);
  }

  @override
  Future<void> pause() async {
    _playing = false;
    _playingCtrl.add(false);
  }

  @override
  Future<void> stop() async {
    _playing = false;
    _position = Duration.zero;
    _playingCtrl.add(false);
    _posCtrl.add(_position);
  }

  @override
  Future<void> seek(Duration position) async {
    seekCalls++;
    _position = position;
    _posCtrl.add(_position);
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setPitch(double pitch) async {}

  @override
  Future<void> setPlaybackSpeed(double speed) async {}

  @override
  Future<void> dispose() async {
    await _posCtrl.close();
    await _durCtrl.close();
    await _playingCtrl.close();
    await _completedCtrl.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    UtaeThemeController.instance.value = ThemeMode.light;
  });

  tearDown(() {
    UtaeThemeController.instance.value = ThemeMode.light;
  });

  group('UtaeTheme 与双主题控制器', () {
    testWidgets('浅色与深色主题正确解析 UtaePalette，且 toggle 切换生效', (tester) async {
      UtaePalette? captured;

      await tester.pumpWidget(
        ValueListenableBuilder<ThemeMode>(
          valueListenable: UtaeThemeController.instance,
          builder: (context, mode, _) {
            return MaterialApp(
              theme: UtaeTheme.lightTheme(),
              darkTheme: UtaeTheme.darkTheme(),
              themeMode: mode,
              home: Builder(
                builder: (ctx) {
                  captured = UtaePalette.of(ctx);
                  return const SizedBox.shrink();
                },
              ),
            );
          },
        ),
      );

      expect(UtaeThemeController.instance.value, ThemeMode.light);
      expect(UtaeThemeController.instance.isDark, isFalse);
      expect(captured?.canvasBg, UtaePalette.light.canvasBg);
      expect(captured?.accent, UtaePalette.light.accent);

      await UtaeThemeController.instance.toggle();
      await tester.pumpAndSettle();

      expect(UtaeThemeController.instance.value, ThemeMode.dark);
      expect(UtaeThemeController.instance.isDark, isTrue);
      expect(captured?.canvasBg, UtaePalette.dark.canvasBg);
      expect(captured?.accent, UtaePalette.dark.accent);

      await UtaeThemeController.instance.toggle();
      await tester.pumpAndSettle();

      expect(UtaeThemeController.instance.value, ThemeMode.light);
      expect(captured?.canvasBg, UtaePalette.light.canvasBg);
    });
  });

  group('LyricsView 极简居中流与内嵌微操作条', () {
    final sampleLines = <LineItem>[
      const LineItem(
        id: 'L01',
        startMs: 1000,
        endMs: 4000,
        original: '夜空を見上げて',
        translationNatural: '仰望夜空',
        ttsFile: 'tts/L01.opus',
        tokens: [
          TokenItem(
            surface: '夜空',
            reading: 'よぞら',
            romaji: 'yozora',
            startMs: 1000,
            endMs: 2200,
            vocabId: 'v1',
          ),
          TokenItem(
            surface: 'を',
            reading: 'を',
            romaji: 'o',
            startMs: 2200,
            endMs: 2600,
          ),
          TokenItem(
            surface: '見上げて',
            reading: 'みあげて',
            romaji: 'miagete',
            startMs: 2600,
            endMs: 4000,
          ),
        ],
      ),
      const LineItem(
        id: 'L02',
        startMs: 4500,
        endMs: 8000,
        original: '光る星に願う',
        translationNatural: '向闪耀的星辰许愿',
        ttsFile: 'tts/L02.opus',
        tokens: [
          TokenItem(
            surface: '光る',
            reading: 'ひかる',
            romaji: 'hikaru',
            startMs: 4500,
            endMs: 5800,
          ),
          TokenItem(
            surface: '星',
            reading: 'ほし',
            romaji: 'hoshi',
            startMs: 5800,
            endMs: 8000,
          ),
        ],
      ),
    ];

    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets('在 $mode 下仅当前句展示内嵌微操作条且全部回调精确触发', (tester) async {
        final notes = UserNotes.empty('test_song');
        final timings = AlignmentCalculator.compute(sampleLines, notes);

        int? loopedIdx;
        int? slowReadIdx;
        int? detailIdx;
        int? alignedIdx;
        int? tappedTokenLine;
        TokenItem? tappedToken;

        await tester.pumpWidget(
          MaterialApp(
            theme: UtaeTheme.lightTheme(),
            darkTheme: UtaeTheme.darkTheme(),
            themeMode: mode,
            home: Scaffold(
              body: LyricsView(
                lines: sampleLines,
                timings: timings,
                userNotes: notes,
                layerConfig: LyricsLayerConfig.beginner,
                activeLineIndex: 0,
                selectedLineIndex: 0,
                engineState: const AudioEngineState(
                  isReady: true,
                  position: Duration(milliseconds: 1500),
                  duration: Duration(milliseconds: 10000),
                ),
                pendingAbStartIndex: null,
                onLineTap: (_) {},
                onToggleSingleLoop: (i) => loopedIdx = i,
                onSetAbPoint: (_) {},
                onOpenLineDetail: (i) => detailIdx = i,
                onTokenTap: (i, tok) {
                  tappedTokenLine = i;
                  tappedToken = tok;
                },
                onPlayLineTts: (i) => slowReadIdx = i,
                onAlignToLine: (i) => alignedIdx = i,
              ),
            ),
          ),
        );

        // 两句歌词均渲染，但仅当前句（index 0）展示一套微操作条，非当前句（index 1）零操作按钮
        expect(find.text('仰望夜空'), findsOneWidget);
        expect(find.text('向闪耀的星辰许愿'), findsOneWidget);
        expect(find.text('单句循环'), findsOneWidget);
        expect(find.text('慢速朗读'), findsOneWidget);
        expect(find.text('单句精读'), findsOneWidget);
        expect(find.text('对齐到此句'), findsOneWidget);

        await tester.tap(find.text('单句循环'));
        await tester.tap(find.text('慢速朗读'));
        await tester.tap(find.text('单句精读'));
        await tester.tap(find.text('对齐到此句'));
        await tester.tap(find.text('夜空'));
        await tester.pump();

        expect(loopedIdx, 0);
        expect(slowReadIdx, 0);
        expect(detailIdx, 0);
        expect(alignedIdx, 0);
        expect(tappedTokenLine, 0);
        expect(tappedToken?.surface, '夜空');
      });
    }

    testWidgets('单句循环激活时稳定展示单句循环中角标与高亮胶囊态', (tester) async {
      final notes = UserNotes.empty('test_song');
      final timings = AlignmentCalculator.compute(sampleLines, notes);

      await tester.pumpWidget(
        MaterialApp(
          theme: UtaeTheme.lightTheme(),
          home: Scaffold(
            body: LyricsView(
              lines: sampleLines,
              timings: timings,
              userNotes: notes,
              layerConfig: LyricsLayerConfig.beginner,
              activeLineIndex: 0,
              selectedLineIndex: 0,
              engineState: const AudioEngineState(
                isReady: true,
                position: Duration(milliseconds: 1500),
                duration: Duration(milliseconds: 10000),
                loopMode: LoopMode.singleLine,
                loopLineIndex: 0,
              ),
              pendingAbStartIndex: null,
              onLineTap: (_) {},
              onToggleSingleLoop: (_) {},
              onSetAbPoint: (_) {},
              onOpenLineDetail: (_) {},
              onTokenTap: (_, __) {},
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('single_loop_active_badge')), findsOneWidget);
      expect(find.text('单句循环中'), findsOneWidget);

      final loopActionText = tester.widget<Text>(find.text('单句循环'));
      expect(loopActionText.style?.fontWeight, FontWeight.w700);
      expect(loopActionText.style?.color, UtaePalette.light.accent);
    });

    testWidgets('卡拉 OK 当前词块在句首第一毫秒即点亮、词中逐字扫色且切词无字重抖动',
        (tester) async {
      final notes = UserNotes.empty('test_song');
      final timings = AlignmentCalculator.compute(sampleLines, notes);

      Widget buildAt(int positionMs, ThemeMode mode) {
        return MaterialApp(
          theme: UtaeTheme.lightTheme(),
          darkTheme: UtaeTheme.darkTheme(),
          themeMode: mode,
          home: Scaffold(
            body: LyricsView(
              lines: sampleLines,
              timings: timings,
              userNotes: notes,
              layerConfig: LyricsLayerConfig.beginner,
              activeLineIndex: 0,
              selectedLineIndex: 0,
              engineState: AudioEngineState(
                isReady: true,
                position: Duration(milliseconds: positionMs),
                duration: const Duration(milliseconds: 10000),
              ),
              pendingAbStartIndex: null,
              onLineTap: (_) {},
              onToggleSingleLoop: (_) {},
              onSetAbPoint: (_) {},
              onOpenLineDetail: (_) {},
              onTokenTap: (_, __) {},
            ),
          ),
        );
      }

      // 句首第一毫秒（1000ms == startMs）即点亮首词胶囊
      await tester.pumpWidget(buildAt(1000, ThemeMode.light));
      expect(find.byKey(const Key('karaoke_active_token_0_0')), findsOneWidget);
      expect(find.byKey(const Key('karaoke_active_token_0_1')), findsNothing);

      // 词中（1500ms）启用 ShaderMask 逐字扫色，且振假名/罗马音字重保持固定
      await tester.pumpWidget(buildAt(1500, ThemeMode.dark));
      expect(find.byKey(const Key('karaoke_active_token_0_0')), findsOneWidget);
      expect(find.byType(ShaderMask), findsOneWidget);
      final furigana = tester.widget<Text>(find.text('よぞら'));
      final romaji = tester.widget<Text>(find.text('yozora'));
      expect(furigana.style?.fontWeight, FontWeight.w500);
      expect(romaji.style?.fontWeight, FontWeight.w400);

      // 进入下一词（2300ms）胶囊精准切换到第二个词块
      await tester.pumpWidget(buildAt(2300, ThemeMode.light));
      expect(find.byKey(const Key('karaoke_active_token_0_0')), findsNothing);
      expect(find.byKey(const Key('karaoke_active_token_0_1')), findsOneWidget);
    });
  });

  group('VocabCardSheet 小屏防溢出与朗读回调', () {
    testWidgets('360x640 小屏渲染超长释义无 RenderFlex overflow 且回调生效',
        (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var replayWordCount = 0;
      var playLineCount = 0;

      const token = TokenItem(
        surface: '本気',
        reading: 'マジ',
        romaji: 'maji',
        startMs: 0,
        endMs: 1000,
        vocabId: 'v_maji',
        isAteji: true,
        rhythmTags: ['sokuon', 'chouon', 'hatsuon'],
      );
      final longMeaning = List.filled(
        18,
        '在歌词语境中表示“认真的、动真格的”，此处以当て字方式唱作「マジ」以增强节奏张力与口语感。',
      ).join('');
      final vocab = VocabItem(
        lemma: '本気',
        reading: 'ほんき',
        pos: '名词/形容动词',
        meaningInContext: longMeaning,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: UtaeTheme.lightTheme(),
          home: Scaffold(
            body: VocabCardSheet(
              token: token,
              vocab: vocab,
              resolvedTtsPath: '/mock/word.opus',
              onReplayTts: () => replayWordCount++,
              resolvedLineTtsPath: '/mock/line.opus',
              onPlayLineTts: () => playLineCount++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('本気'), findsOneWidget);
      expect(find.text('特殊唱音'), findsOneWidget);

      await tester.tap(find.text('重听原词'));
      await tester.tap(find.text('听本句慢读'));
      await tester.pump();

      expect(replayWordCount, 1);
      expect(playLineCount, 1);
    });
  });

  group('LineDetailSheet 双主题渲染与语速切换回调', () {
    const sampleLine = LineItem(
      id: 'L10',
      startMs: 10000,
      endMs: 14000,
      original: '君の手を離さないように',
      translationNatural: '为了不松开你的手',
      translationLiteral: '像不放开你的手那样',
      grammarNotes: [
        '「〜ないように」表示否定目的，“为了不……”。',
        '「離す（はなす）」为他动词，意为“放开、松开”。',
      ],
      ttsFile: 'tts/L10.opus',
    );

    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets('在 $mode 下展示直译与语法点，且 0.8x / 1.0x 回调精确', (tester) async {
        final triggeredRates = <double>[];

        await tester.pumpWidget(
          MaterialApp(
            theme: UtaeTheme.lightTheme(),
            darkTheme: UtaeTheme.darkTheme(),
            themeMode: mode,
            home: Scaffold(
              body: LineDetailSheet(
                line: sampleLine,
                resolvedLineTtsPath: '/mock/L10.opus',
                onPlayLineTts: triggeredRates.add,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('直译：像不放开你的手那样'), findsOneWidget);
        expect(find.textContaining('「〜ないように」'), findsOneWidget);

        // 默认 0.8x 慢速朗读
        await tester.tap(find.text('慢速朗读'));
        await tester.pump();
        expect(triggeredRates, [0.8]);

        // 切换 1.0x 原速并点击朗读
        await tester.tap(find.text('1.0x 原速'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('原速朗读'));
        await tester.pump();

        expect(triggeredRates, [0.8, 1.0]);
      });
    }
  });

  group('M4.1 练唱批注、加大中文译文与精读备注回归测试', () {
    testWidgets('LyricsView 渲染加大加粗中文译文、标星微操作条与 lineMemos 备注展示',
        (tester) async {
      const sampleLines = <LineItem>[
        LineItem(
          id: 'L01',
          startMs: 1000,
          endMs: 4000,
          original: '夜空を見上げて',
          translationNatural: '仰望璀璨夜空',
          ttsFile: 'tts/L01.opus',
          tokens: [
            TokenItem(
              surface: '夜空',
              reading: 'よぞら',
              romaji: 'yozora',
              startMs: 1000,
              endMs: 2500,
            ),
          ],
        ),
      ];
      final notes = UserNotes.empty('test_song').copyWith(
        starredLines: const ['L01'],
        lineMemos: const {'L01': '副歌前深吸一口气，尾音轻收'},
      );
      final timings = AlignmentCalculator.compute(sampleLines, notes);
      int? toggledStarIndex;

      await tester.pumpWidget(
        MaterialApp(
          theme: UtaeTheme.lightTheme(),
          home: Scaffold(
            body: LyricsView(
              lines: sampleLines,
              timings: timings,
              userNotes: notes,
              layerConfig: LyricsLayerConfig.beginner,
              activeLineIndex: 0,
              selectedLineIndex: 0,
              engineState: const AudioEngineState(
                isReady: true,
                position: Duration(milliseconds: 1500),
                duration: Duration(milliseconds: 10000),
              ),
              pendingAbStartIndex: null,
              onLineTap: (_) {},
              onToggleSingleLoop: (_) {},
              onSetAbPoint: (_) {},
              onOpenLineDetail: (_) {},
              onTokenTap: (_, __) {},
              onToggleStarLine: (i) => toggledStarIndex = i,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final transWidget = tester.widget<Text>(find.text('仰望璀璨夜空'));
      expect(transWidget.style?.fontSize, greaterThanOrEqualTo(16));
      expect(transWidget.style?.fontWeight, FontWeight.w600);
      expect(find.text('副歌前深吸一口气，尾音轻收'), findsOneWidget);
      expect(find.text('已标星'), findsOneWidget);

      await tester.tap(find.text('已标星'));
      await tester.pump();
      expect(toggledStarIndex, 0);
    });

    testWidgets(
      'VocabCardSheet 在 360x640 小屏下渲染练唱批注区无溢出且回调正确触发',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var vocabToggled = 0;
        var breathToggled = 0;
        String? savedReading;
        String? savedRomaji;
        var clearedReading = 0;

        const token = TokenItem(
          surface: '星',
          reading: 'ほし',
          romaji: 'hoshi',
          startMs: 0,
          endMs: 1000,
          vocabId: 'v_hoshi',
        );
        const vocab = VocabItem(
          lemma: '星',
          reading: 'ほし',
          pos: '名词',
          meaningInContext: '星星、星辰',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: UtaeTheme.lightTheme(),
            home: Scaffold(
              body: VocabCardSheet(
                token: token,
                vocab: vocab,
                resolvedTtsPath: '/mock/word.opus',
                onReplayTts: () {},
                isInVocabBook: false,
                onToggleVocabBook: () => vocabToggled++,
                hasBreathMarkAfter: false,
                onToggleBreathMark: () => breathToggled++,
                onSaveReadingOverride: (r, rom) {
                  savedReading = r;
                  savedRomaji = rom;
                },
                onClearReadingOverride: () => clearedReading++,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('练唱批注'), findsOneWidget);
        expect(find.text('加入生词本'), findsOneWidget);
        expect(find.text('词后换气 V'), findsOneWidget);
        expect(find.text('修改唱音'), findsOneWidget);

        await tester.tap(find.text('加入生词本'));
        await tester.pump();
        expect(vocabToggled, 1);
        expect(find.text('已收藏生词'), findsOneWidget);

        await tester.tap(find.text('词后换气 V'));
        await tester.pump();
        expect(breathToggled, 1);
        expect(find.text('已标换气 V'), findsOneWidget);

        await tester.tap(find.text('修改唱音'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.enterText(
          find.widgetWithText(TextField, '自定义假名读音（如 ほし）'),
          'せい',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '自定义罗马音（可选）'),
          'sei',
        );
        await tester.ensureVisible(find.text('保存唱音'));
        await tester.tap(find.text('保存唱音'));
        await tester.pumpAndSettle();

        expect(savedReading, 'せい');
        expect(savedRomaji, 'sei');
        expect(find.text('已改唱音'), findsOneWidget);

        await tester.tap(find.text('修改唱音'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('恢复原读音'));
        await tester.tap(find.text('恢复原读音'));
        await tester.pumpAndSettle();
        expect(clearedReading, 1);
      },
    );

    testWidgets('LineDetailSheet 渲染标星与单句备注保存回调正确触发', (tester) async {
      const sampleLine = LineItem(
        id: 'L10',
        startMs: 10000,
        endMs: 14000,
        original: '君の手を離さないように',
        translationNatural: '为了不松开你的手',
        grammarNotes: ['「〜ないように」表示否定目的。'],
        ttsFile: 'tts/L10.opus',
      );

      var starToggled = 0;
      String? savedMemo;

      await tester.pumpWidget(
        MaterialApp(
          theme: UtaeTheme.lightTheme(),
          home: Scaffold(
            body: LineDetailSheet(
              line: sampleLine,
              resolvedLineTtsPath: '/mock/L10.opus',
              onPlayLineTts: (_) {},
              isStarred: false,
              onToggleStar: () => starToggled++,
              initialMemo: '原备注',
              onSaveMemo: (m) => savedMemo = m,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('收藏/取消难句'), findsOneWidget);
      await tester.tap(find.byTooltip('收藏/取消难句'));
      await tester.pump();
      expect(starToggled, 1);

      await tester.scrollUntilVisible(
        find.byType(TextField),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('个人练唱备注'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '此处转假声更轻松');
      await tester.scrollUntilVisible(
        find.text('保存备注'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存备注'));
      await tester.pumpAndSettle();

      expect(savedMemo, '此处转假声更轻松');
      expect(find.text('已保存备注'), findsOneWidget);
    });
  });

  group('底部播放/暂停键上半圆命中回归测试', () {
    testWidgets('点击主播放/暂停键上半圆准确触发播放与暂停，不穿透到底层歌词', (tester) async {
      tester.view.physicalSize = const Size(900, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('utae_dock_hit_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final instDriver = _FakeAudioTrackDriver();
      final vocalsDriver = _FakeAudioTrackDriver();
      final ttsDriver = _FakeAudioTrackDriver();
      final engine = AudioEngine(
        instDriver: instDriver,
        vocalsDriver: vocalsDriver,
        ttsDriver: ttsDriver,
      );

      final lines = List<LineItem>.generate(
        16,
        (i) => LineItem(
          id: 'L${i + 1}',
          startMs: i * 4000,
          endMs: (i + 1) * 4000 - 200,
          original: '夜空を見上げて第${i + 1}行',
          translationNatural: '仰望夜空第 ${i + 1} 句中文翻译',
          tokens: [
            TokenItem(
              surface: '夜空',
              reading: 'よぞら',
              romaji: 'yozora',
              startMs: i * 4000,
              endMs: i * 4000 + 1800,
            ),
          ],
        ),
      );
      final songData = SongData(
        songId: 'dock_hit_song',
        meta: const SongMeta(
          title: '测试歌曲',
          artist: '测试歌手',
          durationMs: 120000,
          audioMode: 'single',
        ),
        lines: lines,
      );
      final bundle = LoadedSongBundle(
        songData: songData,
        songDirPath: tempDir.path,
        userNotes: UserNotes.empty('dock_hit_song'),
      );
      final storage = StorageService(initialDataDir: tempDir.path);

      await tester.pumpWidget(
        MaterialApp(
          theme: UtaeTheme.lightTheme(),
          home: PracticePage(
            storage: storage,
            initialBundle: bundle,
            audioEngine: engine,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(engine.state.isReady, isTrue);
      expect(engine.state.isPlaying, isFalse);
      expect(engine.state.pauseMainOnTts, isTrue);
      expect(engine.state.resumeMainAfterTts, isFalse);

      final lyricsCardFinder =
          find.byKey(const Key('practice_lyrics_glass_card'));
      expect(lyricsCardFinder, findsOneWidget);

      final playBtnFinder = find.byKey(const Key('practice_play_pause_button'));
      expect(playBtnFinder, findsOneWidget);

      // 歌词主卡片底边应位于主播放键上方，物理分离不叠压底栏 BackdropFilter
      final lyricsCardRect = tester.getRect(lyricsCardFinder);
      final playBtnRect = tester.getRect(playBtnFinder);
      expect(lyricsCardRect.bottom, lessThanOrEqualTo(playBtnRect.top + 2));

      final btnCenter = tester.getCenter(playBtnFinder);
      final upperHalfPoint = btnCenter + const Offset(0, -16);
      final seekBefore = instDriver.seekCalls;

      // 点击上半圆（原 top: -24 突出区域）应准确触发播放，不穿透触发底层歌词跳转
      await tester.tapAt(upperHalfPoint);
      await tester.pump(const Duration(milliseconds: 50));
      expect(engine.state.isPlaying, isTrue);
      expect(instDriver.seekCalls, seekBefore);

      // 再次点击上半圆应准确触发暂停
      await tester.tapAt(upperHalfPoint);
      await tester.pump(const Duration(milliseconds: 50));
      expect(engine.state.isPlaying, isFalse);
      expect(instDriver.seekCalls, seekBefore);

      // 释放页面与音频引擎，确保无残留定时器
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      engine.dispose();
    });

    testWidgets('无外层大框全宽布局、右侧快速定位滑块可见且高窗口竖直尺寸无溢出',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('utae_tall_scroll_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final engine = AudioEngine(
        instDriver: _FakeAudioTrackDriver(),
        vocalsDriver: _FakeAudioTrackDriver(),
        ttsDriver: _FakeAudioTrackDriver(),
      );

      final lines = List<LineItem>.generate(
        24,
        (i) => LineItem(
          id: 'L${i + 1}',
          startMs: i * 4000,
          endMs: (i + 1) * 4000 - 200,
          original: '夜空を見上げて第${i + 1}行',
          translationNatural: '仰望夜空第 ${i + 1} 句中文翻译',
          tokens: [
            TokenItem(
              surface: '夜空',
              reading: 'よぞら',
              romaji: 'yozora',
              startMs: i * 4000,
              endMs: i * 4000 + 1800,
            ),
          ],
        ),
      );
      final songData = SongData(
        songId: 'tall_scroll_song',
        meta: const SongMeta(
          title: '高屏测试歌曲',
          artist: '测试歌手',
          durationMs: 120000,
          audioMode: 'single',
        ),
        lines: lines,
      );
      final bundle = LoadedSongBundle(
        songData: songData,
        songDirPath: tempDir.path,
        userNotes: UserNotes.empty('tall_scroll_song'),
      );
      final storage = StorageService(initialDataDir: tempDir.path);

      await tester.pumpWidget(
        MaterialApp(
          theme: UtaeTheme.lightTheme(),
          darkTheme: UtaeTheme.darkTheme(),
          themeMode: ThemeMode.dark,
          home: PracticePage(
            storage: storage,
            initialBundle: bundle,
            audioEngine: engine,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);

      final lyricsAreaFinder =
          find.byKey(const Key('practice_lyrics_glass_card'));
      expect(lyricsAreaFinder, findsOneWidget);
      final lyricsRect = tester.getRect(lyricsAreaFinder);
      expect(lyricsRect.width, 1280);
      expect(lyricsRect.height, greaterThan(1000));

      final scrollbarFinder = find.byKey(const Key('lyrics_quick_scrollbar'));
      expect(scrollbarFinder, findsOneWidget);
      final scrollbar = tester.widget<RawScrollbar>(scrollbarFinder);
      expect(scrollbar.interactive, isTrue);
      expect(scrollbar.thumbVisibility, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      engine.dispose();
    });
  });
}
