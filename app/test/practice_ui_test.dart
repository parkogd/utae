import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:utae/models/song_data.dart';
import 'package:utae/models/user_notes.dart';
import 'package:utae/services/alignment_calculator.dart';
import 'package:utae/services/audio_engine.dart';
import 'package:utae/ui/theme/utae_theme.dart';
import 'package:utae/ui/widgets/line_detail_sheet.dart';
import 'package:utae/ui/widgets/lyrics_view.dart';
import 'package:utae/ui/widgets/vocab_sheet.dart';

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
}
