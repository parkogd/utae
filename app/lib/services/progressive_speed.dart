/// 渐进加速训练器状态机（纯 Dart、零 Flutter 依赖）。
/// 用于单句循环 / A-B 区间循环练唱时，每完成指定遍数自动小幅提速直至目标倍速。

class ProgressiveSpeedConfig {
  static const double minStartSpeed = 0.50;
  static const double maxStartSpeed = 1.45;
  static const double maxTargetSpeed = 1.50;
  static const double minStepSpeed = 0.05;
  static const double maxStepSpeed = 0.25;
  static const int minLoopsPerStep = 1;
  static const int maxLoopsPerStep = 10;

  final bool enabled;
  final double startSpeed;
  final double targetSpeed;
  final double stepSpeed;
  final int loopsPerStep;

  const ProgressiveSpeedConfig({
    this.enabled = false,
    this.startSpeed = 0.70,
    this.targetSpeed = 1.00,
    this.stepSpeed = 0.05,
    this.loopsPerStep = 2,
  });

  ProgressiveSpeedConfig copyWith({
    bool? enabled,
    double? startSpeed,
    double? targetSpeed,
    double? stepSpeed,
    int? loopsPerStep,
  }) {
    return ProgressiveSpeedConfig(
      enabled: enabled ?? this.enabled,
      startSpeed: startSpeed ?? this.startSpeed,
      targetSpeed: targetSpeed ?? this.targetSpeed,
      stepSpeed: stepSpeed ?? this.stepSpeed,
      loopsPerStep: loopsPerStep ?? this.loopsPerStep,
    );
  }

  /// 将各项参数钳位至合法区间并按两位小数规整。
  ProgressiveSpeedConfig normalized({bool? forceEnabled}) {
    final safeStart = _round2(startSpeed.clamp(minStartSpeed, maxStartSpeed));
    final safeTarget = _round2(targetSpeed.clamp(safeStart, maxTargetSpeed));
    final safeStep = _round2(stepSpeed.clamp(minStepSpeed, maxStepSpeed));
    final safeLoops = loopsPerStep.clamp(minLoopsPerStep, maxLoopsPerStep);
    return ProgressiveSpeedConfig(
      enabled: forceEnabled ?? enabled,
      startSpeed: safeStart,
      targetSpeed: safeTarget,
      stepSpeed: safeStep,
      loopsPerStep: safeLoops,
    );
  }

  static double _round2(double value) => (value * 100).round() / 100.0;
}

class ProgressiveSpeedTrainer {
  static const double _epsilon = 1e-9;

  ProgressiveSpeedConfig _config = const ProgressiveSpeedConfig();
  double _currentSpeed = 1.00;
  int _loopsAtCurrentSpeed = 0;
  int _totalLoopsCompleted = 0;

  ProgressiveSpeedConfig get config => _config;
  bool get isEnabled => _config.enabled;
  double get currentSpeed => _currentSpeed;
  int get loopsAtCurrentSpeed => _loopsAtCurrentSpeed;
  int get totalLoopsCompleted => _totalLoopsCompleted;
  bool get reachedTarget =>
      _config.enabled && _currentSpeed >= _config.targetSpeed - _epsilon;

  /// 激活渐进加速训练：规整参数、重置计数并将当前速度设为起始速度后返回。
  double activate(ProgressiveSpeedConfig config) {
    final normalized = config.normalized(forceEnabled: true);
    _config = normalized;
    _currentSpeed = normalized.startSpeed;
    _loopsAtCurrentSpeed = 0;
    _totalLoopsCompleted = 0;
    return _currentSpeed;
  }

  /// 关闭渐进加速训练并重置循环计数。
  void deactivate() {
    _config = _config.copyWith(enabled: false);
    _loopsAtCurrentSpeed = 0;
    _totalLoopsCompleted = 0;
  }

  /// 当完成一次循环回跳时调用：
  /// - 未启用或已达目标速度时仅累计 `totalLoopsCompleted` 并返回 `null`；
  /// - 累计达到 `loopsPerStep` 时步进提速（封顶 `targetSpeed`）并返回新速度，供驱动 `AudioEngine.setSpeed`。
  double? onLoopCompleted() {
    _totalLoopsCompleted++;
    if (!_config.enabled || reachedTarget) {
      return null;
    }

    _loopsAtCurrentSpeed++;
    if (_loopsAtCurrentSpeed < _config.loopsPerStep) {
      return null;
    }

    _loopsAtCurrentSpeed = 0;
    final rawNext = ((_currentSpeed + _config.stepSpeed) * 100).round() / 100.0;
    final next =
        rawNext > _config.targetSpeed ? _config.targetSpeed : rawNext;
    if (next > _currentSpeed + _epsilon) {
      _currentSpeed = next;
      return next;
    }
    return null;
  }

  /// 当前训练进度中文摘要文案。
  String get statusSummary {
    if (!_config.enabled) {
      return '渐进加速未开启';
    }
    if (reachedTarget) {
      return '已达目标 ${_config.targetSpeed.toStringAsFixed(2)}x';
    }
    return '第 $_loopsAtCurrentSpeed/${_config.loopsPerStep} 遍 · 当前 ${_currentSpeed.toStringAsFixed(2)}x → 目标 ${_config.targetSpeed.toStringAsFixed(2)}x';
  }
}
