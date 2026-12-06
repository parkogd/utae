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

  // 2. 更新 AndroidManifest.xml 的应用显示名为 Utae
  final manifestFile =
      File('${root.path}/android/app/src/main/AndroidManifest.xml');
  if (manifestFile.existsSync()) {
    var content = manifestFile.readAsStringSync();
    final updated = content.replaceFirst(
      RegExp(r'android:label="[^"]*"'),
      'android:label="Utae"',
    );
    if (updated != content) {
      manifestFile.writeAsStringSync(updated);
      print('[configure_platforms] Updated AndroidManifest label -> Utae');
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

  // 5. 注入 Android 5 档启动图标，并移除默认自适应图标 XML（防止 Android 8+ 优先加载默认 Flutter 矢量图）
  const mipmapDensities = <String>[
    'mdpi',
    'hdpi',
    'xhdpi',
    'xxhdpi',
    'xxxhdpi',
  ];
  for (final density in mipmapDensities) {
    final relPath = 'android/app/src/main/res/mipmap-$density/ic_launcher.png';
    _copyBinaryFile(
      source: File('${root.path}/platform_overrides/$relPath'),
      destination: File('${root.path}/$relPath'),
      label: 'mipmap-$density/ic_launcher.png',
    );
  }
  const adaptiveIconXmlPaths = <String>[
    'android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml',
    'android/app/src/main/res/mipmap-anydpi-v26/ic_launcher_round.xml',
  ];
  for (final relPath in adaptiveIconXmlPaths) {
    final xmlFile = File('${root.path}/$relPath');
    if (xmlFile.existsSync()) {
      xmlFile.deleteSync();
      print('[configure_platforms] Removed default adaptive icon $relPath');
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

  // 2. 设置 Windows 窗口标题为 Utae，初始宽高 1280x820
  final mainCpp = File('${root.path}/windows/runner/main.cpp');
  if (mainCpp.existsSync()) {
    var content = mainCpp.readAsStringSync();
    var updated = content.replaceFirst(
      RegExp(r'window\.Create\(L"[^"]*"'),
      'window.Create(L"Utae"',
    );
    updated = updated.replaceFirst(
      RegExp(r'Win32Window::Size\(\s*1280\s*,\s*720\s*\)'),
      'Win32Window::Size(1280, 820)',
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
