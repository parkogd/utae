import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/engine_models.dart';
import 'storage.dart';

/// 可注入的子进程执行结果（便于无真实 Python 环境时做确定性单测）。
class RawCommandResult {
  final int exitCode;
  final String stdoutText;
  final String stderrTail;

  const RawCommandResult({
    required this.exitCode,
    required this.stdoutText,
    required this.stderrTail,
  });
}

typedef FileExistsChecker = bool Function(String path);
typedef PathExecutableFinder = String? Function(String executableName);
typedef CommandExecutor = Future<RawCommandResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  Duration? timeout,
});
typedef StreamCommandExecutor = Stream<EngineProgressEvent> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  Duration? timeout,
});

/// Windows/桌面端专属：按需拉起 Python 制歌引擎子进程与流式 JSON 解析服务。
///
/// 严守架构红线：
/// - Android 端严禁调用任何子进程，所有执行方法在非桌面平台均直接拒绝；
/// - 零常驻：单次命令或任务流结束即退出释放显存；
/// - 手动覆盖的 python / engine 路径仅持久化在 SharedPreferences，绝不污染 `Utae_Data/config.json`。
class EngineRunner {
  static const String prefPythonOverrideKey = 'utae_engine_python_override';
  static const String prefEngineDirOverrideKey = 'utae_engine_dir_override';
  static const int _maxStderrTailLines = 40;
  static const List<String> _coreVenvPackages = ['httpx', 'pydantic'];

  final StorageService storage;
  final bool? _isDesktopOverride;
  final String? _resolvedExecutableOverride;
  final String? _currentDirectoryOverride;
  final FileExistsChecker _fileExists;
  final PathExecutableFinder? _pathFinder;
  final CommandExecutor? _commandExecutor;
  final StreamCommandExecutor? _streamExecutor;

  String? _manualPythonPath;
  String? _manualEngineDir;
  Process? _activeProcess;

  EngineRunner({
    required this.storage,
    bool? isDesktopOverride,
    String? resolvedExecutableOverride,
    String? currentDirectoryOverride,
    FileExistsChecker? fileExists,
    PathExecutableFinder? pathFinder,
    CommandExecutor? commandExecutor,
    StreamCommandExecutor? streamExecutor,
    String? initialManualPythonPath,
    String? initialManualEngineDir,
  })  : _isDesktopOverride = isDesktopOverride,
        _resolvedExecutableOverride = resolvedExecutableOverride,
        _currentDirectoryOverride = currentDirectoryOverride,
        _fileExists = fileExists ?? _defaultFileExists,
        _pathFinder = pathFinder,
        _commandExecutor = commandExecutor,
        _streamExecutor = streamExecutor,
        _manualPythonPath = initialManualPythonPath,
        _manualEngineDir = initialManualEngineDir;

  bool get isDesktopPlatform =>
      _isDesktopOverride ??
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  String? get manualPythonPath => _manualPythonPath;
  String? get manualEngineDir => _manualEngineDir;
  bool get hasManualOverride =>
      (_manualPythonPath?.trim().isNotEmpty ?? false) ||
      (_manualEngineDir?.trim().isNotEmpty ?? false);

  static bool _defaultFileExists(String path) => File(path).existsSync();

  /// 从 SharedPreferences 载入用户手动指定的 Python 与 engine 目录覆盖项。
  Future<void> loadOverrides() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final py = prefs.getString(prefPythonOverrideKey)?.trim();
      final dir = prefs.getString(prefEngineDirOverrideKey)?.trim();
      _manualPythonPath = (py == null || py.isEmpty) ? null : py;
      _manualEngineDir = (dir == null || dir.isEmpty) ? null : dir;
    } catch (_) {
      // 单测环境无 SharedPreferences 插件时保持内存值
    }
  }

  /// 保存手动指定的 Python 与 engine 目录到 SharedPreferences（不写入 config.json）。
  Future<void> saveOverrides({
    String? pythonExecutable,
    String? engineDir,
  }) async {
    final normPy = pythonExecutable?.trim();
    final normDir = engineDir?.trim();
    _manualPythonPath = (normPy == null || normPy.isEmpty) ? null : normPy;
    _manualEngineDir = (normDir == null || normDir.isEmpty) ? null : normDir;

    try {
      final prefs = await SharedPreferences.getInstance();
      if (_manualPythonPath == null) {
        await prefs.remove(prefPythonOverrideKey);
      } else {
        await prefs.setString(prefPythonOverrideKey, _manualPythonPath!);
      }
      if (_manualEngineDir == null) {
        await prefs.remove(prefEngineDirOverrideKey);
      } else {
        await prefs.setString(prefEngineDirOverrideKey, _manualEngineDir!);
      }
    } catch (_) {
      // 单测环境忽略
    }
  }

  /// 清除手动覆盖，恢复三级自动探测。
  Future<void> clearOverrides() async {
    await saveOverrides(pythonExecutable: null, engineDir: null);
  }

  /// 执行三级自动探测 + 手动覆盖解析，返回结构化环境状态与中文指引。
  EngineEnvironmentStatus detectEnvironment() {
    if (!isDesktopPlatform) {
      return const EngineEnvironmentStatus(
        isReady: false,
        source: EngineEnvironmentSource.missing,
        guidanceMessage: '手机端仅提供离线练唱，制歌功能请在 Windows 电脑端使用。',
      );
    }

    // 0. 手动覆盖优先
    if (hasManualOverride) {
      final py = _manualPythonPath?.trim() ?? '';
      final dir = _manualEngineDir?.trim() ?? '';
      final mainPy = dir.isNotEmpty ? p.join(dir, 'main.py') : '';
      final pyExists = py.isNotEmpty && _fileExists(py);
      final mainExists = mainPy.isNotEmpty && _fileExists(mainPy);
      if (pyExists && mainExists) {
        return EngineEnvironmentStatus(
          isReady: true,
          source: EngineEnvironmentSource.manual,
          pythonExecutable: p.normalize(py),
          engineDir: p.normalize(dir),
          mainScriptPath: p.normalize(mainPy),
        );
      }
      final missingParts = <String>[];
      if (!pyExists) {
        missingParts.add('Python 程序不存在');
      }
      if (!mainExists) {
        missingParts.add('引擎目录缺少核心文件');
      }
      return EngineEnvironmentStatus(
        isReady: false,
        source: EngineEnvironmentSource.missing,
        pythonExecutable: py.isEmpty ? null : py,
        engineDir: dir.isEmpty ? null : dir,
        guidanceMessage:
            '手动选择的路径无效（${missingParts.join('，')}）。请重新选择，或点击「恢复自动查找」。',
      );
    }

    final exeDir = p.dirname(
      _resolvedExecutableOverride ?? Platform.resolvedExecutable,
    );
    final currentDir = _currentDirectoryOverride ?? Directory.current.path;
    final searchRoots = <String>[exeDir, currentDir];
    final bundledEngineDir = p.join(exeDir, 'engine');
    final bundledVenvPy = _venvPythonPath(bundledEngineDir);
    final bundledMain = p.join(bundledEngineDir, 'main.py');

    // 先定位可用 engine/main.py（优先 <exeDir>/engine/main.py，否则向上 8 层探测开发工作区）
    final portableEngineDir = _findEngineDirWithMain(
      bundledEngineDir,
      searchRoots,
    );

    // 1. 数据目录外置独立环境：<storage.dataDir>/runtime/.venv（重装软件或换便携包无缝复用）
    final dataDir = storage.dataDir?.trim();
    final runtimeDir =
        (dataDir != null && dataDir.isNotEmpty) ? p.join(dataDir, 'runtime') : null;
    if (portableEngineDir != null && runtimeDir != null) {
      final runtimeVenvPy = _venvPythonPath(runtimeDir);
      if (_fileExists(runtimeVenvPy) && _hasValidVenvDependencies(runtimeDir)) {
        return EngineEnvironmentStatus(
          isReady: true,
          source: EngineEnvironmentSource.dataDirRuntime,
          pythonExecutable: p.normalize(runtimeVenvPy),
          engineDir: portableEngineDir,
          mainScriptPath: p.normalize(p.join(portableEngineDir, 'main.py')),
        );
      }
    }

    // 2. 同级打包目录：<exeDir>/engine/.venv/Scripts/python.exe + 核心依赖 + <exeDir>/engine/main.py
    if (_isValidVenvEngine(bundledEngineDir)) {
      return EngineEnvironmentStatus(
        isReady: true,
        source: EngineEnvironmentSource.bundled,
        pythonExecutable: p.normalize(bundledVenvPy),
        engineDir: p.normalize(bundledEngineDir),
        mainScriptPath: p.normalize(bundledMain),
      );
    }

    // 3. 开发期向上级目录探测（从可执行文件目录与当前工作目录逐级向上）
    for (final root in searchRoots) {
      final hit = _searchParentForVenvEngine(root);
      if (hit != null) return hit;
    }

    // 4. 便携包/源码内存在 engine/main.py：严禁在无有效 .venv 依赖时盲目回退 uv run --no-sync 造空壳 .venv
    if (portableEngineDir != null) {
      final portableHasValidVenvDeps =
          _hasValidVenvDependencies(portableEngineDir);
      final uvPath = _findInPath('uv');
      if (uvPath != null && portableHasValidVenvDeps) {
        return EngineEnvironmentStatus(
          isReady: true,
          source: EngineEnvironmentSource.systemPath,
          pythonExecutable: uvPath,
          engineDir: portableEngineDir,
          mainScriptPath: p.normalize(p.join(portableEngineDir, 'main.py')),
          usesUv: true,
        );
      }

      final sysPy = _findInPath('python') ?? _findInPath('python3');
      if (sysPy != null && _hasValidPythonDependencies(sysPy)) {
        return EngineEnvironmentStatus(
          isReady: true,
          source: EngineEnvironmentSource.systemPath,
          pythonExecutable: sysPy,
          engineDir: portableEngineDir,
          mainScriptPath: p.normalize(p.join(portableEngineDir, 'main.py')),
        );
      }

      final hasRuntimeShellVenv = runtimeDir != null &&
          _fileExists(_venvPythonPath(runtimeDir)) &&
          !_hasValidVenvDependencies(runtimeDir);
      final hasShellVenv = (_fileExists(_venvPythonPath(portableEngineDir)) &&
              !portableHasValidVenvDeps) ||
          hasRuntimeShellVenv;
      final guidance = hasShellVenv
          ? '当前制歌环境不完整（缺少核心依赖），请点击下方「一键安装制歌环境」重新修复，或展开「高级选项」手动指定已配置好的 Python 程序。'
          : '尚未安装制歌环境。点击下方「一键安装制歌环境」，程序会自动帮你配置好运行环境；如果你已有现成环境，也可展开「高级选项」手动指定。';

      return EngineEnvironmentStatus(
        isReady: false,
        source: EngineEnvironmentSource.missing,
        engineDir: portableEngineDir,
        mainScriptPath: p.normalize(p.join(portableEngineDir, 'main.py')),
        guidanceMessage: guidance,
      );
    }

    return const EngineEnvironmentStatus(
      isReady: false,
      source: EngineEnvironmentSource.missing,
      guidanceMessage:
          '未找到制歌引擎目录。请确认软件目录完整，或展开「高级选项」手动指定引擎目录与 Python 程序。',
    );
  }

  String? _findEngineDirWithMain(
    String bundledEngineDir,
    List<String> searchRoots,
  ) {
    final bundledMain = p.join(bundledEngineDir, 'main.py');
    if (_fileExists(bundledMain)) {
      return p.normalize(bundledEngineDir);
    }
    for (final root in searchRoots) {
      final foundDir = _searchParentForMainScript(root);
      if (foundDir != null) {
        return foundDir;
      }
    }
    return null;
  }

  String _venvPythonPath(String engineDir) {
    if (Platform.isWindows) {
      return p.join(engineDir, '.venv', 'Scripts', 'python.exe');
    }
    return p.join(engineDir, '.venv', 'bin', 'python');
  }

  bool _hasCorePackagesInSitePackages(String sitePackagesDir) {
    return _coreVenvPackages.every(
      (pkg) => _fileExists(p.join(sitePackagesDir, pkg, '__init__.py')),
    );
  }

  List<String> _candidateSitePackagesDirs(String envRoot) {
    if (Platform.isWindows) {
      return <String>[p.join(envRoot, 'Lib', 'site-packages')];
    }
    return <String>[
      p.join(envRoot, 'lib', 'python3.11', 'site-packages'),
      p.join(envRoot, 'lib', 'python3.12', 'site-packages'),
      p.join(envRoot, 'lib', 'python3.13', 'site-packages'),
      p.join(envRoot, 'lib', 'site-packages'),
    ];
  }

  /// 校验 `engineDir/.venv` 是否安装了引擎核心依赖，避免将空壳 `.venv` 误判为就绪。
  bool _hasValidVenvDependencies(String engineDir) {
    final venvRoot = p.join(engineDir, '.venv');
    for (final siteDir in _candidateSitePackagesDirs(venvRoot)) {
      if (_hasCorePackagesInSitePackages(siteDir)) {
        return true;
      }
    }
    return false;
  }

  bool _hasValidPythonDependencies(String pythonExePath) {
    final exeDir = p.dirname(pythonExePath);
    final dirName = p.basename(exeDir).toLowerCase();
    final envRoot =
        (dirName == 'scripts' || dirName == 'bin') ? p.dirname(exeDir) : exeDir;
    for (final siteDir in _candidateSitePackagesDirs(envRoot)) {
      if (_hasCorePackagesInSitePackages(siteDir)) {
        return true;
      }
    }
    return false;
  }

  bool _isValidVenvEngine(String engineDir) {
    return _fileExists(_venvPythonPath(engineDir)) &&
        _fileExists(p.join(engineDir, 'main.py')) &&
        _hasValidVenvDependencies(engineDir);
  }

  EngineEnvironmentStatus? _searchParentForVenvEngine(String startDir) {
    var cursor = p.normalize(startDir);
    for (var depth = 0; depth < 8; depth++) {
      final candidateEngine = p.join(cursor, 'engine');
      final candidatePy = _venvPythonPath(candidateEngine);
      final candidateMain = p.join(candidateEngine, 'main.py');
      if (_isValidVenvEngine(candidateEngine)) {
        return EngineEnvironmentStatus(
          isReady: true,
          source: EngineEnvironmentSource.devParent,
          pythonExecutable: p.normalize(candidatePy),
          engineDir: p.normalize(candidateEngine),
          mainScriptPath: p.normalize(candidateMain),
        );
      }
      final parent = p.dirname(cursor);
      if (parent == cursor) break;
      cursor = parent;
    }
    return null;
  }

  String? _searchParentForMainScript(String startDir) {
    var cursor = p.normalize(startDir);
    for (var depth = 0; depth < 8; depth++) {
      final candidateEngine = p.join(cursor, 'engine');
      final candidateMain = p.join(candidateEngine, 'main.py');
      if (_fileExists(candidateMain)) {
        return p.normalize(candidateEngine);
      }
      final parent = p.dirname(cursor);
      if (parent == cursor) break;
      cursor = parent;
    }
    return null;
  }

  String? _findInPath(String name) {
    if (_pathFinder != null) {
      return _pathFinder(name);
    }
    final pathEnv = Platform.environment['PATH'] ?? Platform.environment['Path'] ?? '';
    if (pathEnv.isEmpty) return null;
    final sep = Platform.isWindows ? ';' : ':';
    final candidates = Platform.isWindows ? <String>['$name.exe', name] : <String>[name];
    for (final dir in pathEnv.split(sep)) {
      final trimmed = dir.trim();
      if (trimmed.isEmpty) continue;
      for (final fileName in candidates) {
        final full = p.join(trimmed, fileName);
        if (_fileExists(full)) {
          return p.normalize(full);
        }
      }
    }
    return null;
  }

  void _ensureDesktopReady() {
    if (!isDesktopPlatform) {
      throw UnsupportedError('移动端严禁调用桌面端引擎子进程');
    }
  }

  (String executable, List<String> args, String workingDir) _buildInvocation(
    List<String> cliArgs,
  ) {
    _ensureDesktopReady();
    final env = detectEnvironment();
    if (!env.isReady ||
        env.pythonExecutable == null ||
        env.engineDir == null ||
        env.mainScriptPath == null) {
      throw EngineExecutionException(
        env.guidanceMessage.isEmpty ? '引擎环境未就绪' : env.guidanceMessage,
      );
    }

    final dataDir = storage.dataDir;
    if (dataDir == null || dataDir.trim().isEmpty) {
      throw const EngineExecutionException('尚未配置 Utae_Data 数据目录，无法调用引擎');
    }

    final fullCliArgs = <String>[...cliArgs];
    if (!fullCliArgs.contains('--data-dir')) {
      fullCliArgs.addAll(['--data-dir', dataDir]);
    }

    if (env.usesUv) {
      return (
        env.pythonExecutable!,
        [
          'run',
          '--no-sync',
          '--frozen',
          '--project',
          env.engineDir!,
          'python',
          env.mainScriptPath!,
          ...fullCliArgs,
        ],
        env.engineDir!,
      );
    }

    return (
      env.pythonExecutable!,
      [env.mainScriptPath!, ...fullCliArgs],
      env.engineDir!,
    );
  }

  Map<String, String> _buildEnvironment() {
    return <String, String>{
      ...Platform.environment,
      'PYTHONUTF8': '1',
      'PYTHONIOENCODING': 'utf-8',
    };
  }

  /// 终止当前正在执行的引擎子进程（页面 dispose 或用户取消时调用）。
  Future<void> cancelActiveProcess() async {
    final proc = _activeProcess;
    _activeProcess = null;
    if (proc != null) {
      try {
        proc.kill();
      } catch (_) {
        // 进程已退出时忽略
      }
    }
  }

  /// 执行短命令并返回原始 stdout/stderr/exitCode，带超时保护。
  Future<RawCommandResult> _runRawCommand(
    List<String> cliArgs, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final (exe, args, workDir) = _buildInvocation(cliArgs);
    final env = _buildEnvironment();

    if (_commandExecutor != null) {
      return _commandExecutor(
        exe,
        args,
        workingDirectory: workDir,
        environment: env,
        timeout: timeout,
      );
    }

    final process = await Process.start(
      exe,
      args,
      workingDirectory: workDir,
      environment: env,
    );
    _activeProcess = process;

    final stdoutBuffer = StringBuffer();
    final stderrTail = Queue<String>();

    final stdoutDone = process.stdout
        .transform(utf8.decoder)
        .listen(stdoutBuffer.write)
        .asFuture<void>();
    final stderrDone = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          stderrTail.addLast(line);
          while (stderrTail.length > _maxStderrTailLines) {
            stderrTail.removeFirst();
          }
        })
        .asFuture<void>();

    try {
      final exitCode = await process.exitCode.timeout(
        timeout,
        onTimeout: () {
          process.kill();
          throw TimeoutException('引擎命令执行超时（>${timeout.inSeconds} 秒）');
        },
      );
      await Future.wait([stdoutDone, stderrDone]);
      return RawCommandResult(
        exitCode: exitCode,
        stdoutText: stdoutBuffer.toString(),
        stderrTail: stderrTail.join('\n'),
      );
    } on TimeoutException catch (e) {
      throw EngineExecutionException(
        e.message ?? '引擎命令执行超时',
        stderrTail: stderrTail.join('\n'),
      );
    } finally {
      if (identical(_activeProcess, process)) {
        _activeProcess = null;
      }
    }
  }

  /// 流式执行长命令（供 M3.2 制歌队列、无损升级等实时进度条直接复用）。
  Stream<EngineProgressEvent> runStream(
    List<String> cliArgs, {
    Duration? timeout,
  }) {
    late StreamController<EngineProgressEvent> controller;
    Process? process;
    StreamSubscription<EngineProgressEvent>? mockSub;
    Timer? timer;
    final stderrTail = Queue<String>();

    controller = StreamController<EngineProgressEvent>(
      onListen: () async {
        try {
          final (exe, args, workDir) = _buildInvocation(cliArgs);
          final env = _buildEnvironment();

          if (_streamExecutor != null) {
            mockSub = _streamExecutor(
              exe,
              args,
              workingDirectory: workDir,
              environment: env,
              timeout: timeout,
            ).listen(
              (evt) {
                if (!controller.isClosed) {
                  controller.add(evt);
                }
              },
              onError: (Object err, StackTrace st) {
                if (!controller.isClosed) {
                  controller.addError(err, st);
                }
              },
              onDone: () async {
                if (!controller.isClosed) {
                  await controller.close();
                }
              },
            );
            return;
          }

          final started = await Process.start(
            exe,
            args,
            workingDirectory: workDir,
            environment: env,
          );
          process = started;
          _activeProcess = started;

          if (timeout != null) {
            timer = Timer(timeout, () {
              started.kill();
              if (!controller.isClosed) {
                controller.addError(
                  EngineExecutionException(
                    '引擎任务超时（>${timeout.inSeconds} 秒）',
                    stderrTail: stderrTail.join('\n'),
                  ),
                );
                controller.close();
              }
            });
          }

          var sawLyricsMissing = false;
          var sawFailedEvent = false;
          String? lastFailedMsg;

          final stdoutDone = started.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen((line) {
                final evt = parseProgressEventLine(line);
                if (evt != null && !controller.isClosed) {
                  if (evt.isLyricsMissing) {
                    sawLyricsMissing = true;
                  }
                  if (evt.isFailed) {
                    sawFailedEvent = true;
                    final errText = evt.error?.trim();
                    lastFailedMsg =
                        (errText != null && errText.isNotEmpty)
                            ? errText
                            : evt.message;
                  }
                  controller.add(evt);
                }
              })
              .asFuture<void>();

          final stderrDone = started.stderr
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen((line) {
                stderrTail.addLast(line);
                while (stderrTail.length > _maxStderrTailLines) {
                  stderrTail.removeFirst();
                }
              })
              .asFuture<void>();

          final code = await started.exitCode;
          await Future.wait([stdoutDone, stderrDone]);
          timer?.cancel();

          if (identical(_activeProcess, started)) {
            _activeProcess = null;
          }

          // 退出码 2 且已推送 lyrics_missing 事件属于正常缺词拦截，不覆盖为通用异常
          final isGracefulLyricsMissing = code == 2 && sawLyricsMissing;
          final failedMsg = lastFailedMsg;
          if (code != 0 && !isGracefulLyricsMissing && !controller.isClosed) {
            controller.addError(
              EngineExecutionException(
                sawFailedEvent && failedMsg != null && failedMsg.isNotEmpty
                    ? failedMsg
                    : '引擎进程异常退出',
                exitCode: code,
                stderrTail: stderrTail.join('\n'),
              ),
            );
          }
          if (!controller.isClosed) {
            await controller.close();
          }
        } catch (e, st) {
          timer?.cancel();
          if (!controller.isClosed) {
            controller.addError(e, st);
            await controller.close();
          }
        }
      },
      onCancel: () async {
        timer?.cancel();
        await mockSub?.cancel();
        final active = process;
        if (active != null) {
          try {
            active.kill();
          } catch (_) {}
          if (identical(_activeProcess, active)) {
            _activeProcess = null;
          }
        }
      },
    );

    return controller.stream;
  }

  /// 执行返回单个 JSON 对象的命令（兼容多行缩进 JSON、单行 JSONL 及前置杂讯行）。
  Future<Map<String, dynamic>> runJsonCommand(
    List<String> cliArgs, {
    Duration timeout = const Duration(seconds: 30),
    Set<int> allowedExitCodes = const {0},
  }) async {
    final result = await _runRawCommand(cliArgs, timeout: timeout);
    final parsed = parseJsonObjectFromStdout(result.stdoutText);

    if (!allowedExitCodes.contains(result.exitCode)) {
      final errMsg = _extractFailedMessage(parsed) ?? '引擎命令执行失败';
      throw EngineExecutionException(
        errMsg,
        exitCode: result.exitCode,
        stderrTail: result.stderrTail,
      );
    }

    if (parsed == null) {
      throw EngineExecutionException(
        '引擎未返回有效的 JSON 数据',
        exitCode: result.exitCode,
        stderrTail: result.stderrTail,
      );
    }
    return parsed;
  }

  /// 硬件体检与 5 套预设推荐（`--probe`）。
  Future<ProbeReport> probeHardware({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final json = await runJsonCommand(const ['--probe'], timeout: timeout);
    if (json['stage'] == 'failed' || json['status'] == 'failed') {
      throw EngineExecutionException(
        _extractFailedMessage(json) ?? '硬件体检失败',
      );
    }
    return ProbeReport.fromJson(json);
  }

  /// 配置与环境诊断（`--check-config [--deep]`）。
  ///
  /// 注意：当配置存在错误（`ok == false`）时，引擎以退出码 `1` 正常输出诊断报告 JSON；
  /// 因此退出码 `0` 与 `1` 均优先解析为 `CheckConfigReport` 返回给 UI 展示，
  /// 仅当 stdout 无法解析为诊断报告或命中 `failed` 异常事件时才抛出 `EngineExecutionException`。
  Future<CheckConfigReport> checkConfig({
    bool deep = false,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final args = <String>['--check-config', if (deep) '--deep'];
    final result = await _runRawCommand(args, timeout: timeout);
    final parsed = parseJsonObjectFromStdout(result.stdoutText);

    if ((result.exitCode == 0 || result.exitCode == 1) &&
        parsed != null &&
        parsed['stage'] != 'failed' &&
        parsed['status'] != 'failed' &&
        CheckConfigReport.looksLikeReport(parsed)) {
      return CheckConfigReport.fromJson(parsed);
    }

    final errMsg = _extractFailedMessage(parsed) ?? '配置校验执行失败';
    throw EngineExecutionException(
      errMsg,
      exitCode: result.exitCode,
      stderrTail: result.stderrTail,
    );
  }

  /// 清理 `{data_dir}/models/` 外置模型缓存（`--clean-models`）。
  Future<CleanModelsReport> cleanModels({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final json =
        await runJsonCommand(const ['--clean-models'], timeout: timeout);
    if (json['stage'] == 'failed' || json['status'] == 'failed') {
      throw EngineExecutionException(
        _extractFailedMessage(json) ?? '清理外置模型失败',
      );
    }
    return CleanModelsReport.fromJson(json);
  }

  /// 多源并发候选歌词检索（`--search-lyrics`）。
  Future<LyricsSearchResult> searchLyrics({
    String query = '',
    String title = '',
    String artist = '',
    double? durationSec,
    int limit = 10,
    Duration timeout = const Duration(seconds: 35),
  }) async {
    final args = <String>['--search-lyrics'];
    if (query.trim().isNotEmpty) {
      args.addAll(['--query', query.trim()]);
    }
    if (title.trim().isNotEmpty) {
      args.addAll(['--title', title.trim()]);
    }
    if (artist.trim().isNotEmpty) {
      args.addAll(['--artist', artist.trim()]);
    }
    if (durationSec != null && durationSec > 0) {
      args.addAll(['--duration-sec', durationSec.toString()]);
    }
    args.addAll(['--limit', limit.toString()]);

    final json = await runJsonCommand(args, timeout: timeout);
    if (json['stage'] == 'failed' || json['status'] == 'failed') {
      throw EngineExecutionException(
        _extractFailedMessage(json) ?? '多源歌词检索失败',
      );
    }
    return LyricsSearchResult.fromJson(json);
  }

  /// 只读媒体元数据探测（`--inspect-media --url ...` 或 `--inspect-media --audio ...`）。
  Future<MediaInspectResult> inspectMedia({
    String? url,
    String? audioPath,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final cleanUrl = url?.trim() ?? '';
    final cleanAudio = audioPath?.trim() ?? '';
    if (cleanUrl.isEmpty && cleanAudio.isEmpty) {
      throw const EngineExecutionException('请提供在线链接或本地音频路径');
    }

    final args = <String>['--inspect-media'];
    if (cleanAudio.isNotEmpty) {
      args.addAll(['--audio', cleanAudio]);
    } else {
      args.addAll(['--url', cleanUrl]);
    }

    final json = await runJsonCommand(args, timeout: timeout);
    if (json['stage'] == 'failed' || json['status'] == 'failed') {
      throw EngineExecutionException(
        _extractFailedMessage(json) ?? '媒体元数据探测失败',
      );
    }
    return MediaInspectResult.fromJson(json);
  }

  /// 流式执行单曲制作任务（默认不设超时，避免首次拉取模型或本地分离被提前中断）。
  Stream<EngineProgressEvent> createSongStream({
    String? url,
    String? audioPath,
    String? lyricsPath,
    String? title,
    String? artist,
    String? coverPath,
    int? neteaseId,
    bool skipTts = false,
    bool allowWhisperFallback = false,
    String? demucsModel,
    Duration? timeout,
  }) {
    final cleanUrl = url?.trim() ?? '';
    final cleanAudio = audioPath?.trim() ?? '';
    if (cleanUrl.isEmpty && cleanAudio.isEmpty) {
      return Stream<EngineProgressEvent>.error(
        const EngineExecutionException('请提供在线链接或本地音频路径'),
      );
    }

    final args = <String>[];
    if (cleanAudio.isNotEmpty) {
      args.addAll(['--audio', cleanAudio]);
    } else {
      args.addAll(['--url', cleanUrl]);
    }
    if (lyricsPath != null && lyricsPath.trim().isNotEmpty) {
      args.addAll(['--lyrics', lyricsPath.trim()]);
    }
    if (title != null && title.trim().isNotEmpty) {
      args.addAll(['--title', title.trim()]);
    }
    if (artist != null && artist.trim().isNotEmpty) {
      args.addAll(['--artist', artist.trim()]);
    }
    if (coverPath != null && coverPath.trim().isNotEmpty) {
      args.addAll(['--cover', coverPath.trim()]);
    }
    if (neteaseId != null && neteaseId > 0) {
      args.addAll(['--netease-id', neteaseId.toString()]);
    }
    if (skipTts) {
      args.add('--skip-tts');
    }
    if (allowWhisperFallback) {
      args.add('--allow-whisper-fallback');
    }
    if (demucsModel != null && demucsModel.trim().isNotEmpty) {
      args.addAll(['--demucs-model', demucsModel.trim()]);
    }

    return runStream(args, timeout: timeout);
  }

  /// 流式执行单轨升双轨无损升级（`--upgrade-audio <song_id>`，默认不设超时）。
  Stream<EngineProgressEvent> upgradeAudioStream(
    String songId, {
    String? audioPath,
    Duration? timeout,
  }) {
    final cleanId = songId.trim();
    if (cleanId.isEmpty) {
      return Stream<EngineProgressEvent>.error(
        const EngineExecutionException('songId 不能为空'),
      );
    }
    final args = <String>['--upgrade-audio', cleanId];
    if (audioPath != null && audioPath.trim().isNotEmpty) {
      args.addAll(['--audio', audioPath.trim()]);
    }
    return runStream(args, timeout: timeout);
  }

  /// 流式执行无损歌词解析升级（`--upgrade-analysis <song_id>`，默认不设超时）。
  Stream<EngineProgressEvent> upgradeAnalysisStream(
    String songId, {
    Duration? timeout,
  }) {
    final cleanId = songId.trim();
    if (cleanId.isEmpty) {
      return Stream<EngineProgressEvent>.error(
        const EngineExecutionException('songId 不能为空'),
      );
    }
    return runStream(<String>['--upgrade-analysis', cleanId], timeout: timeout);
  }

  /// 流式执行无损极速重新对轴（`--realign <song_id>`，默认不设超时）。
  Stream<EngineProgressEvent> realignSongStream({
    required String songId,
    Duration? timeout,
  }) {
    final cleanId = songId.trim();
    if (cleanId.isEmpty) {
      return Stream<EngineProgressEvent>.error(
        const EngineExecutionException('songId 不能为空'),
      );
    }
    return runStream(<String>['--realign', cleanId], timeout: timeout);
  }

  /// 导出单文件 `.utae` 分享包（`--export <song_id> --out <outputPath>`）。
  Future<EngineProgressEvent> exportUtae(
    String songId,
    String outputPath, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final cleanId = songId.trim();
    final cleanOut = outputPath.trim();
    if (cleanId.isEmpty || cleanOut.isEmpty) {
      throw const EngineExecutionException('songId 与导出路径均不能为空');
    }
    final json = await runJsonCommand(
      <String>['--export', cleanId, '--out', cleanOut],
      timeout: timeout,
    );
    if (json['stage'] == 'failed' || json['status'] == 'failed') {
      throw EngineExecutionException(
        _extractFailedMessage(json) ?? '导出 .utae 失败',
      );
    }
    return EngineProgressEvent.fromJson(json);
  }

  static String? _extractFailedMessage(Map<String, dynamic>? parsed) {
    if (parsed == null) return null;
    final err = parsed['error']?.toString().trim();
    if (err != null && err.isNotEmpty) return err;
    final msg = parsed['message']?.toString().trim();
    if (msg != null && msg.isNotEmpty) return msg;
    return null;
  }

  /// 解析单行 JSONL 进度事件，忽略非 JSON 杂讯行。
  static EngineProgressEvent? parseProgressEventLine(String rawLine) {
    final trimmed = rawLine.trim();
    if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) {
      return null;
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic> &&
          (decoded.containsKey('stage') || decoded.containsKey('job_id'))) {
        return EngineProgressEvent.fromJson(decoded);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /// 多形态 stdout JSON 容错解析：
  /// 1. 优先尝试整段 `jsonDecode`（覆盖完整多行缩进 JSON 与纯净单行 JSONL）；
  /// 2. 前向扫描所有顶层 `{...}` 对象（正确处理字符串引号与 `\"` 转义），
  ///    命中合法 JSON 对象时记录为 `lastValidObject` 并将游标直接跳到 `end + 1`，
  ///    彻底避免把多行 JSON 内部的嵌套 `{...}` 误判成独立的末行 JSONL；
  /// 3. 返回最后一个合法顶层对象（多条 JSONL 取最后一条，杂讯+多行 JSON 完整取最外层）。
  static Map<String, dynamic>? parseJsonObjectFromStdout(String stdoutText) {
    final trimmed = stdoutText.trim();
    if (trimmed.isEmpty) return null;

    // 1. 整段直接解析
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } catch (_) {
      // 进入前向顶层对象提取
    }

    // 2. 前向提取所有合法顶层 `{...}` 对象，保留最后一条
    Map<String, dynamic>? lastValidObject;
    var cursor = 0;
    while (cursor < trimmed.length) {
      final start = trimmed.indexOf('{', cursor);
      if (start < 0) break;

      final end = _findMatchingBraceEnd(trimmed, start);
      if (end >= 0) {
        final candidate = trimmed.substring(start, end + 1);
        try {
          final decoded = jsonDecode(candidate);
          if (decoded is Map<String, dynamic>) {
            lastValidObject = decoded;
            cursor = end + 1;
            continue;
          }
        } catch (_) {
          // 当前 `{` 并非合法 JSON 对象起点，推进 1 字符继续扫描
        }
      }
      cursor = start + 1;
    }

    return lastValidObject;
  }

  static int _findMatchingBraceEnd(String text, int openIndex) {
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = openIndex; i < text.length; i++) {
      final ch = text.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == 0x5C) {
          escaped = true;
        } else if (ch == 0x22) {
          inString = false;
        }
        continue;
      }
      if (ch == 0x22) {
        inString = true;
      } else if (ch == 0x7B) {
        depth++;
      } else if (ch == 0x7D) {
        depth--;
        if (depth == 0) {
          return i;
        }
      }
    }
    return -1;
  }
}
