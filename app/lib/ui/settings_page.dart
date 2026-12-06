import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/engine_config.dart';
import '../models/engine_models.dart';
import '../services/engine_runner.dart';
import '../services/storage.dart';
import 'theme/utae_theme.dart';

/// Windows/桌面端专属：设置与体检中心。
///
/// 包含 4 个分区卡片：
/// 1. 目录与引擎环境（Utae_Data 切换、三级自动探测状态、手动覆盖与恢复自动探测）
/// 2. 引擎档位与大模型配置（严格对齐 config.json 真实 Schema，无损保存）
/// 3. 一键体检（--probe 硬件体检、--check-config --deep 深度配置校验）
/// 4. 外置模型管理（Utae_Data/models/ 磁盘占用与带二次确认的 --clean-models 清理）
class SettingsPage extends StatefulWidget {
  final StorageService storage;
  final EngineRunner? engineRunner;
  final bool? isDesktopOverride;

  const SettingsPage({
    super.key,
    required this.storage,
    this.engineRunner,
    this.isDesktopOverride,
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

  Future<void> _loadAll() async {
    setState(() => _loading = true);
    await _runner.loadOverrides();
    final env = _runner.detectEnvironment();

    EngineConfigModel loadedConfig = EngineConfigModel.defaults();
    var modelsBytes = 0;
    if (widget.storage.hasConfiguredDataDir) {
      try {
        loadedConfig = await widget.storage.loadEngineConfig();
      } catch (e) {
        if (mounted) {
          _showSnack('读取 config.json 失败，已使用默认值：$e', isError: true);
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

  Future<void> _pickDataDirectory() async {
    final selected = await FilePicker.platform.getDirectoryPath(
      dialogTitle: '选择 Utae_Data 外部数据目录',
    );
    if (selected == null || selected.trim().isEmpty) return;

    await widget.storage.setDataDir(selected);
    // 切换目录后立即重新加载新目录的 config.json 与 models/ 占用，并清空旧体检结果
    EngineConfigModel reloaded = EngineConfigModel.defaults();
    try {
      reloaded = await widget.storage.loadEngineConfig();
    } catch (e) {
      if (mounted) {
        _showSnack('读取新目录 config.json 失败，已使用默认值：$e', isError: true);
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
    _showSnack('已切换 Utae_Data 目录并重新加载配置');
  }

  Future<void> _pickPythonExecutable() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 Python 解释器（python.exe）',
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
      dialogTitle: '选择包含 main.py 的 engine 目录',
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
    _showSnack('已恢复引擎路径自动探测');
  }

  String? _resolveSetupEnvScriptPath() {
    if (!_isDesktop || !Platform.isWindows) return null;
    final candidates = <String>[];
    final engineDir = _envStatus?.engineDir;
    if (engineDir != null && engineDir.trim().isNotEmpty) {
      candidates.add(p.join(engineDir, 'setup_env.bat'));
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    if (exeDir.trim().isNotEmpty) {
      candidates.add(p.join(exeDir, 'engine', 'setup_env.bat'));
    }
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  Future<void> _confirmAndRunSetupEnv(String scriptPath) async {
    if (!_isDesktop || !Platform.isWindows || _busyEngineTask) return;
    var useCnMirror = true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final dialogPalette = UtaePalette.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            backgroundColor: dialogPalette.surfaceCard,
            title: Text(
              '一键初始化制歌引擎',
              style: TextStyle(
                fontWeight: FontWeight.w700,
                color: dialogPalette.textPrimary,
              ),
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '将打开独立终端窗口自动安装独立包管理器 uv、Python 3.11 隔离虚拟环境，并按是否配备 NVIDIA 显卡自动适配 CUDA / CPU 档位（不污染系统 Python）。',
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.5,
                      color: dialogPalette.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  CheckboxListTile(
                    value: useCnMirror,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    activeColor: dialogPalette.accent,
                    title: Text(
                      '使用国内镜像加速（--cn-mirror，推荐国内网络）',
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
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('取消'),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.of(ctx).pop(true),
                icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                label: const Text('确认启动初始化'),
              ),
            ],
          ),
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
          'Utae 制歌引擎初始化',
          scriptPath,
          if (useCnMirror) '--cn-mirror',
        ],
        workingDirectory: p.dirname(scriptPath),
      );
      if (!mounted) return;
      _showSnack('初始化窗口已启动，等待其提示完成后点击右上角刷新按钮即可就绪！');
    } catch (e) {
      if (!mounted) return;
      _showSnack('启动初始化窗口失败：$e', isError: true);
    }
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
      _showSnack('请先选择 Utae_Data 数据目录后再保存配置', isError: true);
      return;
    }
    setState(() => _savingConfig = true);
    try {
      final updated = _collectFormConfig();
      await widget.storage.saveEngineConfig(updated);
      if (!mounted) return;
      setState(() => _config = updated);
      _showSnack('配置已无损保存至 config.json');
    } catch (e) {
      if (!mounted) return;
      _showSnack('保存配置失败：$e', isError: true);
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
      setState(() => _diagnosticError = '硬件体检失败：$e');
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
      setState(() => _diagnosticError = '深度配置校验失败：$e');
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
        title: const Text('确认清理外置模型缓存？'),
        content: Text(
          '将删除 Utae_Data/models/ 下的全部已下载 AI 模型与词典缓存（当前占用 ${_formatBytes(_modelsSizeBytes)}）。\n'
          '不会影响已制作的歌曲包（songs/）与个人学习记录（user_data/），下次制歌时按需重新下载。',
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
            ? '外置模型清理完成，已释放 ${report.freedMb.toStringAsFixed(2)} MB'
            : '外置模型目录不存在，无需清理',
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('清理外置模型失败：$e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _cleaningModels = false);
      }
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    final palette = UtaePalette.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          msg,
          style: isError ? TextStyle(color: palette.dangerFg) : null,
        ),
        backgroundColor: isError ? palette.dangerBg : null,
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
        return 'local_cuda — NVIDIA GPU 满血双轨分离与对齐';
      case 'local_directml':
        return 'local_directml — Windows DirectML 通用显卡分离';
      case 'local_cpu':
        return 'local_cpu — 本地 CPU 稳定兜底双轨分离';
      case 'cloud_full':
        return 'cloud_full — 全云端分离与对齐（Replicate + Whisper）';
      case 'lite_single':
        return 'lite_single — 极简零模型单轨体验模式';
      default:
        return id;
    }
  }

  static String _analysisProfileLabel(String id) {
    switch (id) {
      case 'cloud_llm':
        return 'cloud_llm — 云端大模型深度翻译、语法与词典';
      case 'local_llm':
        return 'local_llm — 本地大模型（Ollama / GGUF，免 API Key）';
      case 'local_nlp':
        return 'local_nlp — 纯本地日语分词 + 离线词典（零模型/免 API）';
      default:
        return id;
    }
  }

  static String _ttsProviderLabel(String id) {
    switch (id) {
      case 'auto':
        return 'auto — 联网优先 edge-tts，离线自动切 sherpa-onnx';
      case 'edge_tts':
        return 'edge_tts — 微软在线真人日语发音';
      case 'local_onnx':
        return 'local_onnx — sherpa-onnx 纯离线本地发音';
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
                      '桌面端专属功能',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '移动端仅提供纯离线练唱播放，桌面端引擎设置与体检中心仅在 Windows 桌面端可用。',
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
          '引擎设置与体检中心',
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: palette.textPrimary,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '重新检测环境与磁盘占用',
            onPressed: _loading ? null : _loadAll,
            icon: const Icon(Icons.refresh_rounded),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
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
    final dataDir = widget.storage.dataDir;
    final setupEnvPath = _resolveSetupEnvScriptPath();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSectionHeader(
              icon: Icons.terminal_rounded,
              title: '1. 目录与引擎环境',
              palette: palette,
              trailing: _buildStatusPill(
                label: (env != null && env.isReady)
                    ? '引擎就绪 · ${env.sourceLabel}'
                    : '引擎未就绪',
                bg: envReady
                    ? palette.successBg
                    : palette.warningBg,
                fg: envReady
                    ? palette.successFg
                    : palette.warningFg,
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Utae_Data 外部数据目录',
                        style: TextStyle(
                          fontSize: 12,
                          color: palette.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        dataDir ?? '尚未配置（请先选择外部数据目录）',
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          color: palette.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  onPressed: _busyEngineTask ? null : _pickDataDirectory,
                  icon: const Icon(Icons.folder_open_rounded, size: 18),
                  label: const Text('切换目录'),
                ),
              ],
            ),
            const Divider(height: 28),
            if (env != null && env.isReady) ...[
              _buildInfoRow('Python 解释器', env.pythonExecutable ?? '-', palette),
              const SizedBox(height: 6),
              _buildInfoRow('Engine 目录', env.engineDir ?? '-', palette),
              const SizedBox(height: 6),
              _buildInfoRow('入口脚本', env.mainScriptPath ?? '-', palette),
            ] else if (env != null && env.guidanceMessage.isNotEmpty) ...[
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
            ],
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (setupEnvPath != null && !envReady)
                  FilledButton.icon(
                    onPressed: _busyEngineTask
                        ? null
                        : () => _confirmAndRunSetupEnv(setupEnvPath),
                    icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                    label: const Text('一键初始化制歌引擎'),
                  ),
                OutlinedButton.icon(
                  onPressed: _busyEngineTask ? null : _pickPythonExecutable,
                  icon: const Icon(Icons.code_rounded, size: 18),
                  label: const Text('手动指定 python.exe'),
                ),
                OutlinedButton.icon(
                  onPressed: _busyEngineTask ? null : _pickEngineDirectory,
                  icon: const Icon(Icons.folder_special_rounded, size: 18),
                  label: const Text('手动指定 engine 目录'),
                ),
                if (setupEnvPath != null && envReady)
                  OutlinedButton.icon(
                    onPressed: _busyEngineTask
                        ? null
                        : () => _confirmAndRunSetupEnv(setupEnvPath),
                    icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                    label: const Text('一键初始化制歌引擎'),
                  ),
                if (_runner.hasManualOverride)
                  TextButton.icon(
                    onPressed: _busyEngineTask ? null : _resetAutoDetect,
                    icon: const Icon(Icons.restore_rounded, size: 18),
                    label: const Text('恢复自动探测'),
                  ),
              ],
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
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSectionHeader(
              icon: Icons.tune_rounded,
              title: '2. 引擎档位与大模型配置（config.json）',
              palette: palette,
            ),
            const SizedBox(height: 16),
            _buildDropdownField(
              label: '音频分离与对齐档位（audio_profile）',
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
            const SizedBox(height: 14),
            _buildDropdownField(
              label: '歌词解析与翻译档位（analysis_profile）',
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
              label: '单词/单句发音后端（tts.provider）',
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
              title: const Text('启用国内 HuggingFace 镜像加速（use_cn_mirror）'),
              subtitle: Text(
                '下载 Whisper / 模型权重时使用 hf-mirror.com，兼容系统代理',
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
                '云端大模型配置（deepseek.* OpenAI 兼容协议）',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              _buildDropdownField(
                label: '大模型厂商预设（provider）',
                value: _config.deepseek.provider,
                items: kLlmProviderPresets
                    .map(
                      (p) => DropdownMenuItem<String>(
                        value: p.id,
                        child: Text('${p.displayName} (${p.id})'),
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
                  labelText: 'Base URL（base_url）',
                  hintText: 'https://api.deepseek.com',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _modelController,
                decoration: const InputDecoration(
                  labelText: '模型名称（model）',
                  hintText: 'deepseek-chat',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _apiKeyController,
                obscureText: _obscureApiKey,
                decoration: InputDecoration(
                  labelText: 'API Key（api_key）',
                  hintText: '留空时可由系统环境变量 / 未跟踪 .env 提供',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscureApiKey ? '显示明文' : '隐藏密钥',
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
                '本地大模型配置（local_llm.*）',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              _buildDropdownField(
                label: '本地运行方式（local_llm.mode）',
                value: _config.localLlm.mode,
                items: const [
                  DropdownMenuItem(
                    value: 'openai_server',
                    child: Text('openai_server — 连接本机 Ollama / llama.cpp 服务（零编译首选）'),
                  ),
                  DropdownMenuItem(
                    value: 'gguf',
                    child: Text('gguf — 内置 llama-cpp-python 加载本地 GGUF 模型'),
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
                TextField(
                  controller: _localLlmUrlController,
                  decoration: const InputDecoration(
                    labelText: '本地服务地址（local_llm.base_url）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _localLlmModelController,
                  decoration: const InputDecoration(
                    labelText: '本地模型名（local_llm.model）',
                    border: OutlineInputBorder(),
                  ),
                ),
              ] else ...[
                TextField(
                  controller: _localLlmGgufController,
                  decoration: const InputDecoration(
                    labelText: 'GGUF 文件路径（local_llm.gguf_path，留空自动扫描 models/gguf/）',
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
                  '当前为纯本地免 API 模式（local_nlp）：无需配置任何大模型 API Key，使用本地日语分词与内置离线词典。',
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
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_rounded, size: 18),
                label: Text(_savingConfig ? '正在保存...' : '保存配置'),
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
              title: '3. 一键体检',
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
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.memory_rounded, size: 18),
                  label: Text(_runningProbe ? '正在体检...' : '硬件体检（--probe）'),
                ),
                FilledButton.tonalIcon(
                  onPressed:
                      (!canRun || _busyEngineTask) ? null : _runDeepCheckConfig,
                  icon: _runningCheck
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.fact_check_rounded, size: 18),
                  label: Text(
                    _runningCheck
                        ? '正在校验...'
                        : '深度配置校验（--check-config --deep）',
                  ),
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
        : '未检测到 NVIDIA 独显';
    final dmlDesc = hw.directml.ortDirectmlInstalled
        ? 'DirectML 运行时已装 · ONNX 模型${hw.directml.separatorModelPresent ? '已就位' : '未放置'}'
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
                '硬件体检结果',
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
            'CPU / 内存',
            '${hw.cpuCores} 核 · 物理内存 ${hw.ramTotalMb} MB（可用 ${hw.ramAvailableMb} MB）',
            palette,
          ),
          const SizedBox(height: 4),
          _buildInfoRow('NVIDIA GPU', gpuDesc, palette),
          const SizedBox(height: 4),
          _buildInfoRow('DirectML', dmlDesc, palette),
          const SizedBox(height: 4),
          _buildInfoRow(
            'FFmpeg',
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
              '引擎推荐档位：audio_profile=${rec.audioProfile} · analysis_profile=${rec.analysisProfile} · tts=${rec.ttsProvider}（${rec.estimatedTimeDesc}）',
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
                '深度配置校验结果',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              const Spacer(),
              _buildStatusPill(
                label: report.ok
                    ? '全部通过'
                    : '发现 ${report.errors.length} 项错误',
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
              title: '4. 外置模型管理',
              palette: palette,
              trailing: IconButton(
                tooltip: '刷新磁盘占用',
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
                        'Utae_Data/models/ 当前磁盘占用',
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
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.delete_sweep_rounded, size: 18),
                  label: Text(
                    _cleaningModels ? '正在清理...' : '清理外置模型（--clean-models）',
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
