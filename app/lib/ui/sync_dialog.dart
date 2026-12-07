import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/storage.dart';
import '../services/sync_client.dart';
import '../services/sync_server.dart';
import 'theme/utae_theme.dart';

enum _BannerTone { info, success, error }

/// 双端局域网双向同步与离线笔记备份弹窗：
/// - Windows 桌面端：按需启动纯 Dart 局域网 HTTP 同步服务端，展示二维码与 6 位配对码，关闭弹窗即刻停服释放端口；
/// - Android 移动端：严禁实例化服务端，仅作为客户端连接电脑增量拉歌并双向合并笔记；
/// - 双端均提供离线 JSON 笔记备份导出/导入兜底（按 updatedAt 智能合并）。
class SyncDialog extends StatefulWidget {
  const SyncDialog({
    super.key,
    required this.storage,
    this.isDesktopOverride,
    this.autoStartServer = true,
  });

  final StorageService storage;
  final bool? isDesktopOverride;
  final bool autoStartServer;

  static Future<bool> show(
    BuildContext context, {
    required StorageService storage,
    bool? isDesktopOverride,
    bool autoStartServer = true,
  }) async {
    final changed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (_) => SyncDialog(
        storage: storage,
        isDesktopOverride: isDesktopOverride,
        autoStartServer: autoStartServer,
      ),
    );
    return changed ?? false;
  }

  @override
  State<SyncDialog> createState() => _SyncDialogState();
}

class _SyncDialogState extends State<SyncDialog> {
  static const String _prefLastSyncHost = 'utae_last_sync_host';

  // 仅桌面端按需创建的局域网同步服务（Android 端永为 null）
  SyncServer? _server;
  SyncServerInfo? _serverInfo;
  String? _selectedHost;
  bool _startingServer = false;
  bool _firewallBusy = false;
  String? _serverError;
  final ScrollController _desktopLogScrollController = ScrollController();

  // 仅移动端客户端同步状态
  final TextEditingController _hostController = TextEditingController();
  final TextEditingController _tokenController = TextEditingController();
  final SyncClient _syncClient = SyncClient();
  bool _pinging = false;
  bool _syncing = false;
  SyncProgress? _syncProgress;
  SyncRunResult? _lastSyncResult;

  // 离线笔记备份状态
  bool _backupBusy = false;

  // 弹窗内轻量反馈提示条
  String? _bannerMessage;
  _BannerTone _bannerTone = _BannerTone.info;

  // 是否发生曲库或笔记变更（关闭弹窗时返回给曲库页决定是否刷新）
  bool _changed = false;

  bool get _isDesktop =>
      widget.isDesktopOverride ??
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  @override
  void initState() {
    super.initState();
    if (_isDesktop) {
      if (widget.autoStartServer) {
        unawaited(_startDesktopServer());
      }
    } else {
      unawaited(_loadLastSyncHost());
    }
  }

  @override
  void dispose() {
    _hostController.dispose();
    _tokenController.dispose();
    _desktopLogScrollController.dispose();
    final server = _server;
    _server = null;
    if (server != null) {
      unawaited(server.stop().whenComplete(server.dispose));
    }
    super.dispose();
  }

  void _showBanner(String message, {_BannerTone tone = _BannerTone.info}) {
    if (!mounted) return;
    setState(() {
      _bannerMessage = message;
      _bannerTone = tone;
    });
  }

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    _showBanner('已复制$label', tone: _BannerTone.success);
  }

  // =========================================================================
  // Windows 桌面端：按需启停局域网同步服务
  // =========================================================================

  Future<void> _startDesktopServer() async {
    if (!_isDesktop || _startingServer) return;
    setState(() {
      _startingServer = true;
      _serverError = null;
    });

    try {
      final server = _server ?? SyncServer(storage: widget.storage);
      _server = server;
      final info = await server.start();
      if (!mounted) {
        await server.stop();
        return;
      }
      final defaultHost = info.addresses.isNotEmpty
          ? info.addresses.first.address
          : InternetAddress.loopbackIPv4.address;
      setState(() {
        _serverInfo = info;
        _selectedHost = defaultHost;
        _startingServer = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _serverError = '$e';
        _startingServer = false;
      });
      _showBanner('启动同步服务失败：$e', tone: _BannerTone.error);
    }
  }

  Future<void> _stopDesktopServer() async {
    if (!_isDesktop) return;
    final server = _server;
    if (server == null) return;
    await server.stop();
    if (!mounted) return;
    setState(() {
      _serverInfo = null;
      _selectedHost = null;
    });
    _showBanner('同步服务已停止，端口已释放', tone: _BannerTone.info);
  }

  Future<void> _restartDesktopServer() async {
    if (!_isDesktop) return;
    await _stopDesktopServer();
    if (!mounted) return;
    await _startDesktopServer();
  }

  String _escapePowerShellSingleQuoted(String value) =>
      value.replaceAll("'", "''");

  String _buildWindowsFirewallCommand(String exePath) {
    final escapedExe = _escapePowerShellSingleQuoted(exePath);
    final innerScript =
        'netsh advfirewall firewall delete rule name="Utae LAN Sync" | Out-Null; '
        'netsh advfirewall firewall add rule name="Utae LAN Sync" dir=in action=allow '
        'program="$escapedExe" enable=yes profile=private '
        'description="Allow Utae desktop to serve on-demand LAN sync for Android"';
    final escapedInner = _escapePowerShellSingleQuoted(innerScript);
    return "Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait "
        "-ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-Command','$escapedInner')";
  }

  Future<void> _copyFirewallCommand() async {
    if (!_isDesktop) return;
    if (!Platform.isWindows) {
      _showBanner('防火墙放行命令仅适用于 Windows 桌面端', tone: _BannerTone.info);
      return;
    }
    final cmd = _buildWindowsFirewallCommand(Platform.resolvedExecutable);
    await _copyText(cmd, 'Windows 防火墙放行命令');
  }

  Future<void> _allowWindowsFirewall() async {
    if (!_isDesktop || _firewallBusy) return;
    if (!Platform.isWindows) {
      _showBanner(
        '一键放行仅支持 Windows 系统，请在本机防火墙手动放行局域网入站连接',
        tone: _BannerTone.info,
      );
      return;
    }

    setState(() => _firewallBusy = true);
    try {
      final exePath = Platform.resolvedExecutable;
      final scriptPath = p.join(p.dirname(exePath), 'allow_firewall.bat');
      final hasScript = await File(scriptPath).exists();
      final String psCommand;

      if (hasScript) {
        final escapedScript = _escapePowerShellSingleQuoted(scriptPath);
        final escapedExe = _escapePowerShellSingleQuoted(exePath);
        psCommand = r'$q = [char]34; '
            "\$p = Start-Process -FilePath '$escapedScript' "
            "-ArgumentList (\$q + '$escapedExe' + \$q + ' /quiet') "
            '-Verb RunAs -Wait -PassThru; '
            r'exit $p.ExitCode';
      } else {
        final escapedExe = _escapePowerShellSingleQuoted(exePath);
        final innerScript =
            'netsh advfirewall firewall delete rule name="Utae LAN Sync" | Out-Null; '
            'netsh advfirewall firewall add rule name="Utae LAN Sync" dir=in action=allow '
            'program="$escapedExe" enable=yes profile=private '
            'description="Allow Utae desktop to serve on-demand LAN sync for Android"; '
            r'exit $LASTEXITCODE';
        final escapedInner = _escapePowerShellSingleQuoted(innerScript);
        psCommand = r"$p = Start-Process -FilePath 'powershell.exe' "
            "-ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-Command','$escapedInner') "
            '-Verb RunAs -Wait -PassThru -WindowStyle Hidden; '
            r'exit $p.ExitCode';
      }

      final process = await Process.start(
        'powershell',
        ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psCommand],
      );
      final stderrFuture = process.stderr
          .transform(systemEncoding.decoder)
          .join();
      final stdoutDrain = process.stdout.drain<void>();
      final exitCode = await process.exitCode;
      final stderrText = (await stderrFuture).trim();
      await stdoutDrain;
      if (!mounted) return;

      if (exitCode == 0) {
        _showBanner(
          '已添加 Windows 防火墙入站放行规则（Utae LAN Sync，专用网络）',
          tone: _BannerTone.success,
        );
      } else {
        final lowerErr = stderrText.toLowerCase();
        final userCanceled = lowerErr.contains('canceled by the user') ||
            lowerErr.contains('cancelled by the user') ||
            lowerErr.contains('1223') ||
            stderrText.contains('操作已被用户取消') ||
            stderrText.contains('已被用户取消');
        if (userCanceled) {
          _showBanner(
            '已取消管理员授权，未修改防火墙规则；也可点击「复制放行命令」手动执行',
            tone: _BannerTone.info,
          );
        } else {
          _showBanner(
            '添加 Windows 防火墙规则失败（退出码 $exitCode），可点击「复制放行命令」在管理员 PowerShell 中手动执行',
            tone: _BannerTone.error,
          );
        }
      }
    } catch (e) {
      if (!mounted) return;
      final errStr = '$e';
      final lowerErr = errStr.toLowerCase();
      if (lowerErr.contains('canceled') ||
          lowerErr.contains('cancelled') ||
          lowerErr.contains('1223')) {
        _showBanner(
          '已取消管理员授权，未修改防火墙规则',
          tone: _BannerTone.info,
        );
      } else {
        _showBanner(
          '触发防火墙放行失败：$e，可点击「复制放行命令」手动执行',
          tone: _BannerTone.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _firewallBusy = false);
      }
    }
  }

  // =========================================================================
  // Android 移动端：连接电脑同步客户端
  // =========================================================================

  Future<void> _loadLastSyncHost() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefLastSyncHost);
      if (!mounted) return;
      if (saved != null && saved.trim().isNotEmpty) {
        _hostController.text = saved.trim();
      }
    } catch (_) {
      // 忽略偏好读取异常
    }
  }

  Future<void> _saveLastSyncHost(String hostPort) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefLastSyncHost, hostPort);
    } catch (_) {
      // 忽略偏好写入异常
    }
  }

  void _onHostInputChanged(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.toLowerCase().startsWith('utae://')) return;
    try {
      final parsed = SyncEndpoint.parse(trimmed);
      final normalizedHost = '${parsed.host}:${parsed.port}';
      _hostController.value = TextEditingValue(
        text: normalizedHost,
        selection: TextSelection.collapsed(offset: normalizedHost.length),
      );
      _tokenController.text = parsed.token;
      _showBanner('已自动识别同步地址与 6 位配对码', tone: _BannerTone.success);
    } catch (_) {
      // 用户可能尚未粘贴完整，静默等待继续输入
    }
  }

  SyncEndpoint? _parseEndpointOrNotify() {
    try {
      return SyncEndpoint.parse(
        _hostController.text,
        fallbackToken: _tokenController.text,
      );
    } catch (e) {
      _showBanner('请检查输入：$e', tone: _BannerTone.error);
      return null;
    }
  }

  Future<void> _pingDesktop() async {
    if (_pinging || _syncing) return;
    final endpoint = _parseEndpointOrNotify();
    if (endpoint == null) return;

    setState(() {
      _pinging = true;
      _bannerMessage = null;
    });
    unawaited(_saveLastSyncHost('${endpoint.host}:${endpoint.port}'));

    try {
      final res = await _syncClient.ping(endpoint);
      if (!mounted) return;
      if (res.ok) {
        _showBanner(
          '连接成功！电脑端当前曲库共 ${res.songCount} 首歌曲',
          tone: _BannerTone.success,
        );
      } else {
        _showBanner('电脑端响应异常，请确认电脑同步弹窗已打开', tone: _BannerTone.error);
      }
    } catch (e) {
      if (!mounted) return;
      _showBanner('连接失败：$e', tone: _BannerTone.error);
    } finally {
      if (mounted) {
        setState(() => _pinging = false);
      }
    }
  }

  Future<void> _runMobileSync() async {
    if (_syncing || _pinging) return;
    final endpoint = _parseEndpointOrNotify();
    if (endpoint == null) return;

    setState(() {
      _syncing = true;
      _lastSyncResult = null;
      _syncProgress = const SyncProgress(
        phase: 'manifest',
        completedSongs: 0,
        totalSongs: 0,
        message: '正在连接电脑端获取曲库清单…',
      );
      _bannerMessage = null;
    });
    unawaited(_saveLastSyncHost('${endpoint.host}:${endpoint.port}'));

    try {
      final result = await _syncClient.syncAll(
        endpoint: endpoint,
        storage: widget.storage,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _syncProgress = progress);
        },
      );
      if (!mounted) return;
      if (result.downloadedSongs > 0 || result.notesUpdatedFromServer > 0) {
        _changed = true;
      }
      setState(() {
        _lastSyncResult = result;
        _syncing = false;
      });
      if (result.hasErrors) {
        _showBanner(
          '同步完成，但有 ${result.errors.length} 项提示，请查看下方详情',
          tone: _BannerTone.info,
        );
      } else {
        _showBanner(
          '同步完成：新增 ${result.downloadedSongs} 首歌曲，更新 ${result.notesUpdatedFromServer} 份笔记',
          tone: _BannerTone.success,
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _syncing = false);
      _showBanner('同步失败：$e', tone: _BannerTone.error);
    }
  }

  // =========================================================================
  // 双端通用：离线笔记备份（JSON 导出与时间戳智能合并导入）
  // =========================================================================

  Future<void> _exportNotesBackup() async {
    if (_backupBusy) return;
    setState(() => _backupBusy = true);
    try {
      String? targetPath;
      if (_isDesktop) {
        final selected = await FilePicker.platform.saveFile(
          dialogTitle: '导出笔记备份（utae_notes_backup.json）',
          fileName: 'utae_notes_backup.json',
          type: FileType.custom,
          allowedExtensions: const ['json'],
        );
        if (selected == null || selected.trim().isEmpty) return;
        targetPath = selected.trim();
        if (!targetPath.toLowerCase().endsWith('.json')) {
          targetPath = '$targetPath.json';
        }
      } else {
        String? dirPath;
        try {
          dirPath = await FilePicker.platform.getDirectoryPath(
            dialogTitle: '选择笔记备份保存目录',
          );
        } catch (_) {
          dirPath = null;
        }
        if (dirPath != null && dirPath.trim().isNotEmpty) {
          targetPath = p.join(dirPath.trim(), 'utae_notes_backup.json');
        } else {
          final fallbackRoot = widget.storage.dataDir;
          if (fallbackRoot == null || fallbackRoot.isEmpty) {
            _showBanner('未选择导出目录，已取消导出', tone: _BannerTone.info);
            return;
          }
          targetPath =
              p.join(fallbackRoot, 'user_data', 'utae_notes_backup.json');
        }
      }

      final notes = await widget.storage.loadAllUserNotes();
      final exportedFile = await widget.storage.exportNotesBackup(targetPath);
      if (!mounted) return;
      _showBanner(
        '已导出 ${notes.length} 首歌曲笔记备份至：${exportedFile.path}',
        tone: _BannerTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      _showBanner('导出笔记备份失败：$e', tone: _BannerTone.error);
    } finally {
      if (mounted) {
        setState(() => _backupBusy = false);
      }
    }
  }

  Future<void> _importNotesBackup() async {
    if (_backupBusy) return;
    setState(() => _backupBusy = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        dialogTitle: '选择 utae_notes_backup.json 笔记备份',
        type: _isDesktop ? FileType.custom : FileType.any,
        allowedExtensions: _isDesktop ? const ['json'] : null,
      );
      if (result == null || result.files.isEmpty) return;
      final pickedPath = result.files.single.path;
      if (pickedPath == null || pickedPath.trim().isEmpty) {
        _showBanner('无法读取所选备份文件的本地路径', tone: _BannerTone.error);
        return;
      }

      final summary = await widget.storage.importNotesBackup(pickedPath);
      if (!mounted) return;
      if (summary.updatedCount > 0) {
        _changed = true;
      }
      _showBanner(
        '已按时间戳智能合并：更新 ${summary.updatedCount} 首，保留本地较新 ${summary.skippedCount} 首',
        tone: _BannerTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      _showBanner('导入笔记备份失败：$e', tone: _BannerTone.error);
    } finally {
      if (mounted) {
        setState(() => _backupBusy = false);
      }
    }
  }

  // =========================================================================
  // UI 渲染
  // =========================================================================

  @override
  Widget build(BuildContext context) {
    final palette = UtaePalette.of(context);
    final isDesktop = _isDesktop;

    return Dialog(
      backgroundColor: palette.surfaceCard,
      surfaceTintColor: Colors.transparent,
      insetPadding: isDesktop
          ? const EdgeInsets.symmetric(horizontal: 28, vertical: 24)
          : const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: palette.borderSubtle),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: isDesktop ? 680 : 480,
          maxHeight: 740,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildHeader(palette),
            Divider(height: 1, color: palette.borderSubtle),
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.all(isDesktop ? 20 : 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_bannerMessage case final bannerMessage?) ...[
                      _buildStatusBanner(palette, bannerMessage),
                      const SizedBox(height: 12),
                    ],
                    if (isDesktop)
                      _buildDesktopLanSection(palette)
                    else
                      _buildMobileLanSection(palette),
                    const SizedBox(height: 14),
                    _buildOfflineBackupSection(palette),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(UtaePalette palette) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 10, 14),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: palette.accentSoft,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: palette.accentBorder),
            ),
            child: Icon(
              Icons.sync_rounded,
              size: 19,
              color: palette.accent,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '同步与备份',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                Text(
                  _isDesktop
                      ? '电脑端按需局域网同步与离线笔记备份'
                      : '局域网同步歌曲与个人学习笔记备份',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: palette.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '关闭',
            color: palette.textSecondary,
            onPressed: () => Navigator.of(context).maybePop(_changed),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBanner(UtaePalette palette, String message) {
    final Color bg;
    final Color fg;
    final IconData icon;
    switch (_bannerTone) {
      case _BannerTone.success:
        bg = palette.successBg;
        fg = palette.successFg;
        icon = Icons.check_circle_outline_rounded;
      case _BannerTone.error:
        bg = palette.dangerBg;
        fg = palette.dangerFg;
        icon = Icons.error_outline_rounded;
      case _BannerTone.info:
        bg = palette.infoBg;
        fg = palette.infoFg;
        icon = Icons.info_outline_rounded;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: fg),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12.5,
                color: fg,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          InkWell(
            onTap: () => setState(() => _bannerMessage = null),
            borderRadius: BorderRadius.circular(999),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(Icons.close_rounded, size: 15, color: fg),
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // Windows 桌面端区块 A：局域网扫码双向同步
  // -------------------------------------------------------------------------

  Widget _buildDesktopLanSection(UtaePalette palette) {
    final info = _serverInfo;
    final server = _server;
    final serverError = _serverError;

    final selectedHost = _selectedHost ??
        (info != null && info.addresses.isNotEmpty
            ? info.addresses.first.address
            : InternetAddress.loopbackIPv4.address);
    final currentUri = info?.uriForHost(selectedHost);

    return _sectionCard(
      palette: palette,
      title: '局域网扫码双向同步',
      subtitle: '按需监听局域网端口，关闭本弹窗即刻停服释放端口',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _buildDesktopStatusBadge(palette, info, serverError),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (info != null) ...[
                    OutlinedButton.icon(
                      onPressed: _startingServer ? null : _restartDesktopServer,
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      label: const Text('重启'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _startingServer ? null : _stopDesktopServer,
                      icon: const Icon(Icons.stop_circle_outlined, size: 16),
                      label: const Text('停止'),
                    ),
                  ] else
                    FilledButton.tonalIcon(
                      onPressed: _startingServer ? null : _startDesktopServer,
                      icon: const Icon(Icons.play_arrow_rounded, size: 17),
                      label: Text(_startingServer ? '启动中…' : '启动服务'),
                    ),
                ],
              ),
            ],
          ),
          if (info != null && currentUri != null) ...[
            if (info.addresses.length > 1) ...[
              const SizedBox(height: 12),
              _buildInterfaceSelector(palette, info, selectedHost),
            ],
            const SizedBox(height: 14),
            LayoutBuilder(
              builder: (context, constraints) {
                final qrCard = Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: palette.borderSubtle),
                  ),
                  child: QrImageView(
                    data: currentUri,
                    version: QrVersions.auto,
                    size: 176,
                    backgroundColor: Colors.white,
                  ),
                );

                final details = _buildDesktopPairDetails(
                  palette: palette,
                  hostPort: '$selectedHost:${info.port}',
                  token: info.token,
                  fullUri: currentUri,
                );

                if (constraints.maxWidth >= 500) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      qrCard,
                      const SizedBox(width: 16),
                      Expanded(child: details),
                    ],
                  );
                }

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(child: qrCard),
                    const SizedBox(height: 14),
                    details,
                  ],
                );
              },
            ),
          ] else if (!_startingServer && serverError == null) ...[
            const SizedBox(height: 12),
            Text(
              '点击上方「启动服务」即可生成局域网同步二维码与一次性 6 位配对码。',
              style: TextStyle(fontSize: 12.5, color: palette.textSecondary),
            ),
          ],
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            decoration: BoxDecoration(
              color: palette.infoBg,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.wifi_rounded, size: 16, color: palette.infoFg),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '请确保电脑与手机连接同一 Wi-Fi；若手机无法连接，请检查 Windows 防火墙放行或临时关闭代理软件的局域网拦截。',
                        style: TextStyle(
                          fontSize: 12,
                          color: palette.infoFg,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: palette.infoFg,
                        side: BorderSide(
                          color: palette.infoFg.withValues(alpha: 0.35),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      onPressed: _firewallBusy ? null : _allowWindowsFirewall,
                      icon: _firewallBusy
                          ? SizedBox(
                              width: 13,
                              height: 13,
                              child: RepaintBoundary(
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: palette.infoFg,
                                ),
                              ),
                            )
                          : const Icon(Icons.shield_outlined, size: 15),
                      label: Text(_firewallBusy ? '正在放行…' : '一键放行防火墙'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: palette.infoFg,
                        side: BorderSide(
                          color: palette.infoFg.withValues(alpha: 0.35),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      onPressed: _copyFirewallCommand,
                      icon: const Icon(Icons.copy_rounded, size: 14),
                      label: const Text('复制放行命令'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (server != null) ...[
            const SizedBox(height: 10),
            Theme(
              data: Theme.of(context)
                  .copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(top: 6),
                dense: true,
                title: Text(
                  '实时同步日志',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: palette.textPrimary,
                  ),
                ),
                children: [
                  ValueListenableBuilder<List<String>>(
                    valueListenable: server.logs,
                    builder: (context, entries, _) {
                      return RepaintBoundary(
                        child: Container(
                          width: double.infinity,
                          height: 150,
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
                                  controller: _desktopLogScrollController,
                                  thumbVisibility: true,
                                  child: ListView.builder(
                                    controller: _desktopLogScrollController,
                                    padding: const EdgeInsets.all(10),
                                    physics: const ClampingScrollPhysics(),
                                    itemCount:
                                        entries.isEmpty ? 1 : entries.length,
                                    itemBuilder: (context, index) {
                                      if (entries.isEmpty) {
                                        return Text(
                                          '等待手机端连接…',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: palette.textMuted,
                                          ),
                                        );
                                      }
                                      return Text(
                                        entries[index],
                                        softWrap: true,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontFamily: 'Consolas',
                                          fontFamilyFallback: const [
                                            'monospace',
                                          ],
                                          color: palette.textSecondary,
                                          height: 1.45,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDesktopStatusBadge(
    UtaePalette palette,
    SyncServerInfo? info,
    String? serverError,
  ) {
    if (_startingServer) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: palette.infoBg,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 12,
              height: 12,
              child: RepaintBoundary(
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: palette.infoFg,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '正在启动同步服务…',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: palette.infoFg,
              ),
            ),
          ],
        ),
      );
    }

    if (info != null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: palette.successBg,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.circle, size: 8, color: palette.successFg),
            const SizedBox(width: 6),
            Text(
              '同步服务运行中 · 端口 ${info.port}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: palette.successFg,
              ),
            ),
          ],
        ),
      );
    }

    if (serverError != null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: palette.dangerBg,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          '服务启动失败',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: palette.dangerFg,
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: palette.borderSubtle),
      ),
      child: Text(
        '同步服务已停止',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: palette.textSecondary,
        ),
      ),
    );
  }

  Widget _buildInterfaceSelector(
    UtaePalette palette,
    SyncServerInfo info,
    String selectedHost,
  ) {
    final validValue = info.addresses.any((c) => c.address == selectedHost)
        ? selectedHost
        : info.addresses.first.address;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      decoration: BoxDecoration(
        color: palette.surfaceSubtle,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.borderSubtle),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: validValue,
          isExpanded: true,
          dropdownColor: palette.surfaceCard,
          style: TextStyle(fontSize: 12.5, color: palette.textPrimary),
          items: info.addresses.map((candidate) {
            final tag = candidate.isVirtual ? '虚拟网卡' : '物理局域网';
            return DropdownMenuItem<String>(
              value: candidate.address,
              child: Text(
                '${candidate.address}（${candidate.interfaceName} · $tag）',
                overflow: TextOverflow.ellipsis,
              ),
            );
          }).toList(),
          onChanged: (next) {
            if (next != null) {
              setState(() => _selectedHost = next);
            }
          },
        ),
      ),
    );
  }

  Widget _buildDesktopPairDetails({
    required UtaePalette palette,
    required String hostPort,
    required String token,
    required String fullUri,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '局域网地址',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: palette.textSecondary,
          ),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: palette.surfaceSubtle,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: palette.borderSubtle),
          ),
          child: Row(
            children: [
              Expanded(
                child: SelectableText(
                  hostPort,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w600,
                    color: palette.textPrimary,
                  ),
                ),
              ),
              IconButton(
                tooltip: '复制地址',
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                color: palette.accent,
                onPressed: () => _copyText(hostPort, '局域网地址'),
                icon: const Icon(Icons.copy_rounded),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Text(
          '6 位一次性配对码',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: palette.textSecondary,
          ),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: palette.accentSoft,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: palette.accentBorder.withValues(alpha: 0.7),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: SelectableText(
                  token,
                  style: TextStyle(
                    fontSize: 22,
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w800,
                    letterSpacing: 4,
                    color: palette.accent,
                  ),
                ),
              ),
              IconButton(
                tooltip: '复制配对码',
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                color: palette.accent,
                onPressed: () => _copyText(token, '6 位配对码'),
                icon: const Icon(Icons.copy_rounded),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: () => _copyText(fullUri, '完整同步链接'),
          icon: const Icon(Icons.link_rounded, size: 16),
          label: const Text('一键复制完整同步链接'),
        ),
      ],
    );
  }

  // -------------------------------------------------------------------------
  // Android 移动端区块 A：连接电脑局域网同步
  // -------------------------------------------------------------------------

  Widget _buildMobileLanSection(UtaePalette palette) {
    final progress = _syncProgress;
    final lastResult = _lastSyncResult;

    return _sectionCard(
      palette: palette,
      title: '连接电脑局域网同步',
      subtitle: '同一 Wi-Fi 下增量拉取新歌，并双向合并个人学习笔记',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _hostController,
            enabled: !_syncing,
            onChanged: _onHostInputChanged,
            style: TextStyle(fontSize: 13.5, color: palette.textPrimary),
            decoration: InputDecoration(
              labelText: '电脑同步地址或完整链接',
              hintText: '192.168.x.x:端口 或粘贴 utae://sync?...',
              hintStyle: TextStyle(fontSize: 12, color: palette.textMuted),
              isDense: true,
              filled: true,
              fillColor: palette.surfaceSubtle,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: palette.borderSubtle),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: palette.borderSubtle),
              ),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _tokenController,
            enabled: !_syncing,
            keyboardType: TextInputType.number,
            style: TextStyle(
              fontSize: 14,
              fontFamily: 'monospace',
              color: palette.textPrimary,
            ),
            decoration: InputDecoration(
              labelText: '6 位配对码',
              hintText: '若上方已填完整 utae:// 链接可留空',
              hintStyle: TextStyle(fontSize: 12, color: palette.textMuted),
              isDense: true,
              filled: true,
              fillColor: palette.surfaceSubtle,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: palette.borderSubtle),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: palette.borderSubtle),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  textStyle: const TextStyle(fontSize: 12.5),
                ),
                onPressed: (_pinging || _syncing) ? null : _pingDesktop,
                icon: _pinging
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: RepaintBoundary(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : const Icon(Icons.network_check_rounded, size: 16),
                label: Text(_pinging ? '探测中…' : '测试连接（Ping）'),
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  textStyle: const TextStyle(fontSize: 12.5),
                ),
                onPressed: (_pinging || _syncing) ? null : _runMobileSync,
                icon: _syncing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: RepaintBoundary(
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        ),
                      )
                    : const Icon(Icons.sync_rounded, size: 16),
                label: Text(
                  _syncing ? '正在同步…' : '开始同步（增量拉歌 + 合并笔记）',
                ),
              ),
            ],
          ),
          if (_syncing && progress != null) ...[
            const SizedBox(height: 12),
            RepaintBoundary(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: (progress.phase == 'downloading' &&
                          progress.totalSongs > 0)
                      ? (progress.completedSongs / progress.totalSongs)
                          .clamp(0.0, 1.0)
                      : null,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              progress.message,
              style: TextStyle(fontSize: 12, color: palette.textSecondary),
            ),
          ],
          if (lastResult != null) ...[
            const SizedBox(height: 12),
            _buildSyncResultCard(palette, lastResult),
          ],
        ],
      ),
    );
  }

  Widget _buildSyncResultCard(UtaePalette palette, SyncRunResult result) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: result.hasErrors ? palette.warningBg : palette.successBg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            result.hasErrors ? '同步完成（含部分异常）' : '同步完成',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: result.hasErrors ? palette.warningFg : palette.successFg,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '新增歌曲：${result.downloadedSongs} 首 · 跳过已有：${result.skippedExistingSongs} 首\n'
            '上传至电脑笔记：${result.notesUploadedToServer} 份 · 从电脑更新笔记：${result.notesUpdatedFromServer} 份',
            style: TextStyle(
              fontSize: 12,
              height: 1.45,
              color: result.hasErrors ? palette.warningFg : palette.successFg,
            ),
          ),
          if (result.hasErrors) ...[
            const SizedBox(height: 6),
            Text(
              result.errors.join('\n'),
              style: TextStyle(fontSize: 11.5, color: palette.dangerFg),
            ),
          ],
        ],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // 双端共用区块 B：离线笔记备份
  // -------------------------------------------------------------------------

  Widget _buildOfflineBackupSection(UtaePalette palette) {
    return _sectionCard(
      palette: palette,
      title: '离线笔记备份',
      subtitle: '无 Wi-Fi 或隔离网络时，可通过 JSON 导出备份并按时间戳智能合并',
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: _backupBusy ? null : _exportNotesBackup,
            icon: const Icon(Icons.upload_file_rounded, size: 17),
            label: Text(
              _isDesktop
                  ? '导出笔记备份（utae_notes_backup.json）'
                  : '导出笔记备份',
            ),
          ),
          FilledButton.tonalIcon(
            onPressed: _backupBusy ? null : _importNotesBackup,
            icon: const Icon(Icons.download_for_offline_rounded, size: 17),
            label: const Text('导入并合并笔记备份'),
          ),
        ],
      ),
    );
  }

  Widget _sectionCard({
    required UtaePalette palette,
    required String title,
    required String subtitle,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.canvasBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 11.5,
              color: palette.textSecondary,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}
