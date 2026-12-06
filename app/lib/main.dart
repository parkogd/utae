import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'services/storage.dart';
import 'ui/library_page.dart';
import 'ui/theme/utae_theme.dart';

export 'ui/theme/utae_theme.dart' show kUtaeFontFallback;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  unawaited(UtaeThemeController.instance.load());
  runApp(const UtaeApp());
}

class UtaeApp extends StatefulWidget {
  const UtaeApp({super.key});

  @override
  State<UtaeApp> createState() => _UtaeAppState();
}

class _UtaeAppState extends State<UtaeApp> {
  final StorageService _storage = StorageService();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: UtaeThemeController.instance,
      child: LibraryPage(storage: _storage),
      builder: (context, mode, child) {
        return MaterialApp(
          title: 'Utae（歌え）',
          debugShowCheckedModeBanner: false,
          theme: UtaeTheme.lightTheme(),
          darkTheme: UtaeTheme.darkTheme(),
          themeMode: mode,
          home: child,
        );
      },
    );
  }
}
