/// 桌面端引擎桥接与 CLI 响应数据模型（`--probe` / `--check-config` / `--clean-models` / `--search-lyrics` / JSONL 进度流）。

Map<String, dynamic> _asMap(Object? raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) {
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }
  return <String, dynamic>{};
}

List<String> _asStringList(Object? raw) {
  if (raw is! List) return const [];
  return raw.map((e) => e.toString()).toList();
}

int _asInt(Object? raw, [int fallback = 0]) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  return fallback;
}

double _asDouble(Object? raw, [double fallback = 0.0]) {
  if (raw is double) return raw;
  if (raw is num) return raw.toDouble();
  return fallback;
}

bool _asBool(Object? raw, [bool fallback = false]) {
  if (raw is bool) return raw;
  return fallback;
}

enum EngineEnvironmentSource {
  manual,
  dataDirRuntime,
  bundled,
  devParent,
  systemPath,
  missing,
}

class EngineEnvironmentStatus {
  final bool isReady;
  final EngineEnvironmentSource source;
  final String? pythonExecutable;
  final String? engineDir;
  final String? mainScriptPath;
  final bool usesUv;
  final String guidanceMessage;

  const EngineEnvironmentStatus({
    required this.isReady,
    required this.source,
    this.pythonExecutable,
    this.engineDir,
    this.mainScriptPath,
    this.usesUv = false,
    this.guidanceMessage = '',
  });

  String get sourceLabel {
    switch (source) {
      case EngineEnvironmentSource.manual:
        return '手动指定';
      case EngineEnvironmentSource.dataDirRuntime:
        return '数据目录独立环境';
      case EngineEnvironmentSource.bundled:
        return '内置环境';
      case EngineEnvironmentSource.devParent:
        return '自动识别';
      case EngineEnvironmentSource.systemPath:
        return usesUv ? '系统环境 (uv)' : '系统环境';
      case EngineEnvironmentSource.missing:
        return '尚未安装';
    }
  }
}

class EngineExecutionException implements Exception {
  final String message;
  final int? exitCode;
  final String stderrTail;

  const EngineExecutionException(
    this.message, {
    this.exitCode,
    this.stderrTail = '',
  });

  @override
  String toString() {
    final codePart = exitCode != null ? ' (exit=$exitCode)' : '';
    if (stderrTail.trim().isEmpty) {
      return '$message$codePart';
    }
    return '$message$codePart\n$stderrTail';
  }
}

class EngineProgressEvent {
  final String jobId;
  final String stage;
  final double progress;
  final String message;
  final String? songId;
  final String? error;
  final bool? notesMayBeStale;
  final bool? lyricsDurationMismatch;
  final int? lyricsSpanMs;
  final int? audioDurationMs;

  const EngineProgressEvent({
    required this.jobId,
    required this.stage,
    required this.progress,
    required this.message,
    this.songId,
    this.error,
    this.notesMayBeStale,
    this.lyricsDurationMismatch,
    this.lyricsSpanMs,
    this.audioDurationMs,
  });

  bool get isFailed => stage == 'failed';
  bool get isCompleted => stage == 'completed';
  bool get isLyricsMissing => stage == 'lyrics_missing';

  factory EngineProgressEvent.fromJson(Map<String, dynamic> json) {
    return EngineProgressEvent(
      jobId: (json['job_id'] ?? '').toString(),
      stage: (json['stage'] ?? '').toString(),
      progress: _asDouble(json['progress']),
      message: (json['message'] ?? '').toString(),
      songId: json['song_id']?.toString(),
      error: json['error']?.toString(),
      notesMayBeStale:
          json['notes_may_be_stale'] is bool ? json['notes_may_be_stale'] as bool : null,
      lyricsDurationMismatch: json['lyrics_duration_mismatch'] is bool
          ? json['lyrics_duration_mismatch'] as bool
          : null,
      lyricsSpanMs: json['lyrics_span_ms'] is num
          ? (json['lyrics_span_ms'] as num).toInt()
          : null,
      audioDurationMs: json['audio_duration_ms'] is num
          ? (json['audio_duration_ms'] as num).toInt()
          : null,
    );
  }
}

class NvidiaGpuInfo {
  final bool detected;
  final String name;
  final int vramMb;
  final bool cudaAvailable;

  const NvidiaGpuInfo({
    required this.detected,
    required this.name,
    required this.vramMb,
    required this.cudaAvailable,
  });

  factory NvidiaGpuInfo.fromJson(Map<String, dynamic> json) {
    return NvidiaGpuInfo(
      detected: _asBool(json['detected']),
      name: (json['name'] ?? '').toString(),
      vramMb: _asInt(json['vram_mb']),
      cudaAvailable: _asBool(json['cuda_available']),
    );
  }
}

class DirectMlInfo {
  final bool supportedOs;
  final bool ortDirectmlInstalled;
  final List<String> onnxProviders;
  final bool separatorModelPresent;
  final String modelContract;

  const DirectMlInfo({
    required this.supportedOs,
    required this.ortDirectmlInstalled,
    required this.onnxProviders,
    required this.separatorModelPresent,
    required this.modelContract,
  });

  factory DirectMlInfo.fromJson(Map<String, dynamic> json) {
    return DirectMlInfo(
      supportedOs: _asBool(json['supported_os']),
      ortDirectmlInstalled: _asBool(json['ort_directml_installed']),
      onnxProviders: _asStringList(json['onnx_providers']),
      separatorModelPresent: _asBool(json['separator_model_present']),
      modelContract: (json['model_contract'] ?? '').toString(),
    );
  }
}

class LocalLlmServiceInfo {
  final bool running;
  final String serviceType;
  final String baseUrl;
  final List<String> models;

  const LocalLlmServiceInfo({
    required this.running,
    required this.serviceType,
    required this.baseUrl,
    required this.models,
  });

  factory LocalLlmServiceInfo.fromJson(Map<String, dynamic> json) {
    return LocalLlmServiceInfo(
      running: _asBool(json['running']),
      serviceType: (json['service_type'] ?? '').toString(),
      baseUrl: (json['base_url'] ?? '').toString(),
      models: _asStringList(json['models']),
    );
  }
}

class FfmpegInfo {
  final bool available;
  final String path;

  const FfmpegInfo({
    required this.available,
    required this.path,
  });

  factory FfmpegInfo.fromJson(Map<String, dynamic> json) {
    return FfmpegInfo(
      available: _asBool(json['available']),
      path: (json['path'] ?? '').toString(),
    );
  }
}

class HardwareInfo {
  final String platform;
  final String pythonVersion;
  final int cpuCores;
  final int ramTotalMb;
  final int ramAvailableMb;
  final String dataDir;
  final String modelsDir;
  final int diskFreeMb;
  final double diskFreeGb;
  final NvidiaGpuInfo nvidiaGpu;
  final DirectMlInfo directml;
  final LocalLlmServiceInfo localLlmService;
  final Map<String, bool> installedExtras;
  final FfmpegInfo ffmpeg;

  const HardwareInfo({
    required this.platform,
    required this.pythonVersion,
    required this.cpuCores,
    required this.ramTotalMb,
    required this.ramAvailableMb,
    required this.dataDir,
    required this.modelsDir,
    required this.diskFreeMb,
    required this.diskFreeGb,
    required this.nvidiaGpu,
    required this.directml,
    required this.localLlmService,
    required this.installedExtras,
    required this.ffmpeg,
  });

  factory HardwareInfo.fromJson(Map<String, dynamic> json) {
    final extrasRaw = _asMap(json['installed_extras']);
    final extras = <String, bool>{
      for (final entry in extrasRaw.entries) entry.key: _asBool(entry.value),
    };
    return HardwareInfo(
      platform: (json['platform'] ?? '').toString(),
      pythonVersion: (json['python_version'] ?? '').toString(),
      cpuCores: _asInt(json['cpu_cores'], 1),
      ramTotalMb: _asInt(json['ram_total_mb']),
      ramAvailableMb: _asInt(json['ram_available_mb']),
      dataDir: (json['data_dir'] ?? '').toString(),
      modelsDir: (json['models_dir'] ?? '').toString(),
      diskFreeMb: _asInt(json['disk_free_mb']),
      diskFreeGb: _asDouble(json['disk_free_gb']),
      nvidiaGpu: NvidiaGpuInfo.fromJson(_asMap(json['nvidia_gpu'])),
      directml: DirectMlInfo.fromJson(_asMap(json['directml'])),
      localLlmService:
          LocalLlmServiceInfo.fromJson(_asMap(json['local_llm_service'])),
      installedExtras: extras,
      ffmpeg: FfmpegInfo.fromJson(_asMap(json['ffmpeg'])),
    );
  }
}

class PresetRecommendation {
  final String id;
  final String name;
  final String audioProfile;
  final String analysisProfile;
  final String ttsProvider;
  final bool available;
  final String unavailableReason;
  final int estimatedDownloadMb;
  final String estimatedTimeDesc;
  final List<String> capabilities;
  final List<String> limitations;
  final List<String> requiredApiKeys;
  final bool recommended;

  const PresetRecommendation({
    required this.id,
    required this.name,
    required this.audioProfile,
    required this.analysisProfile,
    required this.ttsProvider,
    required this.available,
    required this.unavailableReason,
    required this.estimatedDownloadMb,
    required this.estimatedTimeDesc,
    required this.capabilities,
    required this.limitations,
    required this.requiredApiKeys,
    required this.recommended,
  });

  factory PresetRecommendation.fromJson(Map<String, dynamic> json) {
    return PresetRecommendation(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      audioProfile: (json['audio_profile'] ?? '').toString(),
      analysisProfile: (json['analysis_profile'] ?? '').toString(),
      ttsProvider: (json['tts_provider'] ?? '').toString(),
      available: _asBool(json['available']),
      unavailableReason: (json['unavailable_reason'] ?? '').toString(),
      estimatedDownloadMb: _asInt(json['estimated_download_mb']),
      estimatedTimeDesc: (json['estimated_time_desc'] ?? '').toString(),
      capabilities: _asStringList(json['capabilities']),
      limitations: _asStringList(json['limitations']),
      requiredApiKeys: _asStringList(json['required_api_keys']),
      recommended: _asBool(json['recommended']),
    );
  }
}

class ProbeReport {
  final HardwareInfo hardware;
  final String recommendedPresetId;
  final List<PresetRecommendation> presets;

  const ProbeReport({
    required this.hardware,
    required this.recommendedPresetId,
    required this.presets,
  });

  PresetRecommendation? get recommendedPreset {
    for (final p in presets) {
      if (p.id == recommendedPresetId || p.recommended) return p;
    }
    return presets.isNotEmpty ? presets.first : null;
  }

  factory ProbeReport.fromJson(Map<String, dynamic> json) {
    final presetsRaw = json['presets'];
    final presets = <PresetRecommendation>[
      if (presetsRaw is List)
        for (final item in presetsRaw)
          if (item is Map) PresetRecommendation.fromJson(_asMap(item)),
    ];
    return ProbeReport(
      hardware: HardwareInfo.fromJson(_asMap(json['hardware'])),
      recommendedPresetId: (json['recommended_preset_id'] ?? '').toString(),
      presets: presets,
    );
  }
}

class CheckConfigItem {
  final String name;
  final String status; // 'ok' | 'warning' | 'error' | 'skipped'
  final String message;
  final String hint;

  const CheckConfigItem({
    required this.name,
    required this.status,
    required this.message,
    this.hint = '',
  });

  factory CheckConfigItem.fromJson(Map<String, dynamic> json) {
    return CheckConfigItem(
      name: (json['name'] ?? '').toString(),
      status: (json['status'] ?? '').toString(),
      message: (json['message'] ?? '').toString(),
      hint: (json['hint'] ?? '').toString(),
    );
  }
}

class CheckConfigReport {
  final bool ok;
  final Map<String, dynamic> profile;
  final String modelsDir;
  final List<CheckConfigItem> checks;
  final List<String> errors;
  final List<String> warnings;

  const CheckConfigReport({
    required this.ok,
    required this.profile,
    required this.modelsDir,
    required this.checks,
    required this.errors,
    required this.warnings,
  });

  static bool looksLikeReport(Map<String, dynamic> json) {
    return json.containsKey('ok') && json['checks'] is List;
  }

  factory CheckConfigReport.fromJson(Map<String, dynamic> json) {
    final checksRaw = json['checks'];
    final checks = <CheckConfigItem>[
      if (checksRaw is List)
        for (final item in checksRaw)
          if (item is Map) CheckConfigItem.fromJson(_asMap(item)),
    ];
    return CheckConfigReport(
      ok: _asBool(json['ok']),
      profile: _asMap(json['profile']),
      modelsDir: (json['models_dir'] ?? '').toString(),
      checks: checks,
      errors: _asStringList(json['errors']),
      warnings: _asStringList(json['warnings']),
    );
  }
}

class CleanModelsReport {
  final String modelsDir;
  final bool existed;
  final int freedBytes;
  final double freedMb;
  final List<String> removedEntries;

  const CleanModelsReport({
    required this.modelsDir,
    required this.existed,
    required this.freedBytes,
    required this.freedMb,
    required this.removedEntries,
  });

  factory CleanModelsReport.fromJson(Map<String, dynamic> json) {
    return CleanModelsReport(
      modelsDir: (json['models_dir'] ?? '').toString(),
      existed: _asBool(json['existed']),
      freedBytes: _asInt(json['freed_bytes']),
      freedMb: _asDouble(json['freed_mb']),
      removedEntries: _asStringList(json['removed_entries']),
    );
  }
}

class LyricsCandidate {
  final String id;
  final String source;
  final String title;
  final String artist;
  final String album;
  final int? durationMs;
  final int lineCount;
  final bool hasTimestamps;
  final List<String> previewLines;
  final String lrcText;
  final int? neteaseId;
  final double? durationDeltaSec;
  final bool? durationMismatchWarning;

  const LyricsCandidate({
    required this.id,
    required this.source,
    required this.title,
    required this.artist,
    required this.album,
    this.durationMs,
    required this.lineCount,
    required this.hasTimestamps,
    required this.previewLines,
    required this.lrcText,
    this.neteaseId,
    this.durationDeltaSec,
    this.durationMismatchWarning,
  });

  factory LyricsCandidate.fromJson(Map<String, dynamic> json) {
    return LyricsCandidate(
      id: (json['id'] ?? '').toString(),
      source: (json['source'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      artist: (json['artist'] ?? '').toString(),
      album: (json['album'] ?? '').toString(),
      durationMs:
          json['duration_ms'] is num ? (json['duration_ms'] as num).toInt() : null,
      lineCount: _asInt(json['line_count']),
      hasTimestamps: _asBool(json['has_timestamps']),
      previewLines: _asStringList(json['preview_lines']),
      lrcText: (json['lrc_text'] ?? '').toString(),
      neteaseId:
          json['netease_id'] is num ? (json['netease_id'] as num).toInt() : null,
      durationDeltaSec: json['duration_delta_sec'] is num
          ? (json['duration_delta_sec'] as num).toDouble()
          : null,
      durationMismatchWarning: json['duration_mismatch_warning'] is bool
          ? json['duration_mismatch_warning'] as bool
          : null,
    );
  }
}

class LyricsSearchResult {
  final String query;
  final List<LyricsCandidate> candidates;
  final Map<String, String> sourceErrors;

  const LyricsSearchResult({
    required this.query,
    required this.candidates,
    this.sourceErrors = const {},
  });

  factory LyricsSearchResult.fromJson(Map<String, dynamic> json) {
    final candRaw = json['candidates'];
    final candidates = <LyricsCandidate>[
      if (candRaw is List)
        for (final item in candRaw)
          if (item is Map) LyricsCandidate.fromJson(_asMap(item)),
    ];
    final errRaw = _asMap(json['source_errors']);
    final sourceErrors = <String, String>{
      for (final entry in errRaw.entries) entry.key: entry.value.toString(),
    };
    return LyricsSearchResult(
      query: (json['query'] ?? '').toString(),
      candidates: candidates,
      sourceErrors: sourceErrors,
    );
  }
}

class MediaInspectResult {
  final String title;
  final String artist;
  final double? durationSec;
  final String sourceType; // 'url' | 'local_audio'
  final String thumbnailUrl;

  const MediaInspectResult({
    required this.title,
    required this.artist,
    this.durationSec,
    required this.sourceType,
    this.thumbnailUrl = '',
  });

  factory MediaInspectResult.fromJson(Map<String, dynamic> json) {
    return MediaInspectResult(
      title: (json['title'] ?? '').toString(),
      artist: (json['artist'] ?? '').toString(),
      durationSec: json['duration_sec'] is num
          ? (json['duration_sec'] as num).toDouble()
          : null,
      sourceType: (json['source_type'] ?? '').toString(),
      thumbnailUrl: (json['thumbnail_url'] ?? '').toString(),
    );
  }
}
