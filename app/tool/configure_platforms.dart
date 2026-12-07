// ignore_for_file: avoid_print

import 'dart:io';

/// 在 `flutter create --platforms=windows,android --project-name utae --org com.utae .`
/// 之后运行，将 Utae 的 Android / Windows 定制配置安全注入标准平台脚手架。
/// 设计为幂等，可在 Windows 与 Linux Runner 上无差异运行。
void main() {
  final root = Directory.current;
  print('[configure_platforms] Working directory: ${root.path}');

  _configureAndroid(root);
  _configureWindows(root);

  print('[configure_platforms] Done.');
}

void _configureAndroid(Directory root) {
  // 1. 拷贝 media_kit ProGuard 规则
  final srcProguard =
      File('${root.path}/platform_overrides/android/app/proguard-rules.pro');
  final dstProguard = File('${root.path}/android/app/proguard-rules.pro');
  if (srcProguard.existsSync() && dstProguard.parent.existsSync()) {
    dstProguard.writeAsStringSync(srcProguard.readAsStringSync());
    print('[configure_platforms] Copied proguard-rules.pro');
  }

  // 2. 更新 AndroidManifest.xml 的应用显示名为 Utae，并幂等注入局域网同步所需权限与明文流量放行
  final manifestFile =
      File('${root.path}/android/app/src/main/AndroidManifest.xml');
  if (manifestFile.existsSync()) {
    final original = manifestFile.readAsStringSync();
    var content = original.replaceFirst(
      RegExp(r'android:label="[^"]*"'),
      'android:label="Utae"',
    );
    if (!content.contains('android.permission.INTERNET')) {
      content = content.replaceFirst(
        '<application',
        '<uses-permission android:name="android.permission.INTERNET" />\n    <application',
      );
    }
    if (!content.contains('android:usesCleartextTraffic')) {
      content = content.replaceFirstMapped(
        RegExp(r'<application\b'),
        (m) => '${m.group(0)}\n        android:usesCleartextTraffic="true"',
      );
    }
    if (content != original) {
      manifestFile.writeAsStringSync(content);
      print(
        '[configure_platforms] Updated AndroidManifest (label, INTERNET, usesCleartextTraffic)',
      );
    }
  }

  // 3. 补丁 :app 模块（兼容 Kotlin DSL 与 Groovy）
  final ktsFile = File('${root.path}/android/app/build.gradle.kts');
  final groovyFile = File('${root.path}/android/app/build.gradle');
  if (ktsFile.existsSync()) {
    _patchGradleKts(ktsFile);
  } else if (groovyFile.existsSync()) {
    _patchGradleGroovy(groovyFile);
  }

  // 4. 补丁根 android/build.gradle(.kts)，强制所有第三方 Android Library 插件统一 compileSdk 36
  final rootKts = File('${root.path}/android/build.gradle.kts');
  final rootGroovy = File('${root.path}/android/build.gradle');
  if (rootKts.existsSync()) {
    _patchRootGradleKts(rootKts);
  } else if (rootGroovy.existsSync()) {
    _patchRootGradleGroovy(rootGroovy);
  }

  // 5. 注入 Android 5 档启动图标（同时覆盖 ic_launcher 与 ic_launcher_round），并移除默认自适应图标 XML
  const mipmapDensities = <String>[
    'mdpi',
    'hdpi',
    'xhdpi',
    'xxhdpi',
    'xxxhdpi',
  ];
  for (final density in mipmapDensities) {
    final relPath = 'android/app/src/main/res/mipmap-$density/ic_launcher.png';
    final roundRelPath =
        'android/app/src/main/res/mipmap-$density/ic_launcher_round.png';
    final source = File('${root.path}/platform_overrides/$relPath');
    _copyBinaryFile(
      source: source,
      destination: File('${root.path}/$relPath'),
      label: 'mipmap-$density/ic_launcher.png',
    );
    _copyBinaryFile(
      source: source,
      destination: File('${root.path}/$roundRelPath'),
      label: 'mipmap-$density/ic_launcher_round.png',
    );
  }
  final anydpiDir =
      Directory('${root.path}/android/app/src/main/res/mipmap-anydpi-v26');
  if (anydpiDir.existsSync()) {
    for (final entity in anydpiDir.listSync(followLinks: false)) {
      if (entity is File) {
        final name = entity.path.split(RegExp(r'[/\\]')).last;
        if (name.startsWith('ic_launcher') && name.endsWith('.xml')) {
          entity.deleteSync();
          print(
            '[configure_platforms] Removed default adaptive icon mipmap-anydpi-v26/$name',
          );
        }
      }
    }
  }
}

void _patchGradleKts(File file) {
  var content = file.readAsStringSync();

  // 确保 :app compileSdk 至少为 36（满足新版 flutter_plugin_android_lifecycle 要求）
  content = content.replaceFirst(
    RegExp(r'compileSdk\s*=\s*flutter\.compileSdkVersion'),
    'compileSdk = maxOf(flutter.compileSdkVersion, 36)',
  );

  // 确保 minSdk 至少为 21（media_kit + file_picker 要求）
  content = content.replaceFirst(
    RegExp(r'minSdk\s*=\s*flutter\.minSdkVersion'),
    'minSdk = maxOf(flutter.minSdkVersion, 21)',
  );

  // 确保 release buildType 启用 ProGuard 规则文件（并保留 debug 签名兜底以便直接真机安装）
  if (!content.contains('proguard-rules.pro')) {
    final releasePattern = RegExp(
      r'release\s*\{([\s\S]*?)\}',
      multiLine: true,
    );
    content = content.replaceFirstMapped(releasePattern, (match) {
      final body = match.group(1) ?? '';
      return '''release {$body
            isMinifyEnabled = true
            isShrinkResources = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }''';
    });
  }

  file.writeAsStringSync(content);
  print('[configure_platforms] Patched android/app/build.gradle.kts');
}

void _patchGradleGroovy(File file) {
  var content = file.readAsStringSync();

  content = content.replaceFirst(
    RegExp(r'compileSdk\s*=?\s*flutter\.compileSdkVersion'),
    'compileSdk = Math.max(flutter.compileSdkVersion, 36)',
  );

  content = content.replaceFirst(
    RegExp(r'minSdk\s*=?\s*flutter\.minSdkVersion'),
    'minSdk = Math.max(flutter.minSdkVersion, 21)',
  );

  if (!content.contains('proguard-rules.pro')) {
    final releasePattern = RegExp(
      r'release\s*\{([\s\S]*?)\}',
      multiLine: true,
    );
    content = content.replaceFirstMapped(releasePattern, (match) {
      final body = match.group(1) ?? '';
      return '''release {$body
            minifyEnabled true
            shrinkResources false
            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'
        }''';
    });
  }

  file.writeAsStringSync(content);
  print('[configure_platforms] Patched android/app/build.gradle');
}

void _patchRootGradleKts(File file) {
  const marker = '// Utae: force Android library plugins compileSdk 36';
  var content = file.readAsStringSync();
  if (content.contains(marker)) return;

  // 必须插在 `subprojects { project.evaluationDependsOn(":app") }` 之前，
  // 否则 afterEvaluate 会在已评估子项目上触发 `Cannot run Project.afterEvaluate` 错误。
  const snippet = '''
$marker
subprojects {
    afterEvaluate {
        plugins.withId("com.android.library") {
            extensions.findByType(com.android.build.gradle.BaseExtension::class.java)?.compileSdkVersion(36)
        }
    }
}

''';

  final evalDependsPattern = RegExp(
    r'subprojects\s*\{\s*project\.evaluationDependsOn\(":app"\)\s*\}',
    multiLine: true,
  );
  if (evalDependsPattern.hasMatch(content)) {
    content = content.replaceFirstMapped(
      evalDependsPattern,
      (m) => '$snippet${m.group(0)}',
    );
  } else {
    content = '$content\n$snippet';
  }

  file.writeAsStringSync(content);
  print('[configure_platforms] Patched android/build.gradle.kts (subprojects compileSdk=36)');
}

void _patchRootGradleGroovy(File file) {
  const marker = '// Utae: force Android library plugins compileSdk 36';
  var content = file.readAsStringSync();
  if (content.contains(marker)) return;

  const snippet = '''
$marker
subprojects {
    afterEvaluate { project ->
        project.plugins.withId('com.android.library') {
            if (project.hasProperty('android')) {
                project.android.compileSdkVersion 36
            }
        }
    }
}

''';

  final evalDependsPattern = RegExp(
    r'''subprojects\s*\{\s*project\.evaluationDependsOn\(['"]:app['"]\)\s*\}''',
    multiLine: true,
  );
  if (evalDependsPattern.hasMatch(content)) {
    content = content.replaceFirstMapped(
      evalDependsPattern,
      (m) => '$snippet${m.group(0)}',
    );
  } else {
    content = '$content\n$snippet';
  }

  file.writeAsStringSync(content);
  print('[configure_platforms] Patched android/build.gradle (subprojects compileSdk=36)');
}

void _configureWindows(Directory root) {
  // 1. 确认 windows/CMakeLists.txt 中 BINARY_NAME 为 utae（产出 utae.exe）
  final cmakeFile = File('${root.path}/windows/CMakeLists.txt');
  if (cmakeFile.existsSync()) {
    var content = cmakeFile.readAsStringSync();
    final updated = content.replaceFirst(
      RegExp(r'set\(BINARY_NAME\s+"[^"]*"\)'),
      'set(BINARY_NAME "utae")',
    );
    if (updated != content) {
      cmakeFile.writeAsStringSync(updated);
      print('[configure_platforms] Set Windows BINARY_NAME -> utae');
    }
  }

  // 2. 设置 Windows 窗口标题为 Utae，初始宽高 1180x720
  final mainCpp = File('${root.path}/windows/runner/main.cpp');
  if (mainCpp.existsSync()) {
    var content = mainCpp.readAsStringSync();
    var updated = content.replaceFirst(
      RegExp(r'window\.Create\(L"[^"]*"'),
      'window.Create(L"Utae"',
    );
    updated = updated.replaceFirst(
      RegExp(r'Win32Window::Size\(\s*1280\s*,\s*(?:720|820)\s*\)'),
      'Win32Window::Size(1180, 720)',
    );
    if (updated != content) {
      mainCpp.writeAsStringSync(updated);
      print('[configure_platforms] Updated Windows title & initial size');
    }
  }

  // 3. 注入 Windows 多分辨率应用图标
  const winIconRelPath = 'windows/runner/resources/app_icon.ico';
  _copyBinaryFile(
    source: File('${root.path}/platform_overrides/$winIconRelPath'),
    destination: File('${root.path}/$winIconRelPath'),
    label: winIconRelPath,
  );

  // 4. 在 win32_window.cpp 中显式发送 WM_SETICON（ICON_BIG + ICON_SMALL），彻底修复标题栏/任务栏 16x16 小图标失真或回退
  _patchWin32WindowIcons(File('${root.path}/windows/runner/win32_window.cpp'));
}

void _patchWin32WindowIcons(File win32WindowCpp) {
  if (!win32WindowCpp.existsSync()) return;
  const marker = 'Utae: explicitly set both small';
  final content = win32WindowCpp.readAsStringSync();
  if (content.contains(marker)) return;

  // 若源码未引用 IDI_APP_ICON（说明未引入 resource.h），跳过注入以避免编译失败
  if (!content.contains('IDI_APP_ICON')) {
    print(
      '[configure_platforms] Skipped win32_window.cpp WM_SETICON patch (IDI_APP_ICON not found)',
    );
    return;
  }

  const iconSnippet = '''

  // Utae: explicitly set both small (16x16) and big (32x32) window icons from IDI_APP_ICON
  HICON hIconBig = static_cast<HICON>(LoadImage(
      GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), LR_DEFAULTCOLOR));
  HICON hIconSmall = static_cast<HICON>(LoadImage(
      GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR));
  if (hIconBig) {
    SendMessage(window_handle_, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(hIconBig));
  }
  if (hIconSmall) {
    SendMessage(window_handle_, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(hIconSmall));
  }''';

  // 兼容 Flutter 不同版本的 CreateWindow 判空模板（window_handle_ = CreateWindow 或 HWND window = CreateWindow）
  final patterns = <RegExp>[
    RegExp(
      r'window_handle_\s*=\s*CreateWindow[\s\S]*?if\s*\(\s*!window_handle_\s*\)\s*\{\s*return\s+false;\s*\}',
      multiLine: true,
    ),
    RegExp(
      r'HWND\s+window\s*=\s*CreateWindow[\s\S]*?if\s*\(\s*!window\s*\)\s*\{\s*return\s+false;\s*\}',
      multiLine: true,
    ),
  ];

  String? updated;
  for (final pattern in patterns) {
    if (pattern.hasMatch(content)) {
      updated = content.replaceFirstMapped(
        pattern,
        (m) => '${m.group(0)}$iconSnippet',
      );
      break;
    }
  }

  if (updated != null && updated != content) {
    win32WindowCpp.writeAsStringSync(updated);
    print('[configure_platforms] Patched win32_window.cpp with explicit WM_SETICON');
  } else {
    print(
      '[configure_platforms] Skipped win32_window.cpp WM_SETICON patch (CreateWindow block not matched)',
    );
  }
}

/// 幂等复制二进制平台覆盖资源；若源文件缺失则立即抛错（fail-fast），避免 CI 静默回退默认图标。
void _copyBinaryFile({
  required File source,
  required File destination,
  required String label,
}) {
  if (!source.existsSync()) {
    throw StateError(
      '[configure_platforms] Missing required override asset: ${source.path}',
    );
  }
  destination.parent.createSync(recursive: true);
  destination.writeAsBytesSync(source.readAsBytesSync(), flush: true);
  print('[configure_platforms] Copied $label');
}
