import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'services/storage.dart';
import 'ui/library_page.dart';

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

    return MaterialApp(
      title: 'Utae（歌え）',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: colorScheme,
        scaffoldBackgroundColor: const Color(0xFF0F1117),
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
