/// 引擎配置数据模型，严格对齐 `engine/core/models.py` 中的 `EngineConfig` Schema。
///
/// - 仅管理引擎认识的真实字段，不发明私有键；
/// - 写回 `config.json` 时通过 `toMergedJson` 深度保留磁盘上的未知键与高级未改动字段；
/// - 所有 `toString()` 均脱敏，严禁在日志中明文打印 API Key。
class LlmProviderPreset {
  final String id;
  final String displayName;
  final String defaultBaseUrl;
  final String defaultModel;

  const LlmProviderPreset({
    required this.id,
    required this.displayName,
    required this.defaultBaseUrl,
    required this.defaultModel,
  });
}

const List<LlmProviderPreset> kLlmProviderPresets = [
  LlmProviderPreset(
    id: 'deepseek',
    displayName: 'DeepSeek',
    defaultBaseUrl: 'https://api.deepseek.com',
    defaultModel: 'deepseek-chat',
  ),
  LlmProviderPreset(
    id: 'glm',
    displayName: '智谱 GLM',
    defaultBaseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    defaultModel: 'glm-4-flash',
  ),
  LlmProviderPreset(
    id: 'qwen',
    displayName: '通义千问 (DashScope)',
    defaultBaseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    defaultModel: 'qwen-plus',
  ),
  LlmProviderPreset(
    id: 'kimi',
    displayName: '月之暗面 Kimi',
    defaultBaseUrl: 'https://api.moonshot.cn/v1',
    defaultModel: 'moonshot-v1-8k',
  ),
  LlmProviderPreset(
    id: 'siliconflow',
    displayName: '硅基流动 (SiliconFlow)',
    defaultBaseUrl: 'https://api.siliconflow.cn/v1',
    defaultModel: 'Qwen/Qwen2.5-7B-Instruct',
  ),
  LlmProviderPreset(
    id: 'openai',
    displayName: 'OpenAI',
    defaultBaseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-4o-mini',
  ),
  LlmProviderPreset(
    id: 'custom',
    displayName: '自定义 OpenAI 兼容接口',
    defaultBaseUrl: '',
    defaultModel: '',
  ),
];

LlmProviderPreset presetForLlmProvider(String provider) {
  for (final p in kLlmProviderPresets) {
    if (p.id == provider) return p;
  }
  return kLlmProviderPresets.first;
}

const List<String> kAudioProfiles = [
  'local_cuda',
  'local_directml',
  'local_cpu',
  'cloud_full',
  'lite_single',
];

const List<String> kAnalysisProfiles = [
  'cloud_llm',
  'local_llm',
  'local_nlp',
];

const List<String> kTtsProviders = [
  'auto',
  'edge_tts',
  'local_onnx',
];

const List<String> kDemucsModels = <String>[
  'htdemucs',
  'bs_roformer',
  'htdemucs_ft',
];

String _maskSecret(String secret) {
  final trimmed = secret.trim();
  if (trimmed.isEmpty) return '<empty>';
  if (trimmed.length <= 6) return '***';
  return '${trimmed.substring(0, 3)}***${trimmed.substring(trimmed.length - 2)}';
}

Map<String, dynamic> _asMap(Object? raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) {
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }
  return <String, dynamic>{};
}

String _asString(Object? raw, String fallback) {
  if (raw == null) return fallback;
  return raw.toString();
}

bool _asBool(Object? raw, bool fallback) {
  if (raw is bool) return raw;
  return fallback;
}

int _asInt(Object? raw, int fallback) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  return fallback;
}

class DeepSeekConfigModel {
  final String provider;
  final String apiKey;
  final String baseUrl;
  final String model;

  const DeepSeekConfigModel({
    this.provider = 'deepseek',
    this.apiKey = '',
    this.baseUrl = 'https://api.deepseek.com',
    this.model = 'deepseek-chat',
  });

  factory DeepSeekConfigModel.fromJson(Map<String, dynamic> json) {
    final rawProvider = _asString(json['provider'], 'deepseek').trim();
    final validProvider = kLlmProviderPresets.any((p) => p.id == rawProvider)
        ? rawProvider
        : 'deepseek';
    final preset = presetForLlmProvider(validProvider);

    final rawBaseUrl = _asString(json['base_url'], '').trim();
    final rawModel = _asString(json['model'], '').trim();

    return DeepSeekConfigModel(
      provider: validProvider,
      apiKey: _asString(json['api_key'], ''),
      baseUrl: rawBaseUrl.isEmpty ? preset.defaultBaseUrl : rawBaseUrl,
      model: rawModel.isEmpty ? preset.defaultModel : rawModel,
    );
  }

  DeepSeekConfigModel copyWith({
    String? provider,
    String? apiKey,
    String? baseUrl,
    String? model,
  }) {
    return DeepSeekConfigModel(
      provider: provider ?? this.provider,
      apiKey: apiKey ?? this.apiKey,
      baseUrl: baseUrl ?? this.baseUrl,
      model: model ?? this.model,
    );
  }

  Map<String, dynamic> toMergedJson(Map<String, dynamic> existing) {
    final merged = Map<String, dynamic>.from(existing);
    merged['provider'] = provider;
    merged['api_key'] = apiKey;
    merged['base_url'] = baseUrl;
    merged['model'] = model;
    return merged;
  }

  @override
  String toString() =>
      'DeepSeekConfigModel(provider: $provider, baseUrl: $baseUrl, model: $model, apiKey: ${_maskSecret(apiKey)})';
}

class LocalLlmConfigModel {
  final String mode;
  final String baseUrl;
  final String apiKey;
  final String model;
  final String ggufPath;
  final int nCtx;
  final int nGpuLayers;

  const LocalLlmConfigModel({
    this.mode = 'openai_server',
    this.baseUrl = 'http://127.0.0.1:11434/v1',
    this.apiKey = 'ollama',
    this.model = 'qwen2.5:7b',
    this.ggufPath = '',
    this.nCtx = 4096,
    this.nGpuLayers = -1,
  });

  factory LocalLlmConfigModel.fromJson(Map<String, dynamic> json) {
    final rawMode = _asString(json['mode'], 'openai_server').trim();
    final validMode =
        (rawMode == 'openai_server' || rawMode == 'gguf') ? rawMode : 'openai_server';
    return LocalLlmConfigModel(
      mode: validMode,
      baseUrl: _asString(json['base_url'], 'http://127.0.0.1:11434/v1'),
      apiKey: _asString(json['api_key'], 'ollama'),
      model: _asString(json['model'], 'qwen2.5:7b'),
      ggufPath: _asString(json['gguf_path'], ''),
      nCtx: _asInt(json['n_ctx'], 4096),
      nGpuLayers: _asInt(json['n_gpu_layers'], -1),
    );
  }

  LocalLlmConfigModel copyWith({
    String? mode,
    String? baseUrl,
    String? apiKey,
    String? model,
    String? ggufPath,
    int? nCtx,
    int? nGpuLayers,
  }) {
    return LocalLlmConfigModel(
      mode: mode ?? this.mode,
      baseUrl: baseUrl ?? this.baseUrl,
      apiKey: apiKey ?? this.apiKey,
      model: model ?? this.model,
      ggufPath: ggufPath ?? this.ggufPath,
      nCtx: nCtx ?? this.nCtx,
      nGpuLayers: nGpuLayers ?? this.nGpuLayers,
    );
  }

  Map<String, dynamic> toMergedJson(Map<String, dynamic> existing) {
    final merged = Map<String, dynamic>.from(existing);
    merged['mode'] = mode;
    merged['base_url'] = baseUrl;
    merged['api_key'] = apiKey;
    merged['model'] = model;
    merged['gguf_path'] = ggufPath;
    merged['n_ctx'] = nCtx;
    merged['n_gpu_layers'] = nGpuLayers;
    return merged;
  }

  @override
  String toString() =>
      'LocalLlmConfigModel(mode: $mode, baseUrl: $baseUrl, model: $model, apiKey: ${_maskSecret(apiKey)})';
}

class TtsConfigModel {
  final String provider;
  final String voice;
  final bool enabled;

  const TtsConfigModel({
    this.provider = 'auto',
    this.voice = 'ja-JP-NanamiNeural',
    this.enabled = true,
  });

  factory TtsConfigModel.fromJson(Map<String, dynamic> json) {
    final rawProvider = _asString(json['provider'], 'auto').trim();
    final validProvider =
        kTtsProviders.contains(rawProvider) ? rawProvider : 'auto';
    return TtsConfigModel(
      provider: validProvider,
      voice: _asString(json['voice'], 'ja-JP-NanamiNeural'),
      enabled: _asBool(json['enabled'], true),
    );
  }

  TtsConfigModel copyWith({
    String? provider,
    String? voice,
    bool? enabled,
  }) {
    return TtsConfigModel(
      provider: provider ?? this.provider,
      voice: voice ?? this.voice,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, dynamic> toMergedJson(Map<String, dynamic> existing) {
    final merged = Map<String, dynamic>.from(existing);
    merged['provider'] = provider;
    merged['voice'] = voice;
    merged['enabled'] = enabled;
    return merged;
  }
}

class EngineConfigModel {
  final String audioProfile;
  final String analysisProfile;
  final String demucsModel;
  final bool useCnMirror;
  final String ffmpegPath;
  final DeepSeekConfigModel deepseek;
  final LocalLlmConfigModel localLlm;
  final TtsConfigModel tts;

  const EngineConfigModel({
    this.audioProfile = 'local_cuda',
    this.analysisProfile = 'cloud_llm',
    this.demucsModel = 'htdemucs',
    this.useCnMirror = true,
    this.ffmpegPath = '',
    this.deepseek = const DeepSeekConfigModel(),
    this.localLlm = const LocalLlmConfigModel(),
    this.tts = const TtsConfigModel(),
  });

  factory EngineConfigModel.defaults() => const EngineConfigModel();

  factory EngineConfigModel.fromJson(Map<String, dynamic> json) {
    final rawAudio = _asString(json['audio_profile'], 'local_cuda').trim();
    final rawAnalysis = _asString(json['analysis_profile'], 'cloud_llm').trim();
    final demucsMap = _asMap(json['demucs']);
    final rawDemucsModel =
        _asString(demucsMap['model_name'], 'htdemucs').trim();
    return EngineConfigModel(
      audioProfile:
          kAudioProfiles.contains(rawAudio) ? rawAudio : 'local_cuda',
      analysisProfile:
          kAnalysisProfiles.contains(rawAnalysis) ? rawAnalysis : 'cloud_llm',
      demucsModel:
          kDemucsModels.contains(rawDemucsModel) ? rawDemucsModel : 'htdemucs',
      useCnMirror: _asBool(json['use_cn_mirror'], true),
      ffmpegPath: _asString(json['ffmpeg_path'], ''),
      deepseek: DeepSeekConfigModel.fromJson(_asMap(json['deepseek'])),
      localLlm: LocalLlmConfigModel.fromJson(_asMap(json['local_llm'])),
      tts: TtsConfigModel.fromJson(_asMap(json['tts'])),
    );
  }

  EngineConfigModel copyWith({
    String? audioProfile,
    String? analysisProfile,
    String? demucsModel,
    bool? useCnMirror,
    String? ffmpegPath,
    DeepSeekConfigModel? deepseek,
    LocalLlmConfigModel? localLlm,
    TtsConfigModel? tts,
  }) {
    return EngineConfigModel(
      audioProfile: audioProfile ?? this.audioProfile,
      analysisProfile: analysisProfile ?? this.analysisProfile,
      demucsModel: demucsModel ?? this.demucsModel,
      useCnMirror: useCnMirror ?? this.useCnMirror,
      ffmpegPath: ffmpegPath ?? this.ffmpegPath,
      deepseek: deepseek ?? this.deepseek,
      localLlm: localLlm ?? this.localLlm,
      tts: tts ?? this.tts,
    );
  }

  /// 将当前配置深度合并到已有磁盘 JSON 中，无损保留未知键与未编辑的高级配置段。
  Map<String, dynamic> toMergedJson(Map<String, dynamic> existing) {
    final merged = Map<String, dynamic>.from(existing);
    merged['audio_profile'] = audioProfile;
    merged['analysis_profile'] = analysisProfile;
    final demucsMap = Map<String, dynamic>.from(_asMap(existing['demucs']));
    demucsMap['model_name'] = demucsModel;
    merged['demucs'] = demucsMap;
    merged['use_cn_mirror'] = useCnMirror;
    if (ffmpegPath.isNotEmpty || merged.containsKey('ffmpeg_path')) {
      merged['ffmpeg_path'] = ffmpegPath;
    }
    merged['deepseek'] = deepseek.toMergedJson(_asMap(existing['deepseek']));
    if (existing.containsKey('local_llm') || analysisProfile == 'local_llm') {
      merged['local_llm'] =
          localLlm.toMergedJson(_asMap(existing['local_llm']));
    }
    merged['tts'] = tts.toMergedJson(_asMap(existing['tts']));
    return merged;
  }

  @override
  String toString() =>
      'EngineConfigModel(audioProfile: $audioProfile, analysisProfile: $analysisProfile, demucsModel: $demucsModel, useCnMirror: $useCnMirror, deepseek: $deepseek, localLlm: $localLlm, tts: ${tts.provider})';
}
