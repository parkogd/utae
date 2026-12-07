import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:utae/models/engine_config.dart';
import 'package:utae/models/engine_models.dart';
import 'package:utae/models/library_index.dart';
import 'package:utae/models/song_data.dart';
import 'package:utae/models/user_notes.dart';
import 'package:utae/models/vocab_book.dart';
import 'package:utae/services/engine_runner.dart';
import 'package:utae/services/storage.dart';
import 'package:utae/ui/create_song_page.dart';
import 'package:utae/ui/engine_task_dialog.dart';
import 'package:utae/ui/library_page.dart';
import 'package:utae/ui/settings_page.dart';
import 'package:utae/ui/study_book_page.dart';
import 'package:utae/ui/sync_dialog.dart';
import 'package:utae/ui/theme/utae_theme.dart';

/// 零文件系统副作用的内存曲库存储桩，适用于跨平台 CI Widget 测试。
class _FakeStorageService extends StorageService {
  final String _virtualDir;
  final List<LibraryIndexEntry> _entries;
  final Map<String, UserNotes> _notesBySong;
  final Map<String, LoadedSongBundle> _bundlesBySong;
  VocabBook _vocabBook;
  EngineConfigModel _engineConfig;

  _FakeStorageService({
    String virtualDir = '/virtual/Utae_Data',
    List<LibraryIndexEntry> entries = const [],
    Map<String, UserNotes> notesBySong = const {},
    Map<String, LoadedSongBundle> bundlesBySong = const {},
    VocabBook? vocabBook,
    EngineConfigModel? engineConfig,
  })  : _virtualDir = virtualDir,
        _entries = entries,
        _notesBySong = Map<String, UserNotes>.from(notesBySong),
        _bundlesBySong = Map<String, LoadedSongBundle>.from(bundlesBySong),
        _vocabBook = vocabBook ?? VocabBook.empty(),
        _engineConfig = engineConfig ?? EngineConfigModel.defaults(),
        super(initialDataDir: virtualDir);

  @override
  String? get dataDir => _virtualDir;

  @override
  bool get hasConfiguredDataDir => _virtualDir.isNotEmpty;

  @override
  Future<String?> initDataDir() async => _virtualDir;

  @override
  Future<List<LibraryIndexEntry>> loadLibrary() async => _entries;

  @override
  Future<Map<String, UserNotes>> loadAllUserNotes() async =>
      Map<String, UserNotes>.unmodifiable(_notesBySong);

  @override
  Future<UserNotes> loadUserNotes(String songId) async =>
      _notesBySong[songId] ?? UserNotes.empty(songId);

  @override
  Future<void> saveUserNotes(
    UserNotes notes, {
    bool preserveUpdatedAt = false,
  }) async {
    _notesBySong[notes.songId] = notes;
  }

  @override
  Future<LoadedSongBundle> loadSongBundle(String songId) async {
    final bundle = _bundlesBySong[songId];
    if (bundle == null) {
      throw StateError('mock song not found: $songId');
    }
    return bundle;
  }

  @override
  Future<VocabBook> loadVocabBook() async => _vocabBook;

  @override
  Future<void> saveVocabBook(
    VocabBook book, {
    bool preserveUpdatedAt = false,
  }) async {
    _vocabBook = book;
  }

  @override
  Future<EngineConfigModel> loadEngineConfig() async => _engineConfig;

  @override
  Future<void> saveEngineConfig(EngineConfigModel config) async {
    _engineConfig = config;
  }

  @override
  Future<int> calculateModelsDirSizeBytes() async => 0;

  @override
  String coverPathFor(String songId, {String coverFile = 'cover.jpg'}) =>
      '$_virtualDir/songs/$songId/$coverFile';
}

Widget _wrapWithTheme(Widget home) {
  return ValueListenableBuilder<ThemeMode>(
    valueListenable: UtaeThemeController.instance,
    builder: (context, mode, _) {
      return MaterialApp(
        theme: UtaeTheme.lightTheme(),
        darkTheme: UtaeTheme.darkTheme(),
        themeMode: mode,
        home: home,
      );
    },
  );
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await UtaeThemeController.instance.setMode(ThemeMode.light);
  });

  tearDown(() async {
    await UtaeThemeController.instance.setMode(ThemeMode.light);
  });

  group('Android 平台隔离与双主题回归测试', () {
    testWidgets(
      'LibraryPage 在 360x640 窄屏 Android 模式下不溢出、零桌面入口且支持日夜主题切换',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = _FakeStorageService(
          entries: const [
            LibraryIndexEntry(
              songId: 'song_001',
              title: '夜に駆ける',
              artist: 'YOASOBI',
              durationMs: 261000,
              audioMode: 'dual',
              alignmentQuality: 'aligned',
            ),
            LibraryIndexEntry(
              songId: 'song_002',
              title: 'Lemon',
              artist: '米津玄師',
              durationMs: 255000,
              audioMode: 'single',
              alignmentQuality: 'unaligned_estimate',
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            LibraryPage(
              storage: storage,
              isDesktopOverride: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Utae 练唱曲库'), findsOneWidget);
        expect(find.text('夜に駆ける'), findsOneWidget);
        expect(find.text('Lemon'), findsOneWidget);
        expect(find.byTooltip('学习本'), findsOneWidget);

        // Android 端严禁出现桌面专属入口与单曲升级菜单
        expect(find.text('制作新歌'), findsNothing);
        expect(find.byTooltip('设置'), findsNothing);
        expect(find.byTooltip('切换 Utae_Data 目录'), findsNothing);
        expect(find.byIcon(Icons.settings_rounded), findsNothing);
        expect(find.byIcon(Icons.more_vert_rounded), findsNothing);

        // 浅色 -> 深色主题切换
        expect(UtaeThemeController.instance.value, ThemeMode.light);
        expect(find.byIcon(Icons.dark_mode_rounded), findsOneWidget);
        await tester.tap(find.byIcon(Icons.dark_mode_rounded));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(UtaeThemeController.instance.value, ThemeMode.dark);
        expect(find.byIcon(Icons.light_mode_rounded), findsOneWidget);

        // 深色 -> 浅色主题切换
        await tester.tap(find.byIcon(Icons.light_mode_rounded));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(UtaeThemeController.instance.value, ThemeMode.light);
        expect(find.byIcon(Icons.dark_mode_rounded), findsOneWidget);
      },
    );

    testWidgets(
      'CreateSongPage 在 Android 模式下命中组件级守卫且绝不调用外部引擎',
      (tester) async {
        final storage = _FakeStorageService();
        var engineCalled = false;
        final runner = EngineRunner(
          storage: storage,
          isDesktopOverride: false,
          commandExecutor: (
            executable,
            arguments, {
            workingDirectory,
            environment,
            timeout,
          }) async {
            engineCalled = true;
            return const RawCommandResult(
              exitCode: 0,
              stdoutText: '{}',
              stderrTail: '',
            );
          },
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            CreateSongPage(
              storage: storage,
              engineRunner: runner,
              isDesktopOverride: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('移动端仅提供纯离线练唱播放，桌面制歌工作台仅在 Windows 桌面端可用'),
          findsOneWidget,
        );
        expect(find.text('返回'), findsOneWidget);
        expect(find.text('开始制作'), findsNothing);
        expect(find.text('搜索多源歌词'), findsNothing);
        expect(engineCalled, isFalse);
      },
    );

    testWidgets(
      'EngineTaskDialog 在 Android 模式下零触发 streamBuilder 并显示守卫弹窗',
      (tester) async {
        final storage = _FakeStorageService();
        final runner = EngineRunner(
          storage: storage,
          isDesktopOverride: false,
        );
        var builderCalled = 0;

        await tester.pumpWidget(
          _wrapWithTheme(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () {
                      EngineTaskDialog.show(
                        context,
                        title: '重新对轴',
                        subtitle: '测试副标题',
                        runner: runner,
                        isDesktopOverride: false,
                        streamBuilder: () {
                          builderCalled += 1;
                          return const Stream<EngineProgressEvent>.empty();
                        },
                      );
                    },
                    child: const Text('打开任务弹窗'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开任务弹窗'));
        await tester.pumpAndSettle();

        expect(builderCalled, 0);
        expect(find.text('该桌面引擎任务仅在 Windows 桌面端可用'), findsOneWidget);
        expect(find.text('关闭'), findsOneWidget);

        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();

        expect(find.text('该桌面引擎任务仅在 Windows 桌面端可用'), findsNothing);
        expect(builderCalled, 0);
      },
    );

    testWidgets(
      'SettingsPage 在 Android 模式下显示守卫页且不暴露 Python 路径或体检按钮',
      (tester) async {
        final storage = _FakeStorageService();
        final runner = EngineRunner(
          storage: storage,
          isDesktopOverride: false,
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            SettingsPage(
              storage: storage,
              engineRunner: runner,
              isDesktopOverride: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('手机端仅提供离线练唱播放，制歌设置仅在 Windows 电脑端可用。'),
          findsOneWidget,
        );
        expect(find.text('一键安装制歌环境'), findsNothing);
        expect(find.text('选择 Python 程序'), findsNothing);
        expect(find.text('检测电脑配置'), findsNothing);
        expect(find.text('查看手动安装教程'), findsNothing);
      },
    );

    testWidgets(
      'SettingsPage 在桌面端未就绪时默认折叠高级选项，展开后可见手动路径按钮',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = _FakeStorageService();
        final runner = EngineRunner(
          storage: storage,
          isDesktopOverride: true,
          fileExists: (_) => false,
          pathFinder: (_) => null,
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            SettingsPage(
              storage: storage,
              engineRunner: runner,
              isDesktopOverride: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('数据目录与制歌环境'), findsOneWidget);
        expect(find.text('重新检测'), findsOneWidget);
        expect(find.text('选择 Python 程序'), findsNothing);
        expect(find.text('选择引擎目录'), findsNothing);

        final advancedTile = find.byKey(const Key('settings_advanced_env_tile'));
        expect(advancedTile, findsOneWidget);
        await tester.ensureVisible(advancedTile);
        await tester.tap(advancedTile);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('选择 Python 程序'), findsOneWidget);
        expect(find.text('选择引擎目录'), findsOneWidget);
      },
    );

    testWidgets(
      'SettingsPage 在桌面端 local_llm 模式下显示手动安装教程入口并弹出含 qwen2.5:7b 的教程弹窗',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = _FakeStorageService(
          engineConfig: const EngineConfigModel(
            analysisProfile: 'local_llm',
          ),
        );
        final runner = EngineRunner(
          storage: storage,
          isDesktopOverride: true,
          fileExists: (_) => false,
          pathFinder: (_) => null,
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            SettingsPage(
              storage: storage,
              engineRunner: runner,
              isDesktopOverride: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final guideBtn = find.byKey(const Key('settings_ollama_guide_btn'));
        await tester.scrollUntilVisible(
          guideBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(guideBtn);
        await tester.pumpAndSettle();
        expect(guideBtn, findsOneWidget);
        await tester.tap(guideBtn);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('ollama pull qwen2.5:7b'), findsOneWidget);
        expect(find.text('ollama pull qwen2.5:3b'), findsOneWidget);
      },
    );

    testWidgets(
      'SettingsPage 桌面端点击一键安装弹出 4 档自选对话框并支持切换选中态与取消关闭',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = _FakeStorageService();
        final runner = EngineRunner(
          storage: storage,
          isDesktopOverride: true,
          fileExists: (_) => false,
          pathFinder: (_) => null,
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            SettingsPage(
              storage: storage,
              engineRunner: runner,
              isDesktopOverride: true,
              setupEnvScriptPathOverride: '/fake/engine/setup_env.ps1',
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final installBtn =
            find.byKey(const Key('settings_one_click_install_env_btn'));
        expect(installBtn, findsOneWidget);

        await tester.ensureVisible(installBtn);
        await tester.tap(installBtn);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('选择要安装的制歌环境'), findsOneWidget);

        final autoCard = find.byKey(const Key('env_profile_auto'));
        final cudaCard = find.byKey(const Key('env_profile_cuda'));
        final cpuCard = find.byKey(const Key('env_profile_cpu'));
        final liteCard = find.byKey(const Key('env_profile_lite'));
        expect(autoCard, findsOneWidget);
        expect(cudaCard, findsOneWidget);
        expect(cpuCard, findsOneWidget);
        expect(liteCard, findsOneWidget);

        expect(find.text('约 3.5～4 GB'), findsOneWidget);
        expect(find.text('约 480 MB'), findsOneWidget);
        expect(find.text('约 100 MB'), findsOneWidget);
        final envDirSection = find.byKey(const Key('env_install_dir_section'));
        expect(envDirSection, findsOneWidget);
        expect(
          find.descendant(
            of: envDirSection,
            matching: find.text('制歌环境存放位置'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: envDirSection,
            matching: find.text('更改位置'),
          ),
          findsOneWidget,
        );

        expect(
          find.descendant(
            of: autoCard,
            matching: find.byIcon(Icons.radio_button_checked_rounded),
          ),
          findsOneWidget,
        );

        await tester.ensureVisible(cpuCard);
        await tester.tap(cpuCard);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(
          find.descendant(
            of: cpuCard,
            matching: find.byIcon(Icons.radio_button_checked_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: autoCard,
            matching: find.byIcon(Icons.radio_button_off_rounded),
          ),
          findsOneWidget,
        );

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('选择要安装的制歌环境'), findsNothing);
      },
    );

    testWidgets(
      'SyncDialog 在 360x640 Android 模式下双主题无溢出且不暴露服务端或桌面引擎信息',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = _FakeStorageService();

        await tester.pumpWidget(
          _wrapWithTheme(
            Scaffold(
              body: SyncDialog(
                storage: storage,
                isDesktopOverride: false,
                autoStartServer: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('连接电脑局域网同步'), findsOneWidget);
        expect(find.text('离线笔记备份'), findsOneWidget);
        expect(find.textContaining('同步服务运行中'), findsNothing);
        expect(find.text('局域网扫码双向同步'), findsNothing);
        expect(find.textContaining('python'), findsNothing);

        // 切换深色主题再次校验无溢出
        await UtaeThemeController.instance.setMode(ThemeMode.dark);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('连接电脑局域网同步'), findsOneWidget);
        expect(find.text('离线笔记备份'), findsOneWidget);
        expect(find.textContaining('同步服务运行中'), findsNothing);
      },
    );

    testWidgets(
      'SyncDialog 在桌面模式下双主题无溢出并展示局域网扫码双向同步与离线笔记备份',
      (tester) async {
        final storage = _FakeStorageService();

        await tester.pumpWidget(
          _wrapWithTheme(
            Scaffold(
              body: SyncDialog(
                storage: storage,
                isDesktopOverride: true,
                autoStartServer: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('局域网扫码双向同步'), findsOneWidget);
        expect(find.text('离线笔记备份'), findsOneWidget);

        // 切换深色主题再次校验无溢出
        await UtaeThemeController.instance.setMode(ThemeMode.dark);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('局域网扫码双向同步'), findsOneWidget);
        expect(find.text('离线笔记备份'), findsOneWidget);
      },
    );

    testWidgets(
      'StudyBookPage 在双主题下正常渲染难句错题本与生词本双 Tab 且不触发 libmpv 初始化',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        const songData = SongData(
          songId: 'song_001',
          meta: SongMeta(
            title: '夜に駆ける',
            artist: 'YOASOBI',
            durationMs: 261000,
          ),
          lines: [
            LineItem(
              id: 'L01',
              startMs: 1000,
              endMs: 4000,
              original: '沈むように溶けてゆくように',
              translationNatural: '仿佛沉沦般仿佛融化般',
            ),
          ],
          vocab: {},
        );
        final notes = UserNotes.empty('song_001').copyWith(
          starredLines: const ['L01'],
          lineMemos: const {'L01': '开头轻声进入'},
        );
        final bundle = LoadedSongBundle(
          songData: songData,
          songDirPath: '/virtual/Utae_Data/songs/song_001',
          userNotes: notes,
        );
        final vocabBook = VocabBook.empty().upsertEntry(
          VocabBookEntry(
            id: VocabBookEntry.buildId(
              songId: 'song_001',
              surface: '沈む',
              reading: 'しずむ',
            ),
            songId: 'song_001',
            songTitle: '夜に駆ける',
            surface: '沈む',
            reading: 'しずむ',
            romaji: 'shizumu',
            pos: '动词',
            meaningInContext: '沉没、沉沦',
            lineId: 'L01',
            lineOriginal: '沈むように溶けてゆくように',
            ttsFile: 'tts/v_001.opus',
            updatedAt: VocabBook.utcNowIso(),
          ),
        );

        final storage = _FakeStorageService(
          entries: const [
            LibraryIndexEntry(
              songId: 'song_001',
              title: '夜に駆ける',
              artist: 'YOASOBI',
              durationMs: 261000,
              audioMode: 'dual',
              alignmentQuality: 'aligned',
            ),
          ],
          notesBySong: {'song_001': notes},
          bundlesBySong: {'song_001': bundle},
          vocabBook: vocabBook,
        );

        final playedPaths = <String>[];
        await tester.pumpWidget(
          _wrapWithTheme(
            StudyBookPage(
              storage: storage,
              onPlayTtsOverride: (path) async => playedPaths.add(path),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('学习本'), findsOneWidget);
        expect(find.text('沈むように溶けてゆくように'), findsOneWidget);
        expect(find.text('开头轻声进入'), findsOneWidget);
        expect(find.text('去练这句'), findsOneWidget);

        // 切换到「生词本」Tab
        await tester.tap(find.text('生词本 (1)'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('沈む'), findsOneWidget);
        expect(find.text('沉没、沉沦'), findsOneWidget);
        expect(find.text('发音'), findsOneWidget);

        await tester.tap(find.text('发音'));
        await tester.pump();
        expect(playedPaths.length, 1);
        expect(playedPaths.first, contains('tts'));

        // 切换深色主题再次验证双主题无溢出
        await UtaeThemeController.instance.setMode(ThemeMode.dark);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('沈む'), findsOneWidget);
      },
    );
  });
}
