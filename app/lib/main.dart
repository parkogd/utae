import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'services/storage.dart';
import 'ui/library_page.dart';

const List<String> kUtaeFontFallback = [
  'Yu Gothic UI',
  'Meiryo',
  'Microsoft YaHei UI',
  'Noto Sans CJK SC',
];

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const UtaeApp());
}

class UtaeApp extends StatelessWidget {
  const UtaeApp({super.key});

  @override
  Widget build(BuildContext context) {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF6366F1),
      brightness: Brightness.dark,
    );

    final baseTheme = ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      fontFamily: 'NotoSansJP',
      fontFamilyFallback: kUtaeFontFallback,
      scaffoldBackgroundColor: const Color(0xFF0F1117),
    );

    return MaterialApp(
      title: 'Utae（歌え）',
      debugShowCheckedModeBanner: false,
      theme: baseTheme.copyWith(
        cardTheme: CardThemeData(
          color: const Color(0xFF171A23),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(
              color: Colors.white.withValues(alpha: 0.08),
            ),
          ),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF131620),
          surfaceTintColor: Colors.transparent,
          elevation: 0,
        ),
        sliderTheme: SliderThemeData(
          trackHeight: 4,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          activeTrackColor: colorScheme.primary,
          inactiveTrackColor: Colors.white.withValues(alpha: 0.14),
        ),
      ),
      home: LibraryPage(storage: StorageService()),
    );
  }
}
