import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 标准简体中文 UI 字体家族与回退链（避免日文字体混排导致汉字字形拼凑畸形）。
const String kUtaeUiFontFamily = 'Microsoft YaHei UI';

const List<String> kUtaeUiFontFallback = <String>[
  'Microsoft YaHei UI',
  'Microsoft YaHei',
  'PingFang SC',
  'Noto Sans SC',
  'Noto Sans CJK SC',
  'NotoSansJP',
  'sans-serif',
];

/// 日语正文与假名专用字体回退链（对外保持 `kUtaeFontFallback` 兼容导出）。
const List<String> kUtaeFontFallback = <String>[
  'NotoSansJP',
  'Yu Gothic UI',
  'Meiryo',
  'Hiragino Sans',
  'Noto Sans CJK JP',
  'Microsoft YaHei UI',
  'sans-serif',
];

/// Utae 双主题语义调色板（v1 夏夜薄荷清风 / 极光薄荷微星 · 通透毛玻璃双主题）。
@immutable
class UtaePalette extends ThemeExtension<UtaePalette> {
  final Color canvasBg;
  final Color surfaceCard;
  final Color surfaceSubtle;
  final Color borderSubtle;
  final Color accent;
  final Color accentSoft;
  final Color accentBorder;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color rubyText;
  final Color rubyActive;
  final Color warningBg;
  final Color warningFg;
  final Color successBg;
  final Color successFg;
  final Color dangerBg;
  final Color dangerFg;
  final Color infoBg;
  final Color infoFg;
  final Color shadowColor;
  final Color glassSurface;
  final Color glassBorder;
  final Color activeLineGlass;

  const UtaePalette({
    required this.canvasBg,
    required this.surfaceCard,
    required this.surfaceSubtle,
    required this.borderSubtle,
    required this.accent,
    required this.accentSoft,
    required this.accentBorder,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.rubyText,
    required this.rubyActive,
    required this.warningBg,
    required this.warningFg,
    required this.successBg,
    required this.successFg,
    required this.dangerBg,
    required this.dangerFg,
    required this.infoBg,
    required this.infoFg,
    required this.shadowColor,
    this.glassSurface = const Color(0xADFFFFFF),
    this.glassBorder = const Color(0xEBFFFFFF),
    this.activeLineGlass = const Color(0x9EFFFFFF),
  });

  /// 浅色默认主题（日间 · 薄荷树影清风通透毛玻璃）。
  static const UtaePalette light = UtaePalette(
    canvasBg: Color(0xFFEAF7F4),
    surfaceCard: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFEAF3F1),
    borderSubtle: Color(0xFFD5E5E1),
    accent: Color(0xFF1BB59E),
    accentSoft: Color(0xFFD9F5EF),
    accentBorder: Color(0xFF7AD8C9),
    textPrimary: Color(0xFF1E293B),
    textSecondary: Color(0xFF64748B),
    textMuted: Color(0xFF94A3B8),
    rubyText: Color(0xFF118E7E),
    rubyActive: Color(0xFF17A894),
    warningBg: Color(0xFFFEF3C7),
    warningFg: Color(0xFFB45309),
    successBg: Color(0xFFDCFCE7),
    successFg: Color(0xFF15803D),
    dangerBg: Color(0xFFFEE2E2),
    dangerFg: Color(0xFFB91C1C),
    infoBg: Color(0xFFE0F2FE),
    infoFg: Color(0xFF0369A1),
    shadowColor: Color(0x160D3B36),
    glassSurface: Color(0xB8FFFFFF),
    glassBorder: Color(0xE0FFFFFF),
    activeLineGlass: Color(0x9EFFFFFF),
  );

  /// 深色主题（深夜 · 极光薄荷微星通透毛玻璃）。
  static const UtaePalette dark = UtaePalette(
    canvasBg: Color(0xFF0B1424),
    surfaceCard: Color(0xFF142234),
    surfaceSubtle: Color(0xFF1C2B3D),
    borderSubtle: Color(0xFF283A4E),
    accent: Color(0xFF34DFC5),
    accentSoft: Color(0xFF12373C),
    accentBorder: Color(0xFF4CE5CC),
    textPrimary: Color(0xFFECF4F3),
    textSecondary: Color(0xFF93A8B8),
    textMuted: Color(0xFF607487),
    rubyText: Color(0xFF5EEAD4),
    rubyActive: Color(0xFF4EE6C8),
    warningBg: Color(0xFF422006),
    warningFg: Color(0xFFFBBF24),
    successBg: Color(0xFF052E16),
    successFg: Color(0xFF4ADE80),
    dangerBg: Color(0xFF450A0A),
    dangerFg: Color(0xFFF87171),
    infoBg: Color(0xFF0C2D48),
    infoFg: Color(0xFF38BDF8),
    shadowColor: Color(0x38000000),
    glassSurface: Color(0x9E122133),
    glassBorder: Color(0x3D80F0DF),
    activeLineGlass: Color(0x8C152B3B),
  );

  /// 安全获取当前上下文的语义调色板，绝不抛空指针异常。
  static UtaePalette of(BuildContext context) {
    final ext = Theme.of(context).extension<UtaePalette>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  @override
  UtaePalette copyWith({
    Color? canvasBg,
    Color? surfaceCard,
    Color? surfaceSubtle,
    Color? borderSubtle,
    Color? accent,
    Color? accentSoft,
    Color? accentBorder,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? rubyText,
    Color? rubyActive,
    Color? warningBg,
    Color? warningFg,
    Color? successBg,
    Color? successFg,
    Color? dangerBg,
    Color? dangerFg,
    Color? infoBg,
    Color? infoFg,
    Color? shadowColor,
    Color? glassSurface,
    Color? glassBorder,
    Color? activeLineGlass,
  }) {
    return UtaePalette(
      canvasBg: canvasBg ?? this.canvasBg,
      surfaceCard: surfaceCard ?? this.surfaceCard,
      surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      accent: accent ?? this.accent,
      accentSoft: accentSoft ?? this.accentSoft,
      accentBorder: accentBorder ?? this.accentBorder,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      rubyText: rubyText ?? this.rubyText,
      rubyActive: rubyActive ?? this.rubyActive,
      warningBg: warningBg ?? this.warningBg,
      warningFg: warningFg ?? this.warningFg,
      successBg: successBg ?? this.successBg,
      successFg: successFg ?? this.successFg,
      dangerBg: dangerBg ?? this.dangerBg,
      dangerFg: dangerFg ?? this.dangerFg,
      infoBg: infoBg ?? this.infoBg,
      infoFg: infoFg ?? this.infoFg,
      shadowColor: shadowColor ?? this.shadowColor,
      glassSurface: glassSurface ?? this.glassSurface,
      glassBorder: glassBorder ?? this.glassBorder,
      activeLineGlass: activeLineGlass ?? this.activeLineGlass,
    );
  }

  @override
  UtaePalette lerp(ThemeExtension<UtaePalette>? other, double t) {
    if (other is! UtaePalette) return this;
    return UtaePalette(
      canvasBg: Color.lerp(canvasBg, other.canvasBg, t) ?? canvasBg,
      surfaceCard: Color.lerp(surfaceCard, other.surfaceCard, t) ?? surfaceCard,
      surfaceSubtle:
          Color.lerp(surfaceSubtle, other.surfaceSubtle, t) ?? surfaceSubtle,
      borderSubtle:
          Color.lerp(borderSubtle, other.borderSubtle, t) ?? borderSubtle,
      accent: Color.lerp(accent, other.accent, t) ?? accent,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t) ?? accentSoft,
      accentBorder:
          Color.lerp(accentBorder, other.accentBorder, t) ?? accentBorder,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t) ?? textPrimary,
      textSecondary:
          Color.lerp(textSecondary, other.textSecondary, t) ?? textSecondary,
      textMuted: Color.lerp(textMuted, other.textMuted, t) ?? textMuted,
      rubyText: Color.lerp(rubyText, other.rubyText, t) ?? rubyText,
      rubyActive: Color.lerp(rubyActive, other.rubyActive, t) ?? rubyActive,
      warningBg: Color.lerp(warningBg, other.warningBg, t) ?? warningBg,
      warningFg: Color.lerp(warningFg, other.warningFg, t) ?? warningFg,
      successBg: Color.lerp(successBg, other.successBg, t) ?? successBg,
      successFg: Color.lerp(successFg, other.successFg, t) ?? successFg,
      dangerBg: Color.lerp(dangerBg, other.dangerBg, t) ?? dangerBg,
      dangerFg: Color.lerp(dangerFg, other.dangerFg, t) ?? dangerFg,
      infoBg: Color.lerp(infoBg, other.infoBg, t) ?? infoBg,
      infoFg: Color.lerp(infoFg, other.infoFg, t) ?? infoFg,
      shadowColor: Color.lerp(shadowColor, other.shadowColor, t) ?? shadowColor,
      glassSurface:
          Color.lerp(glassSurface, other.glassSurface, t) ?? glassSurface,
      glassBorder:
          Color.lerp(glassBorder, other.glassBorder, t) ?? glassBorder,
      activeLineGlass:
          Color.lerp(activeLineGlass, other.activeLineGlass, t) ??
              activeLineGlass,
    );
  }
}

/// Utae 全局 ThemeData 构造工厂。
class UtaeTheme {
  const UtaeTheme._();

  static ThemeData lightTheme() => _buildTheme(
        brightness: Brightness.light,
        palette: UtaePalette.light,
      );

  static ThemeData darkTheme() => _buildTheme(
        brightness: Brightness.dark,
        palette: UtaePalette.dark,
      );

  static ThemeData _buildTheme({
    required Brightness brightness,
    required UtaePalette palette,
  }) {
    final isDark = brightness == Brightness.dark;
    final colorScheme = ColorScheme.fromSeed(
      seedColor: palette.accent,
      brightness: brightness,
      primary: palette.accent,
      surface: palette.surfaceCard,
    ).copyWith(
      primary: palette.accent,
      onPrimary: isDark ? const Color(0xFF042F2E) : Colors.white,
      secondaryContainer: palette.accentSoft,
      onSecondaryContainer: palette.textPrimary,
      surface: palette.surfaceCard,
      onSurface: palette.textPrimary,
      onSurfaceVariant: palette.textSecondary,
      outline: palette.borderSubtle,
      outlineVariant: palette.borderSubtle,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: colorScheme,
      fontFamily: kUtaeUiFontFamily,
      fontFamilyFallback: kUtaeUiFontFallback,
      scaffoldBackgroundColor: palette.canvasBg,
      extensions: <ThemeExtension<dynamic>>[palette],
      appBarTheme: AppBarTheme(
        backgroundColor: palette.surfaceCard,
        foregroundColor: palette.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      cardTheme: CardThemeData(
        color: palette.surfaceCard,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: palette.borderSubtle),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: palette.borderSubtle,
        thickness: 1,
        space: 1,
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 3.5,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        activeTrackColor: palette.accent,
        inactiveTrackColor: palette.borderSubtle,
        thumbColor: palette.accent,
        overlayColor: palette.accent.withValues(alpha: 0.12),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: palette.surfaceSubtle,
        selectedColor: palette.accentSoft,
        disabledColor: palette.surfaceSubtle.withValues(alpha: 0.6),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        pressElevation: 0,
        side: BorderSide(color: palette.borderSubtle),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        labelStyle: TextStyle(
          fontSize: 12,
          color: palette.textPrimary,
          fontFamily: kUtaeUiFontFamily,
          fontFamilyFallback: kUtaeUiFontFallback,
        ),
        secondaryLabelStyle: TextStyle(
          fontSize: 12,
          color: palette.accent,
          fontWeight: FontWeight.w600,
          fontFamily: kUtaeUiFontFamily,
          fontFamilyFallback: kUtaeUiFontFallback,
        ),
        checkmarkColor: palette.accent,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.surfaceCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: palette.borderSubtle),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: palette.surfaceCard,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: palette.surfaceCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: palette.borderSubtle),
        ),
        textStyle: TextStyle(
          fontSize: 13,
          color: palette.textPrimary,
          fontFamily: kUtaeUiFontFamily,
          fontFamilyFallback: kUtaeUiFontFallback,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor:
            isDark ? palette.surfaceSubtle : const Color(0xFF1E293B),
        contentTextStyle: const TextStyle(
          color: Color(0xFFF8FAFC),
          fontSize: 13,
          fontFamily: kUtaeUiFontFamily,
          fontFamilyFallback: kUtaeUiFontFallback,
        ),
        actionTextColor: const Color(0xFF5EEAD4),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
    );
  }
}

/// 轻量全局深浅主题控制器（默认浅色日系青绿，支持 SharedPreferences 持久化）。
class UtaeThemeController extends ValueNotifier<ThemeMode> {
  static const String _prefKey = 'utae_theme_mode';

  static final UtaeThemeController instance = UtaeThemeController._();

  UtaeThemeController._() : super(ThemeMode.light);

  bool get isDark => value == ThemeMode.dark;

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefKey);
      value = saved == 'dark' ? ThemeMode.dark : ThemeMode.light;
    } catch (_) {
      // 忽略持久化读取失败，回退默认浅色主题
    }
  }

  Future<void> setMode(ThemeMode mode) async {
    final normalized =
        mode == ThemeMode.dark ? ThemeMode.dark : ThemeMode.light;
    if (value != normalized) {
      value = normalized;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefKey,
        normalized == ThemeMode.dark ? 'dark' : 'light',
      );
    } catch (_) {
      // 忽略测试环境或存储异常
    }
  }

  Future<void> toggle() {
    return setMode(isDark ? ThemeMode.light : ThemeMode.dark);
  }
}
