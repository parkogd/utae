import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/engine_config.dart';
import '../models/engine_models.dart';
import '../services/engine_runner.dart';
import '../services/storage.dart';
import 'theme/utae_theme.dart';

enum _EnvInstallProfile {
  auto,
  cuda,
  cpu,
  lite,
}

/// Windows/桌面端专属设置页。
///
/// 包含 4 个分区卡片：
/// 1. 数据目录与制歌环境（推荐非 C 盘曲库目录、一键安装制歌环境、默认折叠的高级选项）
/// 2. 制歌方式与翻译服务（伴奏分离/翻译/朗读配置、Ollama 一键安装与自动检测）
/// 3. 电脑环境检测（硬件检测与当前设置检查）
/// 4. 模型缓存管理（已下载模型占用空间统计与清理）
class SettingsPage extends StatefulWidget {
  final StorageService storage;
  final EngineRunner? engineRunner;
  final bool? isDesktopOverride;
  final String? setupEnvScriptPathOverride;

  const SettingsPage({
    super.key,
    required this.storage,
    this.engineRunner,
    this.isDesktopOverride,
    this.setupEnvScriptPathOverride,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final EngineRunner _runner;

  bool get _isDesktop => widget.isDesktopOverride ?? _runner.isDesktopPlatform;

  bool _loading = true;
  bool _savingConfig = false;
  bool _runningProbe = false;
  bool _runningCheck = false;
  bool _cleaningModels = false;
  bool _detectingOllama = false;
  bool _obscureApiKey = true;

  EngineEnvironmentStatus? _envStatus;
  EngineConfigModel _config = EngineConfigModel.defaults();
  int _modelsSizeBytes = 0;

  ProbeReport? _probeReport;
  CheckConfigReport? _checkReport;
  String? _diagnosticError;

  final _baseUrlController = TextEditingController();
  final _modelController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _localLlmUrlController = TextEditingController();
  final _localLlmModelController = TextEditingController();
  final _localLlmGgufController = TextEditingController();

  bool get _busyEngineTask =>
      _runningProbe || _runningCheck || _cleaningModels;

  @override
  void initState() {
    super.initState();
    _runner = widget.engineRunner ?? EngineRunner(storage: widget.storage);
    if (!_isDesktop) {
      _loading = false;
      return;
    }
    _loadAll();
  }

  @override
  void dispose() {
    _runner.cancelActiveProcess();
    _baseUrlController.dispose();
    _modelController.dispose();
    _apiKeyController.dispose();
    _localLlmUrlController.dispose();
    _localLlmModelController.dispose();
    _localLlmGgufController.dispose();
    super.dispose();
  }

  Future<void> _loadAll({bool clearDiagnostics = false}) async {
    setState(() {
      _loading = true;
      if (clearDiagnostics) {
        _probeReport = null;
        _checkReport = null;
        _diagnosticError = null;
      }
    });
    await _runner.loadOverrides();
    final env = _runner.detectEnvironment();

    EngineConfigModel loadedConfig = EngineConfigModel.defaults();
    var modelsBytes = 0;
    if (widget.storage.hasConfiguredDataDir) {
      try {
        loadedConfig = await widget.storage.loadEngineConfig();
      } catch (e) {
        if (mounted) {
          _showSnack('读取设置失败，已使用默认设置：$e', isError: true);
        }
      }
      modelsBytes = await widget.storage.calculateModelsDirSizeBytes();
    }

    if (!mounted) return;
    _syncControllersFromConfig(loadedConfig);
    setState(() {
      _envStatus = env;
      _config = loadedConfig;
      _modelsSizeBytes = modelsBytes;
      _loading = false;
    });
  }

  void _syncControllersFromConfig(EngineConfigModel cfg) {
    _baseUrlController.text = cfg.deepseek.baseUrl;
    _modelController.text = cfg.deepseek.model;
    _apiKeyController.text = cfg.deepseek.apiKey;
    _localLlmUrlController.text = cfg.localLlm.baseUrl;
    _localLlmModelController.text = cfg.localLlm.model;
    _localLlmGgufController.text = cfg.localLlm.ggufPath;
  }

  void _refreshEnv() {
    setState(() {
      _envStatus = _runner.detectEnvironment();
    });
  }

  Future<void> _refreshModelsSize() async {
    if (!widget.storage.hasConfiguredDataDir) {
      setState(() => _modelsSizeBytes = 0);
      return;
    }
    final bytes = await widget.storage.calculateModelsDirSizeBytes();
    if (!mounted) return;
    setState(() => _modelsSizeBytes = bytes);
  }

  Future<void> _applyDataDirectory(String selectedPath) async {
    try {
      await widget.storage.setDataDir(selectedPath);
      EngineConfigModel reloaded = EngineConfigModel.defaults();
      try {
        reloaded = await widget.storage.loadEngineConfig();
      } catch (e) {
        if (mounted) {
          _showSnack('读取新目录设置失败，已使用默认设置：$e', isError: true);
        }
      }
      final bytes = await widget.storage.calculateModelsDirSizeBytes();
      if (!mounted) return;

      _syncControllersFromConfig(reloaded);
      setState(() {
        _config = reloaded;
        _modelsSizeBytes = bytes;
        _probeReport = null;
        _checkReport = null;
        _diagnosticError = null;
      });
      _showSnack('曲库位置已更新');
    } catch (e) {
      if (!mounted) return;
      _showSnack('设置曲库目录失败：$e', isError: true);
    }
  }

  Future<void> _pickDataDirectory() async {
    try {
      final selected = await FilePicker.platform.getDirectoryPath(
        dialogTitle: '选择曲库与数据存放位置',
      );
      if (selected == null || selected.trim().isEmpty) return;
      await _applyDataDirectory(selected);
    } catch (e) {
      if (!mounted) return;
      _showSnack('设置曲库目录失败：$e', isError: true);
    }
  }

  Future<void> _pickPythonExecutable() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 Python 程序',
      type: Platform.isWindows ? FileType.custom : FileType.any,
      allowedExtensions: Platform.isWindows ? const ['exe'] : null,
    );
    if (result == null || result.files.isEmpty) return;
    final picked = result.files.single.path;
    if (picked == null || picked.trim().isEmpty) return;

    final currentDir = _runner.manualEngineDir ?? _envStatus?.engineDir;
    await _runner.saveOverrides(
      pythonExecutable: picked,
      engineDir: currentDir,
    );
    if (!mounted) return;
    _refreshEnv();
  }

  Future<void> _pickEngineDirectory() async {
    final selected = await FilePicker.platform.getDirectoryPath(
      dialogTitle: '选择制歌引擎目录',
    );
    if (selected == null || selected.trim().isEmpty) return;

    final currentPy =
        _runner.manualPythonPath ?? _envStatus?.pythonExecutable;
    await _runner.saveOverrides(
      pythonExecutable: currentPy,
      engineDir: selected,
    );
    if (!mounted) return;
    _refreshEnv();
  }

  Future<void> _resetAutoDetect() async {
    await _runner.clearOverrides();
    if (!mounted) return;
    _refreshEnv();
    _showSnack('已恢复自动查找制歌环境');
  }

  String? _resolveEngineScriptPath(String scriptFileName) {
    if (!_isDesktop || !Platform.isWindows) return null;
    final candidates = <String>[];
    final engineDir = _envStatus?.engineDir;
    if (engineDir != null && engineDir.trim().isNotEmpty) {
      candidates.add(p.join(engineDir, scriptFileName));
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    if (exeDir.trim().isNotEmpty) {
      candidates.add(p.join(exeDir, 'engine', scriptFileName));
    }
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  String? _resolveSetupEnvScriptPath() {
    if (!_isDesktop) return null;
    final overridePath = widget.setupEnvScriptPathOverride?.trim();
    if (overridePath != null && overridePath.isNotEmpty) {
      return overridePath;
    }
    if (!Platform.isWindows) return null;
    final candidates = <String>[];
    final engineDir = _envStatus?.engineDir;
    if (engineDir != null && engineDir.trim().isNotEmpty) {
      candidates.add(p.join(engineDir, 'setup_env.ps1'));
      candidates.add(p.join(engineDir, 'setup_env.bat'));
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    if (exeDir.trim().isNotEmpty) {
      candidates.add(p.join(exeDir, 'engine', 'setup_env.ps1'));
      candidates.add(p.join(exeDir, 'engine', 'setup_env.bat'));
    }
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  String? _resolveSetupOllamaScriptPath() =>
      _resolveEngineScriptPath('setup_ollama.bat');

  Widget _buildEnvProfileOptionCard({
    required Key cardKey,
    required bool selected,
    required String title,
    required String subtitle,
    required String badgeLabel,
    required bool isAccentBadge,
    required UtaePalette palette,
    required VoidCallback onTap,
  }) {
    final badgeBg = isAccentBadge
        ? (selected ? palette.surfaceCard : palette.accentSoft)
        : palette.surfaceCard;
    final badgeFg = isAccentBadge ? palette.accent : palette.textSecondary;
    final badgeBorder =
        isAccentBadge ? palette.accentBorder : palette.borderSubtle;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: cardKey,
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: selected ? palette.accentSoft : palette.surfaceSubtle,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? palette.accent : palette.borderSubtle,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  selected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_off_rounded,
                  size: 20,
                  color: selected ? palette.accent : palette.textMuted,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: badgeBg,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: badgeBorder),
                          ),
                          child: Text(
                            badgeLabel,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: badgeFg,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: palette.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmAndRunSetupEnv(
    String scriptPath, {
    bool isRepair = false,
  }) async {
    final hasScriptOverride =
        widget.setupEnvScriptPathOverride?.trim().isNotEmpty ?? false;
    if (!_isDesktop ||
        (!Platform.isWindows && !hasScriptOverride) ||
        _busyEngineTask) {
      return;
    }
    var selectedProfile = _EnvInstallProfile.auto;
    final hasDataDir = widget.storage.hasConfiguredDataDir;
    final recommendedDir =
        hasDataDir ? null : widget.storage.suggestDefaultDataDir();
    var applyRecommendedDir = recommendedDir != null;
    var useCnMirror = true;
    String? customEnvDir;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final dialogPalette = UtaePalette.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final configuredDataDir = widget.storage.dataDir?.trim();
            final String? effectiveDataDirPreview =
                (configuredDataDir != null && configuredDataDir.isNotEmpty)
                    ? configuredDataDir
                    : (applyRecommendedDir ? recommendedDir?.trim() : null);
            final bool followsDataDir = effectiveDataDirPreview != null &&
                effectiveDataDirPreview.isNotEmpty;
            final String defaultRuntimeDir =
                (effectiveDataDirPreview != null &&
                        effectiveDataDirPreview.isNotEmpty)
                    ? p.join(effectiveDataDirPreview, 'runtime')
                    : p.dirname(scriptPath);
            final String? trimmedCustomEnvDir = customEnvDir?.trim();
            final bool hasCustomEnvDir =
                trimmedCustomEnvDir != null && trimmedCustomEnvDir.isNotEmpty;
            final String displayEnvDir =
                (trimmedCustomEnvDir != null && trimmedCustomEnvDir.isNotEmpty)
                    ? trimmedCustomEnvDir
                    : defaultRuntimeDir;

            return AlertDialog(
              backgroundColor: dialogPalette.surfaceCard,
              title: Text(
                isRepair ? '重新安装或修复制歌环境' : '选择要安装的制歌环境',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: dialogPalette.textPrimary,
                ),
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '安装过程会在软件内自动完成，不会影响电脑上已有的其他软件，也不会删除你的歌曲和练唱记录。',
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: dialogPalette.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _buildEnvProfileOptionCard(
                        cardKey: const Key('env_profile_auto'),
                        selected: selectedProfile == _EnvInstallProfile.auto,
                        title: '自动检测并推荐',
                        subtitle: '按本机显卡自动匹配（有 ≥4GB N 卡装显卡加速版，否则装通用 CPU 版）',
                        badgeLabel: '推荐',
                        isAccentBadge: true,
                        palette: dialogPalette,
                        onTap: () => setDialogState(
                          () => selectedProfile = _EnvInstallProfile.auto,
                        ),
                      ),
                      const SizedBox(height: 8),
                      _buildEnvProfileOptionCard(
                        cardKey: const Key('env_profile_cuda'),
                        selected: selectedProfile == _EnvInstallProfile.cuda,
                        title: 'NVIDIA 显卡加速版',
                        subtitle: '制歌速度最快，完整双轨分离与精准对轴',
                        badgeLabel: '约 3.5～4 GB',
                        isAccentBadge: false,
                        palette: dialogPalette,
                        onTap: () => setDialogState(
                          () => selectedProfile = _EnvInstallProfile.cuda,
                        ),
                      ),
                      const SizedBox(height: 8),
                      _buildEnvProfileOptionCard(
                        cardKey: const Key('env_profile_cpu'),
                        selected: selectedProfile == _EnvInstallProfile.cpu,
                        title: '通用 CPU 兼容版',
                        subtitle: '所有电脑通用，完整双轨分离与对轴（速度稍慢）',
                        badgeLabel: '约 480 MB',
                        isAccentBadge: false,
                        palette: dialogPalette,
                        onTap: () => setDialogState(
                          () => selectedProfile = _EnvInstallProfile.cpu,
                        ),
                      ),
                      const SizedBox(height: 8),
                      _buildEnvProfileOptionCard(
                        cardKey: const Key('env_profile_lite'),
                        selected: selectedProfile == _EnvInstallProfile.lite,
                        title: '极简轻量版（不分离人声）',
                        subtitle: '体积极小、下载最快，保留单轨练唱与歌词注音',
                        badgeLabel: '约 100 MB',
                        isAccentBadge: false,
                        palette: dialogPalette,
                        onTap: () => setDialogState(
                          () => selectedProfile = _EnvInstallProfile.lite,
                        ),
                      ),
                      if (!hasDataDir && recommendedDir != null) ...[
                        const SizedBox(height: 12),
                        CheckboxListTile(
                          value: applyRecommendedDir,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          activeColor: dialogPalette.accent,
                          title: Text(
                            '同时将曲库默认存放在 $recommendedDir（不占 C 盘）',
                            style: TextStyle(
                              fontSize: 13.5,
                              color: dialogPalette.textPrimary,
                            ),
                          ),
                          onChanged: (value) {
                            setDialogState(
                              () => applyRecommendedDir = value ?? true,
                            );
                          },
                        ),
                      ],
                      const SizedBox(height: 12),
                      Container(
                        key: const Key('env_install_dir_section'),
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: dialogPalette.surfaceSubtle,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: dialogPalette.borderSubtle),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.folder_outlined,
                                  size: 18,
                                  color: dialogPalette.accent,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '制歌环境存放位置',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w700,
                                      color: dialogPalette.textPrimary,
                                    ),
                                  ),
                                ),
                                if (hasCustomEnvDir)
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      minimumSize: Size.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    onPressed: () {
                                      setDialogState(() => customEnvDir = null);
                                    },
                                    child: const Text('恢复默认'),
                                  ),
                                const SizedBox(width: 4),
                                OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: () async {
                                    final picked = await FilePicker.platform
                                        .getDirectoryPath(
                                      dialogTitle: '选择制歌环境存放目录',
                                    );
                                    if (picked != null &&
                                        picked.trim().isNotEmpty &&
                                        ctx.mounted) {
                                      setDialogState(
                                        () => customEnvDir = picked.trim(),
                                      );
                                    }
                                  },
                                  child: const Text('更改位置'),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '独立 Python、运行环境与下载缓存都会统一放在此处，不占 C 盘空间',
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.4,
                                color: dialogPalette.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              !hasCustomEnvDir && followsDataDir
                                  ? '$displayEnvDir（默认与曲库同目录）'
                                  : displayEnvDir,
                              style: TextStyle(
                                fontSize: 12.5,
                                height: 1.4,
                                fontWeight: FontWeight.w600,
                                color: dialogPalette.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      CheckboxListTile(
                        value: useCnMirror,
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        activeColor: dialogPalette.accent,
                        title: Text(
                          '使用国内高速镜像（阿里云 + 南京大学镜像，免代理直连）',
                          style: TextStyle(
                            fontSize: 13.5,
                            color: dialogPalette.textPrimary,
                          ),
                        ),
                        onChanged: (value) {
                          setDialogState(() => useCnMirror = value ?? true);
                        },
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('取消'),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                  label: const Text('开始安装'),
                ),
              ],
            );
          },
        );
      },
    );

    if (confirmed != true || !mounted) return;

    if (!hasDataDir && recommendedDir != null && applyRecommendedDir) {
      try {
        await widget.storage.setDataDir(recommendedDir);
        final reloaded = await widget.storage.loadEngineConfig();
        final bytes = await widget.storage.calculateModelsDirSizeBytes();
        if (mounted) {
          _syncControllersFromConfig(reloaded);
          setState(() {
            _config = reloaded;
            _modelsSizeBytes = bytes;
          });
        }
      } catch (e) {
        if (!mounted) return;
        _showSnack('设置曲库目录失败：$e', isError: true);
        return;
      }
    }

    final effectiveDataDir = widget.storage.dataDir?.trim();
    final trimmedCustomEnvDir = customEnvDir?.trim();
    final String? targetEnvDir =
        (trimmedCustomEnvDir != null && trimmedCustomEnvDir.isNotEmpty)
            ? trimmedCustomEnvDir
            : (effectiveDataDir != null && effectiveDataDir.isNotEmpty
                ? p.join(effectiveDataDir, 'runtime')
                : null);

    final scriptArgs = <String>['--no-pause'];
    switch (selectedProfile) {
      case _EnvInstallProfile.auto:
        break;
      case _EnvInstallProfile.cuda:
        scriptArgs.add('--cuda');
        break;
      case _EnvInstallProfile.cpu:
        scriptArgs.add('--cpu');
        break;
      case _EnvInstallProfile.lite:
        scriptArgs.add('--lite');
        break;
    }
    if (useCnMirror) {
      scriptArgs.add('--cn-mirror');
    }
    if (effectiveDataDir != null && effectiveDataDir.isNotEmpty) {
      scriptArgs.addAll(['--data-dir', effectiveDataDir]);
    }
    if (targetEnvDir != null && targetEnvDir.isNotEmpty) {
      scriptArgs.addAll(['--env-dir', targetEnvDir]);
    }

    final installedOk = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _EnvInstallProgressDialog(
        scriptPath: scriptPath,
        scriptArgs: scriptArgs,
        isRepair: isRepair,
      ),
    );

    if (!mounted) return;
    if (installedOk == true) {
      if (trimmedCustomEnvDir != null && trimmedCustomEnvDir.isNotEmpty) {
        final customPyPath = p.join(
          trimmedCustomEnvDir,
          '.venv',
          'Scripts',
          'python.exe',
        );
        if (File(customPyPath).existsSync()) {
          await _runner.saveOverrides(
            pythonExecutable: customPyPath,
            engineDir: p.dirname(scriptPath),
          );
        }
      }
      await _loadAll();
      if (!mounted) return;
      _showSnack('制歌环境安装完成，已自动刷新就绪！', isSuccess: true);
    }
  }

  Future<void> _confirmAndRunSetupOllama(String scriptPath) async {
    if (!_isDesktop || !Platform.isWindows || _busyEngineTask) return;
    final baseDataDir =
        widget.storage.dataDir ?? widget.storage.suggestDefaultDataDir();
    final modelsOllamaDir = baseDataDir != null && baseDataDir.trim().isNotEmpty
        ? p.join(baseDataDir, 'models', 'ollama')
        : null;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final dialogPalette = UtaePalette.of(ctx);
        final targetDesc = modelsOllamaDir ?? '曲库数据目录\\models\\ollama';
        return AlertDialog(
          backgroundColor: dialogPalette.surfaceCard,
          title: Text(
            '一键安装并配置 Ollama',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: dialogPalette.textPrimary,
            ),
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Text(
              '程序将打开独立窗口自动安装 Ollama，并把模型存放到 $targetDesc（不占 C 盘），同时按显卡显存自动下载 qwen2.5:7b 或 qwen2.5:3b 日语翻译模型。',
              style: TextStyle(
                fontSize: 13.5,
                height: 1.5,
                color: dialogPalette.textSecondary,
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.download_rounded, size: 18),
              label: const Text('开始安装'),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    try {
      await Process.start(
        'cmd',
        [
          '/c',
          'start',
          'Utae Ollama 一键配置',
          scriptPath,
          if (modelsOllamaDir != null) ...['--models-dir', modelsOllamaDir],
        ],
        workingDirectory: p.dirname(scriptPath),
      );
      if (!mounted) return;
      _showSnack(
        '已打开 Ollama 安装窗口，完成后点击「自动检测已装模型」再保存设置即可生效。',
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('打开 Ollama 安装窗口失败：$e', isError: true);
    }
  }

  Future<void> _detectOllamaModels() async {
    if (_detectingOllama) return;
    setState(() => _detectingOllama = true);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client
          .getUrl(Uri.parse('http://127.0.0.1:11434/api/tags'))
          .timeout(const Duration(seconds: 3));
      final response = await request.close().timeout(const Duration(seconds: 3));
      if (response.statusCode != 200) {
        if (!mounted) return;
        _showSnack('未检测到运行中的 Ollama，可点击一键安装或查看手动安装教程');
        return;
      }

      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 3));
      final decoded = jsonDecode(body);
      final models = <String>[];
      if (decoded is Map && decoded['models'] is List) {
        for (final item in decoded['models'] as List) {
          if (item is Map) {
            final name = (item['name'] ?? item['model'] ?? '').toString().trim();
            if (name.isNotEmpty) {
              models.add(name);
            }
          }
        }
      }

      if (!mounted) return;
      if (models.isEmpty) {
        _showSnack('未检测到运行中的 Ollama，可点击一键安装或查看手动安装教程');
        return;
      }

      var pickedModel = models.first;
      for (final name in models) {
        if (name.toLowerCase().contains('qwen2.5')) {
          pickedModel = name;
          break;
        }
      }

      const ollamaUrl = 'http://127.0.0.1:11434/v1';
      _localLlmUrlController.text = ollamaUrl;
      _localLlmModelController.text = pickedModel;
      setState(() {
        _config = _config.copyWith(
          localLlm: _config.localLlm.copyWith(
            baseUrl: ollamaUrl,
            model: pickedModel,
          ),
        );
      });
      _showSnack(
        '已检测到本机模型 $pickedModel 并自动填入，点击下方「保存设置」即可生效',
      );
    } catch (_) {
      if (!mounted) return;
      _showSnack('未检测到运行中的 Ollama，可点击一键安装或查看手动安装教程');
    } finally {
      client.close(force: true);
      if (mounted) {
        setState(() => _detectingOllama = false);
      }
    }
  }

  Future<void> _showOllamaManualGuideDialog() async {
    final baseDataDir =
        widget.storage.dataDir ?? widget.storage.suggestDefaultDataDir();
    final exampleModelsDir =
        baseDataDir != null && baseDataDir.trim().isNotEmpty
            ? '$baseDataDir\\models\\ollama'
            : '<你的曲库目录>\\models\\ollama';

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final dialogPalette = UtaePalette.of(ctx);
        return AlertDialog(
          backgroundColor: dialogPalette.surfaceCard,
          title: Text(
            'Ollama 手动安装教程',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: dialogPalette.textPrimary,
            ),
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '第 1 步：打开 Ollama 官网 https://ollama.com/download 下载并安装 Windows 版。',
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.5,
                      color: dialogPalette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '第 2 步（可选，避免占满 C 盘）：在系统环境变量中新建用户变量 OLLAMA_MODELS，值填非 C 盘路径（如 $exampleModelsDir），然后重启 Ollama。',
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.5,
                      color: dialogPalette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '第 3 步：打开电脑「终端 / 命令提示符」，运行命令下载推荐日语翻译模型：',
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.5,
                      color: dialogPalette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  _buildCopyableCommandRow(
                    label: '6GB 及以上独显',
                    command: 'ollama pull qwen2.5:7b',
                    palette: dialogPalette,
                  ),
                  const SizedBox(height: 8),
                  _buildCopyableCommandRow(
                    label: '普通电脑 / 轻量化',
                    command: 'ollama pull qwen2.5:3b',
                    palette: dialogPalette,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '下载完成后，回到这里点「自动检测已装模型」再点「保存设置」即可。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: dialogPalette.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('我知道了'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildCopyableCommandRow({
    required String label,
    required String command,
    required UtaePalette palette,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.borderSubtle),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    color: palette.textSecondary,
                  ),
                ),
                const SizedBox(height: 2),
                SelectableText(
                  command,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: palette.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '复制命令',
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: command));
              if (!mounted) return;
              _showSnack('已复制命令：$command');
            },
            icon: const Icon(Icons.copy_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  void _onLlmProviderChanged(String newProvider) {
    final oldPreset = presetForLlmProvider(_config.deepseek.provider);
    final newPreset = presetForLlmProvider(newProvider);

    final curUrl = _baseUrlController.text.trim();
    final curModel = _modelController.text.trim();
    final nextUrl = (curUrl.isEmpty || curUrl == oldPreset.defaultBaseUrl)
        ? newPreset.defaultBaseUrl
        : curUrl;
    final nextModel = (curModel.isEmpty || curModel == oldPreset.defaultModel)
        ? newPreset.defaultModel
        : curModel;

    _baseUrlController.text = nextUrl;
    _modelController.text = nextModel;
    setState(() {
      _config = _config.copyWith(
        deepseek: _config.deepseek.copyWith(
          provider: newProvider,
          baseUrl: nextUrl,
          model: nextModel,
        ),
      );
    });
  }

  EngineConfigModel _collectFormConfig() {
    return _config.copyWith(
      deepseek: _config.deepseek.copyWith(
        baseUrl: _baseUrlController.text.trim(),
        model: _modelController.text.trim(),
        apiKey: _apiKeyController.text.trim(),
      ),
      localLlm: _config.localLlm.copyWith(
        baseUrl: _localLlmUrlController.text.trim(),
        model: _localLlmModelController.text.trim(),
        ggufPath: _localLlmGgufController.text.trim(),
      ),
    );
  }

  Future<void> _saveConfig() async {
    if (!widget.storage.hasConfiguredDataDir) {
      _showSnack('请先选择曲库存放位置后再保存设置', isError: true);
      return;
    }
    setState(() => _savingConfig = true);
    try {
      final updated = _collectFormConfig();
      await widget.storage.saveEngineConfig(updated);
      if (!mounted) return;
      setState(() => _config = updated);
      _showSnack('设置已保存');
    } catch (e) {
      if (!mounted) return;
      _showSnack('保存设置失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _savingConfig = false);
      }
    }
  }

  Future<void> _runProbe() async {
    if (_busyEngineTask) return;
    setState(() {
      _runningProbe = true;
      _diagnosticError = null;
    });
    try {
      final report = await _runner.probeHardware();
      if (!mounted) return;
      setState(() => _probeReport = report);
    } catch (e) {
      if (!mounted) return;
      setState(() => _diagnosticError = '检测电脑配置失败：$e');
    } finally {
      if (mounted) {
        setState(() => _runningProbe = false);
      }
    }
  }

  Future<void> _runDeepCheckConfig() async {
    if (_busyEngineTask) return;
    setState(() {
      _runningCheck = true;
      _diagnosticError = null;
    });
    try {
      final report = await _runner.checkConfig(deep: true);
      if (!mounted) return;
      setState(() => _checkReport = report);
    } catch (e) {
      if (!mounted) return;
      setState(() => _diagnosticError = '检查当前设置失败：$e');
    } finally {
      if (mounted) {
        setState(() => _runningCheck = false);
      }
    }
  }

  Future<void> _confirmAndCleanModels() async {
    if (_busyEngineTask) return;
    final palette = UtaePalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认清理模型缓存？'),
        content: Text(
          '将删除已下载的 AI 模型缓存（当前占用 ${_formatBytes(_modelsSizeBytes)}），不会影响你已制作的歌曲和练唱记录。下次制歌时会自动重新下载。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: palette.dangerBg,
              foregroundColor: palette.dangerFg,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _cleaningModels = true);
    try {
      final report = await _runner.cleanModels();
      await _refreshModelsSize();
      if (!mounted) return;
      _showSnack(
        report.existed
            ? '清理完成，已释放 ${report.freedMb.toStringAsFixed(2)} MB 空间'
            : '当前没有可清理的模型缓存',
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('清理模型缓存失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _cleaningModels = false);
      }
    }
  }

  void _showSnack(String msg, {bool isError = false, bool isSuccess = false}) {
    final palette = UtaePalette.of(context);
    Color? backgroundColor;
    Color? foregroundColor;
    if (isError) {
      backgroundColor = palette.dangerBg;
      foregroundColor = palette.dangerFg;
    } else if (isSuccess) {
      backgroundColor = palette.successBg;
      foregroundColor = palette.successFg;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          msg,
          style:
              foregroundColor != null ? TextStyle(color: foregroundColor) : null,
        ),
        backgroundColor: backgroundColor,
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    final mb = bytes / (1024 * 1024);
    if (mb >= 1024) {
      return '${(mb / 1024).toStringAsFixed(2)} GB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  static String _audioProfileLabel(String id) {
    switch (id) {
      case 'local_cuda':
        return 'NVIDIA 显卡加速（推荐，分离人声与伴奏）';
      case 'local_directml':
        return '普通显卡加速（DirectML，分离人声与伴奏）';
      case 'local_cpu':
        return '仅用 CPU 运行（兼容性最好，速度较慢）';
      case 'cloud_full':
        return '云端分离与对轴（Replicate + Whisper）';
      case 'lite_single':
        return '极简模式（不分离人声，无需下载模型）';
      default:
        return id;
    }
  }

  static String _audioProfileShortLabel(String id) {
    switch (id) {
      case 'local_cuda':
        return 'NVIDIA 显卡加速';
      case 'local_directml':
        return '普通显卡加速 (DirectML)';
      case 'local_cpu':
        return '仅用 CPU 运行';
      case 'cloud_full':
        return '云端分离与对轴';
      case 'lite_single':
        return '极简模式';
      default:
        return id;
    }
  }

  static String _demucsModelLabel(String model) {
    switch (model) {
      case 'htdemucs':
        return '标准人声（真人 / 流行推荐 · 默认）';
      case 'bs_roformer':
        return '歌姬 / 二次元增强（初音未来 / Vocaloid 推荐）';
      case 'htdemucs_ft':
        return '精细多轨增强（复杂摇滚 / 重编曲推荐）';
      default:
        return model;
    }
  }

  static String _analysisProfileLabel(String id) {
    switch (id) {
      case 'cloud_llm':
        return '在线大模型翻译（推荐，准确度高）';
      case 'local_llm':
        return '本地大模型翻译（Ollama / GGUF，无需密钥）';
      case 'local_nlp':
        return '离线词典注音（纯本地，无需联网和密钥）';
      default:
        return id;
    }
  }

  static String _analysisProfileShortLabel(String id) {
    switch (id) {
      case 'cloud_llm':
        return '在线大模型翻译';
      case 'local_llm':
        return '本地大模型翻译';
      case 'local_nlp':
        return '离线词典注音';
      default:
        return id;
    }
  }

  static String _ttsProviderLabel(String id) {
    switch (id) {
      case 'auto':
        return '自动选择（联网优先真人音色，离线自动切换本地）';
      case 'edge_tts':
        return '微软在线日语发音（需联网）';
      case 'local_onnx':
        return '本地离线发音（无需联网）';
      default:
        return id;
    }
  }

  static String _ttsProviderShortLabel(String id) {
    switch (id) {
      case 'auto':
        return '自动选择发音';
      case 'edge_tts':
        return '微软在线日语发音';
      case 'local_onnx':
        return '本地离线发音';
      default:
        return id;
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    if (!_isDesktop) {
      return Scaffold(
        backgroundColor: palette.canvasBg,
        appBar: AppBar(
          backgroundColor: palette.surfaceCard,
          surfaceTintColor: Colors.transparent,
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(height: 1, color: palette.borderSubtle),
          ),
          title: Text(
            '设置',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Card(
              margin: const EdgeInsets.all(24),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.desktop_windows_rounded,
                      size: 48,
                      color: palette.accent,
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '电脑端专属功能',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '手机端仅提供离线练唱播放，制歌设置仅在 Windows 电脑端可用。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.5,
                        color: palette.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.arrow_back_rounded, size: 18),
                      label: const Text('返回'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: palette.canvasBg,
      appBar: AppBar(
        backgroundColor: palette.surfaceCard,
        surfaceTintColor: Colors.transparent,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(height: 1, color: palette.borderSubtle),
        ),
        title: Text(
          '设置',
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: palette.textPrimary,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '重新检测',
            onPressed:
                _loading ? null : () => _loadAll(clearDiagnostics: true),
            icon: const Icon(Icons.refresh_rounded),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: _loading
          ? const Center(
              child: RepaintBoundary(child: CircularProgressIndicator()),
            )
          : Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 920),
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    _buildEnvironmentCard(palette),
                    const SizedBox(height: 16),
                    _buildConfigCard(palette),
                    const SizedBox(height: 16),
                    _buildDiagnosticsCard(palette),
                    const SizedBox(height: 16),
                    _buildModelsManagementCard(palette),
                    const SizedBox(height: 32),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildSectionHeader({
    required IconData icon,
    required String title,
    required UtaePalette palette,
    Widget? trailing,
  }) {
    return Row(
      children: [
        Icon(icon, size: 20, color: palette.accent),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
        ),
        if (trailing != null) trailing,
      ],
    );
  }

  Widget _buildStatusPill({
    required String label,
    required Color bg,
    required Color fg,
    Color? borderColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: borderColor ?? fg.withValues(alpha: 0.35),
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }

  Widget _buildDropdownField({
    required String label,
    required String value,
    required List<DropdownMenuItem<String>> items,
    required ValueChanged<String?> onChanged,
  }) {
    return InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: value,
          isExpanded: true,
          items: items,
          onChanged: onChanged,
        ),
      ),
    );
  }

  Widget _buildEnvironmentCard(UtaePalette palette) {
    final env = _envStatus;
    final envReady = env != null && env.isReady;
    final hasDataDir = widget.storage.hasConfiguredDataDir;
    final dataDir = widget.storage.dataDir;
    final recommendedDir =
        hasDataDir ? null : widget.storage.suggestDefaultDataDir();
    final setupEnvPath = _resolveSetupEnvScriptPath();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSectionHeader(
              icon: Icons.terminal_rounded,
              title: '数据目录与制歌环境',
              palette: palette,
              trailing: _buildStatusPill(
                label: envReady ? '已就绪' : '尚未安装',
                bg: envReady ? palette.successBg : palette.warningBg,
                fg: envReady ? palette.successFg : palette.warningFg,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '曲库与数据存放位置',
              style: TextStyle(
                fontSize: 12,
                color: palette.textSecondary,
              ),
            ),
            const SizedBox(height: 6),
            if (hasDataDir && dataDir != null) ...[
              Row(
                children: [
                  Expanded(
                    child: SelectableText(
                      dataDir,
                      style: TextStyle(
                        fontWeight: FontWeight.w500,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: _busyEngineTask ? null : _pickDataDirectory,
                    icon: const Icon(Icons.folder_open_rounded, size: 18),
                    label: const Text('更改位置'),
                  ),
                ],
              ),
            ] else ...[
              Text(
                '尚未选择曲库存放位置',
                style: TextStyle(
                  fontWeight: FontWeight.w500,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (recommendedDir != null) ...[
                    FilledButton.icon(
                      onPressed: _busyEngineTask
                          ? null
                          : () => _applyDataDirectory(recommendedDir),
                      icon: const Icon(Icons.drive_folder_upload_rounded,
                          size: 18),
                      label: Text('使用推荐目录（$recommendedDir）'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busyEngineTask ? null : _pickDataDirectory,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('选择其他文件夹'),
                    ),
                  ] else ...[
                    FilledButton.icon(
                      onPressed: _busyEngineTask ? null : _pickDataDirectory,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('选择存放位置'),
                    ),
                  ],
                ],
              ),
            ],
            const Divider(height: 28),
            if (env != null && env.isReady) ...[
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: palette.successBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: palette.successFg.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.check_circle_rounded,
                      size: 20,
                      color: palette.successFg,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '制歌环境运行正常，可以直接前往曲库制作歌曲',
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          color: palette.successFg,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      env.sourceLabel,
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.successFg.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                ),
              ),
            ] else ...[
              if (env != null && env.guidanceMessage.isNotEmpty) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: palette.warningBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: palette.warningFg.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    env.guidanceMessage,
                    style: TextStyle(
                      height: 1.45,
                      color: palette.warningFg,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (setupEnvPath != null)
                    FilledButton.icon(
                      key: const Key('settings_one_click_install_env_btn'),
                      onPressed: _busyEngineTask
                          ? null
                          : () => _confirmAndRunSetupEnv(setupEnvPath),
                      icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                      label: const Text('一键安装制歌环境'),
                    ),
                  OutlinedButton.icon(
                    onPressed: _loading
                        ? null
                        : () => _loadAll(clearDiagnostics: true),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('重新检测'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                key: const Key('settings_advanced_env_tile'),
                initiallyExpanded: false,
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(top: 6, bottom: 4),
                title: Text(
                  '高级选项（手动指定路径与修复）',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: palette.textSecondary,
                  ),
                ),
                children: [
                  _buildInfoRow(
                    'Python 程序',
                    env?.pythonExecutable ?? '未检测到',
                    palette,
                  ),
                  const SizedBox(height: 6),
                  _buildInfoRow(
                    '引擎目录',
                    env?.engineDir ?? '未检测到',
                    palette,
                  ),
                  const SizedBox(height: 6),
                  _buildInfoRow(
                    '入口文件',
                    env?.mainScriptPath ?? '未检测到',
                    palette,
                  ),
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed:
                              _busyEngineTask ? null : _pickPythonExecutable,
                          icon: const Icon(Icons.code_rounded, size: 18),
                          label: const Text('选择 Python 程序'),
                        ),
                        OutlinedButton.icon(
                          onPressed:
                              _busyEngineTask ? null : _pickEngineDirectory,
                          icon: const Icon(Icons.folder_special_rounded,
                              size: 18),
                          label: const Text('选择引擎目录'),
                        ),
                        if (_runner.hasManualOverride)
                          TextButton.icon(
                            onPressed:
                                _busyEngineTask ? null : _resetAutoDetect,
                            icon: const Icon(Icons.restore_rounded, size: 18),
                            label: const Text('恢复自动查找'),
                          ),
                        if (envReady && setupEnvPath != null)
                          OutlinedButton.icon(
                            onPressed: _busyEngineTask
                                ? null
                                : () => _confirmAndRunSetupEnv(
                                      setupEnvPath,
                                      isRepair: true,
                                    ),
                            icon: const Icon(Icons.build_rounded, size: 18),
                            label: const Text('重新安装或修复环境'),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoRow(String label, String value, UtaePalette palette) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 110,
          child: Text(
            label,
            style: TextStyle(fontSize: 13, color: palette.textSecondary),
          ),
        ),
        Expanded(
          child: SelectableText(
            value,
            style: TextStyle(fontSize: 13, color: palette.textPrimary),
          ),
        ),
      ],
    );
  }

  Widget _buildConfigCard(UtaePalette palette) {
    final setupOllamaPath = _resolveSetupOllamaScriptPath();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSectionHeader(
              icon: Icons.tune_rounded,
              title: '制歌方式与翻译服务',
              palette: palette,
            ),
            const SizedBox(height: 16),
            _buildDropdownField(
              label: '伴奏分离与对轴方式',
              value: _config.audioProfile,
              items: kAudioProfiles
                  .map(
                    (id) => DropdownMenuItem<String>(
                      value: id,
                      child: Text(
                        _audioProfileLabel(id),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                  .toList(),
              onChanged: (v) {
                if (v == null) return;
                setState(() => _config = _config.copyWith(audioProfile: v));
              },
            ),
            if (_config.audioProfile == 'local_cuda' ||
                _config.audioProfile == 'local_cpu') ...[
              const SizedBox(height: 14),
              _buildDropdownField(
                label: '人声分离模式',
                value: kDemucsModels.contains(_config.demucsModel)
                    ? _config.demucsModel
                    : 'htdemucs',
                items: kDemucsModels
                    .map(
                      (model) => DropdownMenuItem<String>(
                        value: model,
                        child: Text(
                          _demucsModelLabel(model),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _config = _config.copyWith(demucsModel: v));
                },
              ),
              const SizedBox(height: 6),
              Text(
                '日常真人歌曲保持“标准人声”即可；制作初音未来等电子合成歌姬歌曲时，推荐切换到“歌姬 / 二次元增强”（约 195MB，首次使用自动从国内源下载）。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.45,
                  color: palette.textSecondary,
                ),
              ),
            ],
            const SizedBox(height: 14),
            _buildDropdownField(
              label: '歌词翻译与注解方式',
              value: _config.analysisProfile,
              items: kAnalysisProfiles
                  .map(
                    (id) => DropdownMenuItem<String>(
                      value: id,
                      child: Text(
                        _analysisProfileLabel(id),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                  .toList(),
              onChanged: (v) {
                if (v == null) return;
                setState(
                  () => _config = _config.copyWith(analysisProfile: v),
                );
              },
            ),
            const SizedBox(height: 14),
            _buildDropdownField(
              label: '单词与例句朗读音色',
              value: _config.tts.provider,
              items: kTtsProviders
                  .map(
                    (id) => DropdownMenuItem<String>(
                      value: id,
                      child: Text(
                        _ttsProviderLabel(id),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                  .toList(),
              onChanged: (v) {
                if (v == null) return;
                setState(
                  () => _config = _config.copyWith(
                    tts: _config.tts.copyWith(provider: v),
                  ),
                );
              },
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('使用国内下载加速'),
              subtitle: Text(
                '下载语音识别与分离模型时自动走国内镜像，速度更快',
                style: TextStyle(fontSize: 12, color: palette.textSecondary),
              ),
              value: _config.useCnMirror,
              onChanged: (v) {
                setState(() => _config = _config.copyWith(useCnMirror: v));
              },
            ),
            const Divider(height: 24),
            if (_config.analysisProfile == 'cloud_llm') ...[
              const Text(
                '在线翻译服务配置',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              _buildDropdownField(
                label: '服务商',
                value: _config.deepseek.provider,
                items: kLlmProviderPresets
                    .map(
                      (preset) => DropdownMenuItem<String>(
                        value: preset.id,
                        child: Text(preset.displayName),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  _onLlmProviderChanged(v);
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _baseUrlController,
                decoration: const InputDecoration(
                  labelText: '接口地址',
                  hintText: 'https://api.deepseek.com',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _modelController,
                decoration: const InputDecoration(
                  labelText: '模型名称',
                  hintText: 'deepseek-chat',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _apiKeyController,
                obscureText: _obscureApiKey,
                decoration: InputDecoration(
                  labelText: 'API 密钥',
                  hintText: '粘贴你的 API 密钥（留空则读取系统环境变量）',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscureApiKey ? '显示密钥' : '隐藏密钥',
                    onPressed: () {
                      setState(() => _obscureApiKey = !_obscureApiKey);
                    },
                    icon: Icon(
                      _obscureApiKey
                          ? Icons.visibility_rounded
                          : Icons.visibility_off_rounded,
                    ),
                  ),
                ),
              ),
            ] else if (_config.analysisProfile == 'local_llm') ...[
              const Text(
                '本地大模型配置',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              _buildDropdownField(
                label: '连接方式',
                value: _config.localLlm.mode,
                items: const [
                  DropdownMenuItem(
                    value: 'openai_server',
                    child: Text('连接本机服务（Ollama / llama.cpp，推荐）'),
                  ),
                  DropdownMenuItem(
                    value: 'gguf',
                    child: Text('直接加载本地 GGUF 模型文件'),
                  ),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setState(
                    () => _config = _config.copyWith(
                      localLlm: _config.localLlm.copyWith(mode: v),
                    ),
                  );
                },
              ),
              const SizedBox(height: 12),
              if (_config.localLlm.mode == 'openai_server') ...[
                if (_isDesktop) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: palette.surfaceSubtle,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: palette.borderSubtle),
                    ),
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (setupOllamaPath != null)
                          FilledButton.tonalIcon(
                            onPressed: _busyEngineTask
                                ? null
                                : () =>
                                    _confirmAndRunSetupOllama(setupOllamaPath),
                            icon: const Icon(Icons.download_rounded, size: 18),
                            label: const Text('一键安装并配置 Ollama'),
                          ),
                        OutlinedButton.icon(
                          onPressed:
                              _detectingOllama ? null : _detectOllamaModels,
                          icon: _detectingOllama
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: RepaintBoundary(
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                )
                              : const Icon(Icons.radar_rounded, size: 18),
                          label: Text(
                            _detectingOllama ? '正在检测...' : '自动检测已装模型',
                          ),
                        ),
                        TextButton.icon(
                          key: const Key('settings_ollama_guide_btn'),
                          onPressed: _showOllamaManualGuideDialog,
                          icon: const Icon(Icons.menu_book_rounded, size: 18),
                          label: const Text('查看手动安装教程'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                TextField(
                  controller: _localLlmUrlController,
                  decoration: const InputDecoration(
                    labelText: '本机服务地址',
                    hintText: 'http://127.0.0.1:11434/v1',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _localLlmModelController,
                  decoration: const InputDecoration(
                    labelText: '模型名称',
                    hintText: 'qwen2.5:7b',
                    border: OutlineInputBorder(),
                  ),
                ),
              ] else ...[
                TextField(
                  controller: _localLlmGgufController,
                  decoration: const InputDecoration(
                    labelText: 'GGUF 模型文件路径',
                    hintText: '留空时自动在模型目录中查找',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ] else ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: palette.surfaceSubtle,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: palette.borderSubtle),
                ),
                child: Text(
                  '当前为离线词典模式：无需联网，也无需填写任何密钥，使用本机日语分词与内置词典自动标注假名和释义。',
                  style: TextStyle(color: palette.textSecondary),
                ),
              ),
            ],
            const SizedBox(height: 16),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _savingConfig ? null : _saveConfig,
                icon: _savingConfig
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: RepaintBoundary(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : const Icon(Icons.save_rounded, size: 18),
                label: Text(_savingConfig ? '正在保存...' : '保存设置'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDiagnosticsCard(UtaePalette palette) {
    final canRun =
        (_envStatus?.isReady ?? false) && widget.storage.hasConfiguredDataDir;
    final diagnosticError = _diagnosticError;
    final probeReport = _probeReport;
    final checkReport = _checkReport;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSectionHeader(
              icon: Icons.health_and_safety_rounded,
              title: '电脑环境检测',
              palette: palette,
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              children: [
                FilledButton.tonalIcon(
                  onPressed: (!canRun || _busyEngineTask) ? null : _runProbe,
                  icon: _runningProbe
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: RepaintBoundary(
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : const Icon(Icons.memory_rounded, size: 18),
                  label: Text(_runningProbe ? '正在检测...' : '检测电脑配置'),
                ),
                FilledButton.tonalIcon(
                  onPressed:
                      (!canRun || _busyEngineTask) ? null : _runDeepCheckConfig,
                  icon: _runningCheck
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: RepaintBoundary(
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : const Icon(Icons.fact_check_rounded, size: 18),
                  label: Text(_runningCheck ? '正在检查...' : '检查当前设置'),
                ),
              ],
            ),
            if (diagnosticError != null) ...[
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: palette.dangerBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: palette.dangerFg.withValues(alpha: 0.45),
                  ),
                ),
                child: SelectableText(
                  diagnosticError,
                  style: TextStyle(color: palette.dangerFg, fontSize: 13),
                ),
              ),
            ],
            if (probeReport != null) ...[
              const SizedBox(height: 16),
              _buildProbeResultView(probeReport, palette),
            ],
            if (checkReport != null) ...[
              const SizedBox(height: 16),
              _buildCheckConfigResultView(checkReport, palette),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProbeResultView(ProbeReport report, UtaePalette palette) {
    final hw = report.hardware;
    final rec = report.recommendedPreset;
    final gpuDesc = hw.nvidiaGpu.detected
        ? '${hw.nvidiaGpu.name} (${hw.nvidiaGpu.vramMb} MB) · CUDA ${hw.nvidiaGpu.cudaAvailable ? '可用' : '未就绪'}'
        : '未检测到 NVIDIA 独立显卡';
    final dmlDesc = hw.directml.ortDirectmlInstalled
        ? 'DirectML 运行时已就绪 · 分离模型${hw.directml.separatorModelPresent ? '已就位' : '未下载'}'
        : '未安装 DirectML 运行时';
    final ollamaDesc = hw.localLlmService.running
        ? '运行中 (${hw.localLlmService.serviceType}) · ${hw.localLlmService.models.length} 个模型'
        : '未运行';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '电脑配置检测结果',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              const Spacer(),
              if (rec != null)
                _buildStatusPill(
                  label: '推荐：${rec.name}',
                  bg: palette.accentSoft,
                  fg: palette.accent,
                  borderColor: palette.accentBorder,
                ),
            ],
          ),
          const SizedBox(height: 10),
          _buildInfoRow(
            '处理器与内存',
            '${hw.cpuCores} 核 · 内存 ${hw.ramTotalMb} MB（可用 ${hw.ramAvailableMb} MB）',
            palette,
          ),
          const SizedBox(height: 4),
          _buildInfoRow('NVIDIA 显卡', gpuDesc, palette),
          const SizedBox(height: 4),
          _buildInfoRow('普通显卡加速', dmlDesc, palette),
          const SizedBox(height: 4),
          _buildInfoRow(
            '音频处理组件',
            hw.ffmpeg.available ? '可用 (${hw.ffmpeg.path})' : '未检测到',
            palette,
          ),
          const SizedBox(height: 4),
          _buildInfoRow(
            '数据盘剩余',
            '${hw.diskFreeGb.toStringAsFixed(2)} GB',
            palette,
          ),
          const SizedBox(height: 4),
          _buildInfoRow('本机大模型', ollamaDesc, palette),
          if (rec != null) ...[
            const Divider(height: 20),
            Text(
              '推荐方案：${_audioProfileShortLabel(rec.audioProfile)} · ${_analysisProfileShortLabel(rec.analysisProfile)} · ${_ttsProviderShortLabel(rec.ttsProvider)}（${rec.estimatedTimeDesc}）',
              style: TextStyle(fontSize: 13, color: palette.textSecondary),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCheckConfigResultView(
    CheckConfigReport report,
    UtaePalette palette,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '当前设置检查结果',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              const Spacer(),
              _buildStatusPill(
                label: report.ok
                    ? '全部通过'
                    : '发现 ${report.errors.length} 项问题',
                bg: report.ok ? palette.successBg : palette.dangerBg,
                fg: report.ok ? palette.successFg : palette.dangerFg,
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final item in report.checks) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _checkStatusIcon(item.status, palette),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.message,
                          style: TextStyle(
                            fontSize: 13,
                            color: palette.textPrimary,
                          ),
                        ),
                        if (item.hint.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            '建议：${item.hint}',
                            style: TextStyle(
                              fontSize: 12,
                              color: palette.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _checkStatusIcon(String status, UtaePalette palette) {
    switch (status) {
      case 'ok':
        return Icon(
          Icons.check_circle_rounded,
          size: 18,
          color: palette.successFg,
        );
      case 'warning':
        return Icon(
          Icons.warning_amber_rounded,
          size: 18,
          color: palette.warningFg,
        );
      case 'error':
        return Icon(
          Icons.error_rounded,
          size: 18,
          color: palette.dangerFg,
        );
      default:
        return Icon(
          Icons.remove_circle_outline_rounded,
          size: 18,
          color: palette.textMuted,
        );
    }
  }

  Widget _buildModelsManagementCard(UtaePalette palette) {
    final canClean =
        (_envStatus?.isReady ?? false) && widget.storage.hasConfiguredDataDir;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSectionHeader(
              icon: Icons.storage_rounded,
              title: '模型缓存管理',
              palette: palette,
              trailing: IconButton(
                tooltip: '刷新占用空间',
                onPressed: _busyEngineTask ? null : _refreshModelsSize,
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '已下载模型占用空间',
                        style: TextStyle(
                          fontSize: 12,
                          color: palette.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _formatBytes(_modelsSizeBytes),
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: palette.dangerBg,
                    foregroundColor: palette.dangerFg,
                  ),
                  onPressed: (!canClean || _busyEngineTask)
                      ? null
                      : _confirmAndCleanModels,
                  icon: _cleaningModels
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: RepaintBoundary(
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : const Icon(Icons.delete_sweep_rounded, size: 18),
                  label: Text(
                    _cleaningModels ? '正在清理...' : '清理模型缓存',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 软件内实时进度安装弹窗：直接托管安装脚本进程、实时流式显示进度与日志，支持一键取消并清理进程树。
class _EnvInstallProgressDialog extends StatefulWidget {
  final String scriptPath;
  final List<String> scriptArgs;
  final bool isRepair;

  const _EnvInstallProgressDialog({
    required this.scriptPath,
    required this.scriptArgs,
    required this.isRepair,
  });

  @override
  State<_EnvInstallProgressDialog> createState() =>
      _EnvInstallProgressDialogState();
}

class _EnvInstallProgressDialogState extends State<_EnvInstallProgressDialog> {
  static const int _maxLogLines = 250;
  static const Duration _logFlushInterval = Duration(milliseconds: 50);
  static final RegExp _ansiPattern = RegExp(r'\x1B\[[0-9;]*[a-zA-Z]');

  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  final ScrollController _logScrollController = ScrollController();
  Timer? _logFlushTimer;
  bool _logDirty = false;

  final List<String> _logLines = <String>[];
  String _stdoutPending = '';
  String _stderrPending = '';

  String _stageText = '正在准备安装程序...';
  double? _progress;
  bool _running = true;
  bool _succeeded = false;
  bool _cancelled = false;
  bool _cancelling = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _startProcess();
  }

  @override
  void dispose() {
    _cancelLogFlushTimer();
    _stdoutSub?.cancel();
    _stderrSub?.cancel();
    if (_running) {
      _process?.kill();
    }
    _logScrollController.dispose();
    super.dispose();
  }

  Future<void> _startProcess() async {
    try {
      final isPowerShell =
          widget.scriptPath.toLowerCase().endsWith('.ps1');
      final executable = isPowerShell ? 'powershell' : 'cmd';
      final args = isPowerShell
          ? <String>[
              '-NoProfile',
              '-ExecutionPolicy',
              'Bypass',
              '-File',
              widget.scriptPath,
              ...widget.scriptArgs,
            ]
          : <String>[
              '/c',
              widget.scriptPath,
              ...widget.scriptArgs,
            ];

      final proc = await Process.start(
        executable,
        args,
        workingDirectory: p.dirname(widget.scriptPath),
        environment: const <String, String>{
          'PYTHONIOENCODING': 'utf-8',
          'PYTHONUTF8': '1',
          'NO_COLOR': '1',
        },
      );
      if (!mounted) {
        proc.kill();
        return;
      }
      _process = proc;

      _stdoutSub = proc.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) => _handleChunk(chunk, isStderr: false));
      _stderrSub = proc.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) => _handleChunk(chunk, isStderr: true));

      final exitCode = await proc.exitCode;
      await _stdoutSub?.cancel();
      await _stderrSub?.cancel();
      _flushPendingLines();
      _cancelLogFlushTimer();

      if (!mounted) return;
      setState(() {
        _running = false;
        _cancelling = false;
        if (_cancelled) {
          _succeeded = false;
          _stageText = '已取消安装';
          _progress = 0.0;
        } else if (exitCode == 0) {
          _succeeded = true;
          _stageText = '安装完成！制歌环境已就绪';
          _progress = 1.0;
        } else {
          _succeeded = false;
          _stageText = '安装未完成，请查看下方日志详情';
          _progress = 0.0;
          _errorMessage = '安装程序异常退出（错误码 $exitCode），可复制下方日志排查原因。';
        }
      });
      _scrollLogToBottom();
    } catch (e) {
      _cancelLogFlushTimer();
      if (!mounted) return;
      setState(() {
        _running = false;
        _succeeded = false;
        _cancelling = false;
        _stageText = '启动安装程序失败';
        _progress = 0.0;
        _errorMessage = '无法启动安装程序：$e';
      });
    }
  }

  void _handleChunk(String chunk, {required bool isStderr}) {
    if (!mounted) return;
    final combined = (isStderr ? _stderrPending : _stdoutPending) + chunk;
    final segments = combined.split(RegExp(r'\r\n|\n|\r'));
    final trailing = segments.isNotEmpty ? segments.removeLast() : '';
    if (isStderr) {
      _stderrPending = trailing;
    } else {
      _stdoutPending = trailing;
    }
    if (segments.isEmpty) return;

    var changed = false;
    for (final rawLine in segments) {
      final cleaned = rawLine.replaceAll(_ansiPattern, '').trimRight();
      if (cleaned.trim().isEmpty) continue;
      _appendLogLineLocked(cleaned);
      _updateStageFromLine(cleaned);
      changed = true;
    }
    if (changed) {
      _scheduleLogFlush();
    }
  }

  void _scheduleLogFlush() {
    _logDirty = true;
    if (_logFlushTimer?.isActive ?? false) return;
    _logFlushTimer = Timer(_logFlushInterval, () {
      _logFlushTimer = null;
      if (!mounted || !_logDirty) return;
      _logDirty = false;
      setState(() {});
      _scrollLogToBottom();
    });
  }

  void _cancelLogFlushTimer() {
    _logFlushTimer?.cancel();
    _logFlushTimer = null;
    _logDirty = false;
  }

  void _flushPendingLines() {
    for (final pending in [_stdoutPending, _stderrPending]) {
      final cleaned = pending.replaceAll(_ansiPattern, '').trimRight();
      if (cleaned.trim().isNotEmpty) {
        _appendLogLineLocked(cleaned);
        _updateStageFromLine(cleaned);
      }
    }
    _stdoutPending = '';
    _stderrPending = '';
  }

  void _appendLogLineLocked(String line) {
    _logLines.add(line);
    if (_logLines.length > _maxLogLines) {
      _logLines.removeRange(0, _logLines.length - _maxLogLines);
    }
  }

  void _updateStageFromLine(String line) {
    if (line.contains('[步骤 0/3]')) {
      _stageText = '步骤 0/3：正在检测电脑硬件配置...';
      _progress = 0.10;
    } else if (line.contains('[步骤 1/3]')) {
      _stageText = '步骤 1/3：正在准备环境管理工具 uv...';
      _progress = 0.25;
    } else if (line.contains('[步骤 2/3]')) {
      _stageText = '步骤 2/3：正在高速下载运行环境与组件（请耐心等待）...';
      _progress = null;
    } else if (line.contains('[步骤 3/3]')) {
      _stageText = '步骤 3/3：正在自检环境并自动保存配置...';
      _progress = 0.88;
    } else if (line.contains('[安装完成]')) {
      _stageText = '安装完成！制歌环境已就绪';
      _progress = 1.0;
    }
  }

  void _scrollLogToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_logScrollController.hasClients) return;
      _logScrollController.jumpTo(
        _logScrollController.position.maxScrollExtent,
      );
    });
  }

  Future<void> _cancelInstall() async {
    if (!_running || _cancelling) return;
    _cancelLogFlushTimer();
    setState(() {
      _cancelling = true;
      _cancelled = true;
      _stageText = '正在取消安装并清理后台进程...';
    });
    final proc = _process;
    if (proc == null) return;
    proc.kill();
    if (Platform.isWindows) {
      try {
        await Process.run(
          'taskkill',
          ['/F', '/T', '/PID', '${proc.pid}'],
        );
      } catch (_) {
        // 进程可能已退出，忽略清理过程中的异常。
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    final Widget statusIcon;
    final String titleText;
    if (_running) {
      statusIcon = RepaintBoundary(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
            strokeWidth: 2.4,
            color: palette.accent,
          ),
        ),
      );
      titleText = widget.isRepair ? '正在修复制歌环境' : '正在安装制歌环境';
    } else if (_succeeded) {
      statusIcon = Icon(
        Icons.check_circle_rounded,
        size: 22,
        color: palette.successFg,
      );
      titleText = '制歌环境安装完成';
    } else if (_cancelled) {
      statusIcon = Icon(
        Icons.cancel_rounded,
        size: 22,
        color: palette.warningFg,
      );
      titleText = '已取消安装';
    } else {
      statusIcon = Icon(
        Icons.error_rounded,
        size: 22,
        color: palette.dangerFg,
      );
      titleText = '安装未完成';
    }

    final errorMessage = _errorMessage;

    return PopScope(
      canPop: !_running,
      child: AlertDialog(
        backgroundColor: palette.surfaceCard,
        title: Row(
          children: [
            statusIcon,
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                titleText,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _stageText,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              RepaintBoundary(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: _progress,
                    minHeight: 7,
                    backgroundColor: palette.surfaceSubtle,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      _succeeded
                          ? palette.successFg
                          : (!_running && !_succeeded)
                              ? palette.dangerFg
                              : palette.accent,
                    ),
                  ),
                ),
              ),
              if (errorMessage != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: palette.dangerBg,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: palette.dangerFg.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Text(
                    errorMessage,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: palette.dangerFg,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              RepaintBoundary(
                child: Container(
                  width: double.infinity,
                  height: 240,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: palette.borderSubtle),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(9),
                    child: Material(
                      color: palette.surfaceSubtle,
                      child: SelectionArea(
                        child: Scrollbar(
                          controller: _logScrollController,
                          thumbVisibility: true,
                          child: ListView.builder(
                            controller: _logScrollController,
                            padding: const EdgeInsets.all(10),
                            physics: const ClampingScrollPhysics(),
                            itemCount:
                                _logLines.isEmpty ? 1 : _logLines.length,
                            itemBuilder: (context, index) {
                              final lineText = _logLines.isEmpty
                                  ? '正在启动安装程序，请稍候...'
                                  : _logLines[index];
                              return Text(
                                lineText,
                                softWrap: true,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.45,
                                  fontFamily: 'Consolas',
                                  fontFamilyFallback: const ['monospace'],
                                  color: palette.textPrimary,
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (_running)
            OutlinedButton.icon(
              onPressed: _cancelling ? null : _cancelInstall,
              icon: const Icon(Icons.stop_circle_outlined, size: 18),
              label: Text(_cancelling ? '正在取消...' : '取消安装'),
            )
          else if (_succeeded)
            FilledButton.icon(
              onPressed: () => Navigator.of(context).pop(true),
              icon: const Icon(Icons.check_rounded, size: 18),
              label: const Text('完成并刷新'),
            )
          else
            FilledButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('关闭'),
            ),
        ],
      ),
    );
  }
}
