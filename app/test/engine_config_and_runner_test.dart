import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:utae/models/engine_config.dart';
import 'package:utae/models/engine_models.dart';
import 'package:utae/services/engine_runner.dart';
import 'package:utae/services/storage.dart';

void main() {
  late Directory tempRoot;
  late StorageService storage;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('utae_m31_test_');
    storage = StorageService(initialDataDir: tempRoot.path);
    await storage.initDataDir();
  });

  tearDown(() async {
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('EngineConfigModel & config.json 无损读写测试', () {
    test('config.json 缺失时返回与引擎一致的安全默认值', () async {
      final cfg = await storage.loadEngineConfig();
      final defaults = EngineConfigModel.defaults();
      expect(cfg.audioProfile, defaults.audioProfile);
      expect(cfg.audioProfile, 'local_cuda');
      expect(cfg.analysisProfile, 'cloud_llm');
      expect(defaults.useCnMirror, isTrue);
      expect(cfg.useCnMirror, isTrue);
      expect(cfg.deepseek.provider, 'deepseek');
      expect(cfg.deepseek.baseUrl, 'https://api.deepseek.com');
      expect(cfg.deepseek.model, 'deepseek-chat');
      expect(cfg.deepseek.apiKey, '');
      expect(cfg.tts.provider, 'auto');
      expect(presetForLlmProvider('glm').defaultModel, 'glm-4-flash');
      expect(await storage.calculateModelsDirSizeBytes(), 0);
    });

    test('显式配置 use_cn_mirror: false 时正确反序列化为 false', () async {
      expect(
        EngineConfigModel.fromJson(const <String, dynamic>{}).useCnMirror,
        isTrue,
      );
      expect(
        EngineConfigModel.fromJson(const {'use_cn_mirror': false}).useCnMirror,
        isFalse,
      );

      final configFile = File(storage.configFilePath);
      await configFile.writeAsString(
        jsonEncode({'use_cn_mirror': false}),
        encoding: utf8,
      );
      final loaded = await storage.loadEngineConfig();
      expect(loaded.useCnMirror, isFalse);
    });

    test('修改保存保留未知键与高级段，且 API Key 读写准确并脱敏 toString', () async {
      final configFile = File(storage.configFilePath);
      await configFile.writeAsString(
        jsonEncode({
          'audio_profile': 'local_cuda',
          'analysis_profile': 'cloud_llm',
          'custom_unknown_flag': 'keep_me',
          'deepseek': {
            'provider': 'deepseek',
            'api_key': 'sk-old-secret',
            'max_tokens': 6144,
            'extra_llm_option': true,
          },
          'whisper': {
            'model_size': 'large-v3-turbo',
            'compute_type': 'int8_float16',
          },
          'bilibili': {
            'cookies_file': 'D:/cookies.txt',
          },
        }),
        encoding: utf8,
      );

      final loaded = await storage.loadEngineConfig();
      expect(loaded.deepseek.apiKey, 'sk-old-secret');

      final updated = loaded.copyWith(
        audioProfile: 'lite_single',
        useCnMirror: true,
        deepseek: loaded.deepseek.copyWith(
          provider: 'glm',
          baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
          model: 'glm-4-flash',
          apiKey: 'sk-super-secret-9999',
        ),
      );

      // 日志脱敏校验：绝不泄露明文 API Key
      expect(updated.toString().contains('sk-super-secret-9999'), isFalse);
      expect(updated.deepseek.toString().contains('sk-super-secret-9999'), isFalse);

      await storage.saveEngineConfig(updated);

      final rawAfter = jsonDecode(
        await configFile.readAsString(encoding: utf8),
      ) as Map<String, dynamic>;

      expect(rawAfter['audio_profile'], 'lite_single');
      expect(rawAfter['use_cn_mirror'], isTrue);
      expect(rawAfter['custom_unknown_flag'], 'keep_me');
      expect((rawAfter['whisper'] as Map)['model_size'], 'large-v3-turbo');
      expect((rawAfter['bilibili'] as Map)['cookies_file'], 'D:/cookies.txt');

      final deepseekMap = rawAfter['deepseek'] as Map<String, dynamic>;
      expect(deepseekMap['provider'], 'glm');
      expect(deepseekMap['api_key'], 'sk-super-secret-9999');
      expect(deepseekMap['max_tokens'], 6144);
      expect(deepseekMap['extra_llm_option'], isTrue);

      // 统计 models/ 占用
      final modelFile = File(p.join(storage.modelsDirPath, 'torch', 'dummy.bin'));
      await modelFile.parent.create(recursive: true);
      await modelFile.writeAsBytes(List<int>.filled(2048, 1));
      expect(await storage.calculateModelsDirSizeBytes(), 2048);
    });

    test('demucs 为 const 不可变 Map 时 fromJson 与 toMergedJson 无损写入 model_name 且不改原对象', () {
      const existingDemucs = <String, dynamic>{
        'device': 'cuda',
        'onnx_model_path': 'E:/Utae_Data/models/mdx.onnx',
        'model_name': 'htdemucs',
      };
      const existingJson = <String, dynamic>{
        'audio_profile': 'local_cuda',
        'demucs': existingDemucs,
      };

      final parsed = EngineConfigModel.fromJson(existingJson);
      expect(parsed.demucsModel, 'htdemucs');

      final updated = parsed.copyWith(demucsModel: 'bs_roformer');
      final merged = updated.toMergedJson(existingJson);

      expect(existingDemucs['model_name'], 'htdemucs');
      expect(existingJson['demucs'], same(existingDemucs));

      final mergedDemucs = merged['demucs'] as Map<String, dynamic>;
      expect(mergedDemucs['device'], 'cuda');
      expect(mergedDemucs['onnx_model_path'], 'E:/Utae_Data/models/mdx.onnx');
      expect(mergedDemucs['model_name'], 'bs_roformer');
    });
  });

  group('EngineRunner 三级路径探测优先级与空壳 .venv 拦截测试', () {
    String venvPy(String engineDir) => Platform.isWindows
        ? p.join(engineDir, '.venv', 'Scripts', 'python.exe')
        : p.join(engineDir, '.venv', 'bin', 'python');

    Set<String> venvCoreDeps(String engineDir) {
      final siteDir = Platform.isWindows
          ? p.join(engineDir, '.venv', 'Lib', 'site-packages')
          : p.join(engineDir, '.venv', 'lib', 'python3.11', 'site-packages');
      return <String>{
        p.normalize(p.join(siteDir, 'httpx', '__init__.py')),
        p.normalize(p.join(siteDir, 'pydantic', '__init__.py')),
      };
    }

    test('优先级：手动覆盖 > 同级打包 > 开发期上级 > 有效 .venv + uv > 缺失指引', () {
      final exePath = p.join('D:', 'UtaeApp', 'bin', 'utae.exe');
      final bundledEngine = p.join('D:', 'UtaeApp', 'bin', 'engine');
      final parentEngine = p.join('D:', 'UtaeApp', 'engine');
      final manualEngine = p.join('E:', 'custom_engine');
      final manualPy = p.join('E:', 'custom_py', 'python.exe');

      // 0. 手动覆盖优先于一切
      final manualSet = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualEngine, 'main.py')),
        p.normalize(venvPy(bundledEngine)),
        p.normalize(p.join(bundledEngine, 'main.py')),
        ...venvCoreDeps(bundledEngine),
      };
      final rManual = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'UtaeApp', 'bin'),
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualEngine,
        fileExists: (path) => manualSet.contains(p.normalize(path)),
      );
      final envManual = rManual.detectEnvironment();
      expect(envManual.isReady, isTrue);
      expect(envManual.source, EngineEnvironmentSource.manual);
      expect(envManual.pythonExecutable, p.normalize(manualPy));

      // 1. 同级打包目录（需同时具备 python.exe 与核心依赖）
      final bundledSet = <String>{
        p.normalize(venvPy(bundledEngine)),
        p.normalize(p.join(bundledEngine, 'main.py')),
        ...venvCoreDeps(bundledEngine),
        p.normalize(venvPy(parentEngine)),
        p.normalize(p.join(parentEngine, 'main.py')),
        ...venvCoreDeps(parentEngine),
      };
      final rBundled = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'UtaeApp', 'bin'),
        fileExists: (path) => bundledSet.contains(p.normalize(path)),
      );
      final envBundled = rBundled.detectEnvironment();
      expect(envBundled.isReady, isTrue);
      expect(envBundled.source, EngineEnvironmentSource.bundled);

      // 2. 开发期向上级目录探测
      final devSet = <String>{
        p.normalize(venvPy(parentEngine)),
        p.normalize(p.join(parentEngine, 'main.py')),
        ...venvCoreDeps(parentEngine),
      };
      final rDev = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'UtaeApp', 'bin'),
        fileExists: (path) => devSet.contains(p.normalize(path)),
      );
      final envDev = rDev.detectEnvironment();
      expect(envDev.isReady, isTrue);
      expect(envDev.source, EngineEnvironmentSource.devParent);

      // 3. 仅当 engineDir/.venv 本身具备核心依赖时才允许走 uv run --no-sync
      final validDepsUvSet = <String>{
        p.normalize(p.join(bundledEngine, 'main.py')),
        ...venvCoreDeps(bundledEngine),
      };
      final rUv = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'UtaeApp', 'bin'),
        fileExists: (path) => validDepsUvSet.contains(p.normalize(path)),
        pathFinder: (name) => name == 'uv' ? 'C:/Tools/uv.exe' : null,
      );
      final envUv = rUv.detectEnvironment();
      expect(envUv.isReady, isTrue);
      expect(envUv.source, EngineEnvironmentSource.systemPath);
      expect(envUv.usesUv, isTrue);

      // 4. 缺失时给出中文指引
      final rMissing = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'UtaeApp', 'bin'),
        fileExists: (_) => false,
        pathFinder: (_) => null,
      );
      final envMissing = rMissing.detectEnvironment();
      expect(envMissing.isReady, isFalse);
      expect(envMissing.source, EngineEnvironmentSource.missing);
      expect(envMissing.guidanceMessage, isNotEmpty);

      // 5. Android / 非桌面平台禁止探测与运行
      final rAndroid = EngineRunner(
        storage: storage,
        isDesktopOverride: false,
      );
      expect(rAndroid.detectEnvironment().isReady, isFalse);
      expect(
        () => rAndroid.probeHardware(),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('便携包无 .venv 或仅存在空壳 .venv 时拦截 uv 回退，返回 missing 与中文指引', () {
      final exePath = p.join('D:', 'Portable', 'utae.exe');
      final bundledEngine = p.join('D:', 'Portable', 'engine');

      // 场景 A: 便携包仅有 engine/main.py（无 .venv），即使 PATH 有 uv 也必须拦截
      final portableOnlyMain = <String>{
        p.normalize(p.join(bundledEngine, 'main.py')),
      };
      final rNoVenv = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'Portable'),
        fileExists: (path) => portableOnlyMain.contains(p.normalize(path)),
        pathFinder: (name) => name == 'uv' ? 'C:/Tools/uv.exe' : null,
      );
      final envNoVenv = rNoVenv.detectEnvironment();
      expect(envNoVenv.isReady, isFalse);
      expect(envNoVenv.source, EngineEnvironmentSource.missing);
      expect(envNoVenv.usesUv, isFalse);
      expect(envNoVenv.guidanceMessage, contains('尚未安装制歌环境'));
      expect(envNoVenv.guidanceMessage, contains('一键安装制歌环境'));

      // 场景 B: 存在空壳 .venv（有 python.exe 但 Lib/site-packages 缺少 httpx/pydantic）
      final shellVenvFiles = <String>{
        p.normalize(p.join(bundledEngine, 'main.py')),
        p.normalize(venvPy(bundledEngine)),
      };
      final rShellVenv = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'Portable'),
        fileExists: (path) => shellVenvFiles.contains(p.normalize(path)),
        pathFinder: (name) => name == 'uv' ? 'C:/Tools/uv.exe' : null,
      );
      final envShellVenv = rShellVenv.detectEnvironment();
      expect(envShellVenv.isReady, isFalse);
      expect(envShellVenv.source, EngineEnvironmentSource.missing);
      expect(envShellVenv.usesUv, isFalse);
      expect(envShellVenv.guidanceMessage, contains('缺少核心依赖'));
    });

    test('程序目录仅有 engine/main.py 时自动识别 storage.dataDir/runtime/.venv', () {
      final exePath = p.join('C:', 'UtaeApp', 'utae.exe');
      final bundledEngine = p.join('C:', 'UtaeApp', 'engine');
      final runtimeDir = p.join(tempRoot.path, 'runtime');
      final runtimeVenvPy = venvPy(runtimeDir);

      // 场景 A: runtime/.venv 完整包含 python 与 httpx/pydantic 核心依赖
      final runtimeReadyFiles = <String>{
        p.normalize(p.join(bundledEngine, 'main.py')),
        p.normalize(runtimeVenvPy),
        ...venvCoreDeps(runtimeDir),
      };
      final rRuntimeReady = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('C:', 'UtaeApp'),
        fileExists: (path) => runtimeReadyFiles.contains(p.normalize(path)),
        pathFinder: (name) => name == 'uv' ? 'C:/Tools/uv.exe' : null,
      );
      final envReady = rRuntimeReady.detectEnvironment();
      expect(envReady.isReady, isTrue);
      expect(envReady.source, EngineEnvironmentSource.dataDirRuntime);
      expect(envReady.sourceLabel, '数据目录独立环境');
      expect(envReady.usesUv, isFalse);
      expect(envReady.pythonExecutable, p.normalize(runtimeVenvPy));
      expect(envReady.engineDir, p.normalize(bundledEngine));
      expect(
        envReady.mainScriptPath,
        p.normalize(p.join(bundledEngine, 'main.py')),
      );

      // 场景 B: runtime/.venv 为空壳（缺少 httpx/pydantic）时不得误判就绪
      final runtimeShellFiles = <String>{
        p.normalize(p.join(bundledEngine, 'main.py')),
        p.normalize(runtimeVenvPy),
      };
      final rRuntimeShell = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('C:', 'UtaeApp'),
        fileExists: (path) => runtimeShellFiles.contains(p.normalize(path)),
        pathFinder: (name) => name == 'uv' ? 'C:/Tools/uv.exe' : null,
      );
      final envShell = rRuntimeShell.detectEnvironment();
      expect(envShell.isReady, isFalse);
      expect(envShell.source, EngineEnvironmentSource.missing);
      expect(envShell.usesUv, isFalse);
      expect(envShell.guidanceMessage, contains('缺少核心依赖'));
    });
  });

  group('stdout 多形态 JSON 容错与响应模型反序列化测试', () {
    test('兼容多行缩进 JSON、单行 JSONL 及前置杂讯行', () {
      // 1. 完整多行缩进 JSON
      const prettyJson = '''
{
  "ok": true,
  "checks": []
}
''';
      expect(EngineRunner.parseJsonObjectFromStdout(prettyJson)?['ok'], isTrue);

      // 2. 单行 JSONL
      const singleLine = '{"job_id":"1","stage":"completed","progress":1.0,"message":"done"}';
      expect(
        EngineRunner.parseJsonObjectFromStdout(singleLine)?['stage'],
        'completed',
      );

      // 3. 前置非 JSON 杂讯（含未闭合引号）+ 尾部单行 JSONL
      const noisyJsonl = '''
[WARN] third-party "unclosed quote noise
loading something...
{"job_id":"search_lyrics","stage":"completed","progress":1.0,"message":"ok","candidates":[]}
''';
      expect(
        EngineRunner.parseJsonObjectFromStdout(noisyJsonl)?['job_id'],
        'search_lyrics',
      );

      // 4. 前置非 JSON 杂讯（含未闭合引号）+ 尾部多行缩进 JSON
      const noisyPretty = '''
Warning: "dangling quote in noise
{
  "ok": false,
  "checks": [
    {"name": "cloud_llm_key", "status": "error", "message": "缺少密钥"}
  ],
  "errors": ["缺少密钥"],
  "warnings": []
}
''';
      final parsedNoisyPretty =
          EngineRunner.parseJsonObjectFromStdout(noisyPretty);
      expect(parsedNoisyPretty, isNotNull);
      expect(parsedNoisyPretty!['ok'], isFalse);
      expect((parsedNoisyPretty['checks'] as List).length, 1);

      // 5. 流式进度行忽略杂讯
      expect(EngineRunner.parseProgressEventLine('random log line'), isNull);
      final evt = EngineRunner.parseProgressEventLine(singleLine);
      expect(evt, isNotNull);
      expect(evt!.isCompleted, isTrue);
    });

    test('checkConfig 容忍 exitCode == 1 的合法诊断报告，仅对异常事件抛错', () async {
      final manualPy = p.join('E:', 'py', 'python.exe');
      final manualDir = p.join('E:', 'engine');
      final validFiles = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualDir, 'main.py')),
      };

      // 场景 A: exitCode == 1 但 stdout 是合法 CheckConfigReport (ok == false)
      final runnerReportExit1 = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        commandExecutor: (exe, args, {workingDirectory, environment, timeout}) async {
          expect(args, contains('--check-config'));
          expect(args, contains('--deep'));
          expect(args, contains('--data-dir'));
          expect(environment?['PYTHONUTF8'], '1');
          return RawCommandResult(
            exitCode: 1,
            stdoutText: jsonEncode({
              'ok': false,
              'profile': {'audio_profile': 'local_cuda'},
              'models_dir': p.join(tempRoot.path, 'models'),
              'checks': [
                {
                  'name': 'cloud_llm_key',
                  'status': 'error',
                  'message': '未配置 DeepSeek API Key。',
                  'hint': '请填写 deepseek.api_key',
                },
              ],
              'errors': ['未配置 DeepSeek API Key。'],
              'warnings': [],
            }),
            stderrTail: '',
          );
        },
      );

      final report = await runnerReportExit1.checkConfig(deep: true);
      expect(report.ok, isFalse);
      expect(report.checks.length, 1);
      expect(report.checks.first.status, 'error');
      expect(report.checks.first.hint, '请填写 deepseek.api_key');

      // 场景 B: exitCode == 1 且 stdout 为未捕获异常 failed 事件 -> 必须抛 EngineExecutionException
      final runnerCrash = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        commandExecutor: (exe, args, {workingDirectory, environment, timeout}) async {
          return RawCommandResult(
            exitCode: 1,
            stdoutText: jsonEncode({
              'job_id': 'check_config',
              'stage': 'failed',
              'progress': 1.0,
              'message': 'check_config 执行失败: boom',
              'error': 'boom',
            }),
            stderrTail: 'Traceback...',
          );
        },
      );

      await expectLater(
        () => runnerCrash.checkConfig(deep: true),
        throwsA(isA<EngineExecutionException>()),
      );
    });

    test('probeHardware 与 searchLyrics 响应模型反序列化正确', () async {
      final manualPy = p.join('E:', 'py', 'python.exe');
      final manualDir = p.join('E:', 'engine');
      final validFiles = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualDir, 'main.py')),
      };

      final runner = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        commandExecutor: (exe, args, {workingDirectory, environment, timeout}) async {
          if (args.contains('--probe')) {
            return RawCommandResult(
              exitCode: 0,
              stdoutText: jsonEncode({
                'hardware': {
                  'platform': 'win32',
                  'python_version': '3.11.9',
                  'cpu_cores': 12,
                  'ram_total_mb': 32768,
                  'ram_available_mb': 16000,
                  'data_dir': tempRoot.path,
                  'models_dir': p.join(tempRoot.path, 'models'),
                  'disk_free_mb': 50000,
                  'disk_free_gb': 48.8,
                  'nvidia_gpu': {
                    'detected': true,
                    'name': 'RTX 4060 Ti',
                    'vram_mb': 8192,
                    'cuda_available': true,
                  },
                  'directml': {
                    'supported_os': true,
                    'ort_directml_installed': false,
                    'onnx_providers': [],
                    'separator_model_present': false,
                    'model_contract': 'contract',
                  },
                  'local_llm_service': {
                    'running': false,
                    'service_type': '',
                    'base_url': 'http://127.0.0.1:11434/v1',
                    'models': [],
                  },
                  'installed_extras': {'cuda': true},
                  'ffmpeg': {'available': true, 'path': 'ffmpeg.exe'},
                },
                'recommended_preset_id': 'cuda_cloud',
                'presets': [
                  {
                    'id': 'cuda_cloud',
                    'name': '本地满血 + 云端翻译',
                    'audio_profile': 'local_cuda',
                    'analysis_profile': 'cloud_llm',
                    'tts_provider': 'edge_tts',
                    'available': true,
                    'unavailable_reason': '',
                    'estimated_download_mb': 4200,
                    'estimated_time_desc': '约 30~45 秒/首',
                    'capabilities': ['双轨分离'],
                    'limitations': ['需要独显'],
                    'required_api_keys': ['deepseek.api_key'],
                    'recommended': true,
                  },
                ],
              }),
              stderrTail: '',
            );
          }

          return RawCommandResult(
            exitCode: 0,
            stdoutText: jsonEncode({
              'job_id': 'search_lyrics',
              'stage': 'completed',
              'progress': 1.0,
              'message': 'ok',
              'query': '夜に駆ける',
              'candidates': [
                {
                  'id': 'netease:1409311773',
                  'source': 'netease',
                  'title': '夜に駆ける',
                  'artist': 'YOASOBI',
                  'album': 'THE BOOK',
                  'duration_ms': 261000,
                  'line_count': 42,
                  'has_timestamps': true,
                  'preview_lines': ['沈むように溶けてゆくように'],
                  'lrc_text': '[00:12.40]沈むように溶けてゆくように',
                  'netease_id': 1409311773,
                  'duration_delta_sec': 1.0,
                  'duration_mismatch_warning': false,
                },
              ],
            }),
            stderrTail: '',
          );
        },
      );

      final probe = await runner.probeHardware();
      expect(probe.hardware.nvidiaGpu.name, 'RTX 4060 Ti');
      expect(probe.recommendedPreset?.id, 'cuda_cloud');

      final search = await runner.searchLyrics(
        query: '夜に駆ける',
        durationSec: 260,
        limit: 5,
      );
      expect(search.query, '夜に駆ける');
      expect(search.candidates.length, 1);
      expect(search.candidates.first.neteaseId, 1409311773);
      expect(search.candidates.first.durationMismatchWarning, isFalse);
    });

    test('inspectMedia 与 exportUtae CLI 参数拼接与响应反序列化正确', () async {
      final manualPy = p.join('E:', 'py', 'python.exe');
      final manualDir = p.join('E:', 'engine');
      final validFiles = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualDir, 'main.py')),
      };
      final recordedCalls = <List<String>>[];

      final runner = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        commandExecutor: (exe, args, {workingDirectory, environment, timeout}) async {
          recordedCalls.add(List<String>.from(args));
          if (args.contains('--inspect-media')) {
            return RawCommandResult(
              exitCode: 0,
              stdoutText: jsonEncode({
                'title': '夜に駆ける',
                'artist': 'YOASOBI',
                'duration_sec': 261.4,
                'source_type': 'url',
                'thumbnail_url': 'https://example.com/thumb.jpg',
              }),
              stderrTail: '',
            );
          }
          if (args.contains('--export')) {
            return RawCommandResult(
              exitCode: 0,
              stdoutText: jsonEncode({
                'job_id': 'export',
                'stage': 'completed',
                'progress': 1.0,
                'message': '已导出 .utae 文件',
                'song_id': 'song_20261202_001',
              }),
              stderrTail: '',
            );
          }
          return const RawCommandResult(exitCode: 1, stdoutText: '', stderrTail: '');
        },
      );

      final inspected = await runner.inspectMedia(
        url: 'https://www.bilibili.com/video/BV1test',
      );
      expect(inspected.title, '夜に駆ける');
      expect(inspected.artist, 'YOASOBI');
      expect(inspected.durationSec, 261.4);
      expect(inspected.sourceType, 'url');
      expect(inspected.thumbnailUrl, 'https://example.com/thumb.jpg');
      expect(recordedCalls.first, containsAllInOrder(['--inspect-media', '--url', 'https://www.bilibili.com/video/BV1test']));

      final exported = await runner.exportUtae(
        'song_20261202_001',
        p.join('D:', 'Exports', 'song.utae'),
      );
      expect(exported.isCompleted, isTrue);
      expect(exported.songId, 'song_20261202_001');
      expect(
        recordedCalls.last,
        containsAllInOrder(['--export', 'song_20261202_001', '--out', p.join('D:', 'Exports', 'song.utae')]),
      );
    });

    test('createSongStream / upgradeAudioStream / upgradeAnalysisStream 参数拼接与进度流解析正确', () async {
      final manualPy = p.join('E:', 'py', 'python.exe');
      final manualDir = p.join('E:', 'engine');
      final validFiles = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualDir, 'main.py')),
      };
      final streamCalls = <({List<String> args, Duration? timeout})>[];

      final runner = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        streamExecutor: (exe, args, {workingDirectory, environment, timeout}) async* {
          streamCalls.add((args: List<String>.from(args), timeout: timeout));
          if (args.contains('--upgrade-audio')) {
            yield const EngineProgressEvent(
              jobId: 'upgrade_audio',
              stage: 'separating',
              progress: 0.4,
              message: '正在分离双轨...',
            );
            yield const EngineProgressEvent(
              jobId: 'upgrade_audio',
              stage: 'completed',
              progress: 1.0,
              message: '升级完成',
              songId: 'song_001',
              notesMayBeStale: true,
            );
            return;
          }
          if (args.contains('--upgrade-analysis')) {
            yield const EngineProgressEvent(
              jobId: 'upgrade_analysis',
              stage: 'completed',
              progress: 1.0,
              message: '重析完成',
              songId: 'song_001',
              notesMayBeStale: true,
            );
            return;
          }
          yield const EngineProgressEvent(
            jobId: '1',
            stage: 'downloading',
            progress: 0.1,
            message: '正在下载音频...',
          );
          yield const EngineProgressEvent(
            jobId: '1',
            stage: 'completed',
            progress: 1.0,
            message: '制歌完成',
            songId: 'song_20261204_001',
          );
        },
      );

      // 1. createSongStream 默认无超时，完整拼接可选参数
      final createEvents = await runner
          .createSongStream(
            url: 'https://www.bilibili.com/video/BV1demo',
            lyricsPath: p.join('C:', 'Temp', 'locked.lrc'),
            title: '夜に駆ける',
            artist: 'YOASOBI',
            coverPath: p.join('D:', 'cover.jpg'),
            skipTts: true,
            allowWhisperFallback: true,
          )
          .toList();
      expect(createEvents.length, 2);
      expect(createEvents.last.isCompleted, isTrue);
      expect(createEvents.last.songId, 'song_20261204_001');
      expect(streamCalls[0].timeout, isNull);
      expect(
        streamCalls[0].args,
        containsAll([
          '--url',
          'https://www.bilibili.com/video/BV1demo',
          '--lyrics',
          p.join('C:', 'Temp', 'locked.lrc'),
          '--title',
          '夜に駆ける',
          '--artist',
          'YOASOBI',
          '--cover',
          p.join('D:', 'cover.jpg'),
          '--skip-tts',
          '--allow-whisper-fallback',
        ]),
      );

      // 2. upgradeAudioStream 默认无超时并正确解析 notesMayBeStale
      final upAudioEvents = await runner.upgradeAudioStream('song_001').toList();
      expect(upAudioEvents.last.isCompleted, isTrue);
      expect(upAudioEvents.last.notesMayBeStale, isTrue);
      expect(streamCalls[1].timeout, isNull);
      expect(streamCalls[1].args, containsAllInOrder(['--upgrade-audio', 'song_001']));

      // 3. upgradeAnalysisStream 默认无超时，不传 --lyrics
      final upAnalysisEvents =
          await runner.upgradeAnalysisStream('song_001').toList();
      expect(upAnalysisEvents.last.isCompleted, isTrue);
      expect(upAnalysisEvents.last.notesMayBeStale, isTrue);
      expect(streamCalls[2].timeout, isNull);
      expect(streamCalls[2].args, containsAllInOrder(['--upgrade-analysis', 'song_001']));
      expect(streamCalls[2].args, isNot(contains('--lyrics')));
    });

    test('realignSongStream passes --realign and preserves notesMayBeStale', () async {
      final manualPy = p.join('E:', 'py', 'python.exe');
      final manualDir = p.join('E:', 'engine');
      final validFiles = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualDir, 'main.py')),
      };
      final streamCalls = <({List<String> args, Duration? timeout})>[];

      final runner = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        streamExecutor: (exe, args, {workingDirectory, environment, timeout}) async* {
          streamCalls.add((args: List<String>.from(args), timeout: timeout));
          yield const EngineProgressEvent(
            jobId: 'realign',
            stage: 'aligning',
            progress: 0.4,
            message: '正在重新执行 Whisper 语音对齐...',
          );
          yield const EngineProgressEvent(
            jobId: 'realign',
            stage: 'completed',
            progress: 1.0,
            message: '重新对轴完成',
            songId: 'song_001',
            notesMayBeStale: true,
          );
        },
      );

      final events =
          await runner.realignSongStream(songId: 'song_001').toList();
      expect(events.length, 2);
      expect(events.last.isCompleted, isTrue);
      expect(events.last.songId, 'song_001');
      expect(events.last.notesMayBeStale, isTrue);
      expect(streamCalls.length, 1);
      expect(streamCalls.first.timeout, isNull);
      expect(
        streamCalls.first.args,
        containsAllInOrder(['--realign', 'song_001']),
      );
    });

    test('createSongStream 传入 demucsModel 时正确拼接 --demucs-model 参数', () async {
      final manualPy = p.join('E:', 'py', 'python.exe');
      final manualDir = p.join('E:', 'engine');
      final validFiles = <String>{
        p.normalize(manualPy),
        p.normalize(p.join(manualDir, 'main.py')),
      };
      final streamCalls = <({List<String> args, Duration? timeout})>[];

      final runner = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        initialManualPythonPath: manualPy,
        initialManualEngineDir: manualDir,
        fileExists: (path) => validFiles.contains(p.normalize(path)),
        streamExecutor: (exe, args, {workingDirectory, environment, timeout}) async* {
          streamCalls.add((args: List<String>.from(args), timeout: timeout));
          yield const EngineProgressEvent(
            jobId: '1',
            stage: 'completed',
            progress: 1.0,
            message: '制歌完成',
            songId: 'song_20261207_001',
          );
        },
      );

      final events = await runner
          .createSongStream(
            url: 'https://www.bilibili.com/video/BV1miku',
            demucsModel: 'bs_roformer',
          )
          .toList();
      expect(events.length, 1);
      expect(events.last.isCompleted, isTrue);
      expect(streamCalls.length, 1);
      expect(
        streamCalls.first.args,
        containsAllInOrder(['--demucs-model', 'bs_roformer']),
      );
    });
  });
}
