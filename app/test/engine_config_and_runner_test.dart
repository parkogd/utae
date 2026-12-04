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
      expect(cfg.useCnMirror, isFalse);
      expect(cfg.deepseek.provider, 'deepseek');
      expect(cfg.deepseek.baseUrl, 'https://api.deepseek.com');
      expect(cfg.deepseek.model, 'deepseek-chat');
      expect(cfg.deepseek.apiKey, '');
      expect(cfg.tts.provider, 'auto');
      expect(presetForLlmProvider('glm').defaultModel, 'glm-4-flash');
      expect(await storage.calculateModelsDirSizeBytes(), 0);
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
  });

  group('EngineRunner 三级路径探测优先级测试', () {
    String venvPy(String engineDir) => Platform.isWindows
        ? p.join(engineDir, '.venv', 'Scripts', 'python.exe')
        : p.join(engineDir, '.venv', 'bin', 'python');

    test('优先级：手动覆盖 > 同级打包 > 开发期上级 > 系统 PATH (uv/python) > 缺失指引', () {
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

      // 1. 同级打包目录
      final bundledSet = <String>{
        p.normalize(venvPy(bundledEngine)),
        p.normalize(p.join(bundledEngine, 'main.py')),
        p.normalize(venvPy(parentEngine)),
        p.normalize(p.join(parentEngine, 'main.py')),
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

      // 3. 系统 PATH 兜底（存在 engine/main.py + PATH 中有 uv）
      final portableSet = <String>{
        p.normalize(p.join(bundledEngine, 'main.py')),
      };
      final rUv = EngineRunner(
        storage: storage,
        isDesktopOverride: true,
        resolvedExecutableOverride: exePath,
        currentDirectoryOverride: p.join('D:', 'UtaeApp', 'bin'),
        fileExists: (path) => portableSet.contains(p.normalize(path)),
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
  });
}
