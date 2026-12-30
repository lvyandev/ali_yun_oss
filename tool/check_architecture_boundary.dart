import 'dart:io';

/// 架构与平台依赖边界守护脚本（dart_aliyun_oss）。
///
/// 校验项：
/// 1. 零无条件 `dart:io`：仅允许平台垫片 `lib/src/platform/io_shim_io.dart` 引入 `dart:io`，
///    且 `io_shim.dart` 必须包含 `js_interop` 与 `html` 双条件路由、`io_shim_stub.dart` 零 `dart:io`。
/// 2. 禁止引入 `package:flutter`、`dart:html`、`dart:js`、`dart:js_util`、`dart:ffi` 等破坏纯 Dart/Wasm 兼容的库。
/// 3. 校验 `lib/src/` 分层依赖边界，防止底层模块反向依赖 `client` 等上层编排层。
/// 4. 校验 `pubspec.yaml` 核心 `dependencies` 不引入 Flutter 依赖。
/// 5. 校验拆分后的分片上传实现单文件行数 <= 800 行，防止巨型单体回归。
Future<void> main(List<String> args) async {
  final Directory repoRoot = _resolveRepoRoot();
  final List<String> violations = <String>[];

  _checkIoShimContract(repoRoot, violations);
  _checkLibFiles(repoRoot, violations);
  _checkPubspecDependencies(repoRoot, violations);
  _checkMultipartFileSizeLimit(repoRoot, violations);

  if (violations.isNotEmpty) {
    stderr.writeln('Architecture boundary check FAILED (${violations.length} violation(s)):');
    for (final String violation in violations) {
      stderr.writeln('  - $violation');
    }
    exitCode = 1;
    return;
  }

  stdout.writeln(
    'Architecture boundary check PASSED '
    '(zero unconditional dart:io, pure Dart/Wasm safe, layer & module limits verified).',
  );
}

const String _packageName = 'dart_aliyun_oss';

const Set<String> _allowedDartIoFiles = <String>{
  'lib/src/platform/io_shim_io.dart',
};

const Set<String> _forbiddenDirectLibraries = <String>{
  'dart:html',
  'dart:js',
  'dart:js_util',
  'dart:ffi',
};

const Map<String, Set<String>> _allowedLayerDependencies =
    <String, Set<String>>{
  'platform': <String>{'platform'},
  'config': <String>{'config'},
  'exceptions': <String>{'exceptions', 'platform', 'utils'},
  'utils': <String>{'utils', 'platform', 'exceptions'},
  'models': <String>{'models', 'platform', 'utils', 'config'},
  'interfaces': <String>{'interfaces', 'platform', 'models'},
  'strategy': <String>{'strategy', 'platform', 'config', 'interfaces', 'utils'},
  'client': <String>{
    'client',
    'platform',
    'config',
    'exceptions',
    'interfaces',
    'models',
    'strategy',
    'utils',
  },
};

const int _maxMultipartFileLines = 800;

final RegExp _directiveUriPattern = RegExp(
  r'''(?:^|\n)\s*(?:import|export)\s+['"]([^'"]+)['"]''',
);

Directory _resolveRepoRoot() {
  final File scriptFile = File.fromUri(Platform.script);
  final Directory parent = scriptFile.parent;
  if (parent.path.endsWith('${Platform.pathSeparator}tool') ||
      parent.path.endsWith('/tool')) {
    final Directory candidate = parent.parent;
    if (File('${candidate.path}/pubspec.yaml').existsSync()) {
      return candidate;
    }
  }
  return Directory.current;
}

void _checkIoShimContract(Directory repoRoot, List<String> violations) {
  final File shimFile = File('${repoRoot.path}/lib/src/platform/io_shim.dart');
  if (!shimFile.existsSync()) {
    violations.add('缺少平台条件路由文件 lib/src/platform/io_shim.dart');
    return;
  }
  final String shimContent = _stripComments(shimFile.readAsStringSync());
  if (!shimContent.contains('if (dart.library.js_interop)')) {
    violations.add(
      'lib/src/platform/io_shim.dart 缺少 `if (dart.library.js_interop)` 条件路由（Wasm 兼容必需）',
    );
  }
  if (!shimContent.contains('if (dart.library.html)')) {
    violations.add(
      'lib/src/platform/io_shim.dart 缺少 `if (dart.library.html)` 条件路由（Web 兼容必需）',
    );
  }

  final File stubFile =
      File('${repoRoot.path}/lib/src/platform/io_shim_stub.dart');
  if (!stubFile.existsSync()) {
    violations.add('缺少 Web/Wasm 平台桩文件 lib/src/platform/io_shim_stub.dart');
  } else {
    final String stubContent = _stripComments(stubFile.readAsStringSync());
    if (stubContent.contains('dart:io')) {
      violations.add('lib/src/platform/io_shim_stub.dart 严禁引用 dart:io');
    }
  }
}

void _checkLibFiles(Directory repoRoot, List<String> violations) {
  final Directory libDir = Directory('${repoRoot.path}/lib');
  if (!libDir.existsSync()) {
    violations.add('未找到 lib/ 目录');
    return;
  }

  final List<File> dartFiles = libDir
      .listSync(recursive: true)
      .whereType<File>()
      .where((File file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((File a, File b) => a.path.compareTo(b.path));

  for (final File file in dartFiles) {
    final String relativePath = _toPosixRelativePath(repoRoot, file);
    final String rawSource = file.readAsStringSync();
    final String cleanedSource = _stripComments(rawSource);
    final String? sourceLayer = _extractLayer(relativePath);

    for (final RegExpMatch match
        in _directiveUriPattern.allMatches(cleanedSource)) {
      final String uri = match.group(1)!;

      // 1. 校验 dart:io 白名单
      if (uri == 'dart:io' && !_allowedDartIoFiles.contains(relativePath)) {
        violations.add(
          '$relativePath 非法直接引入 dart:io（仅允许在 $_allowedDartIoFiles 中使用并通过 io_shim.dart 条件路由）',
        );
      }

      // 2. 校验受限平台库与 Flutter 依赖
      if (_forbiddenDirectLibraries.contains(uri)) {
        violations.add('$relativePath 引入了禁止直接依赖的平台受限库: $uri');
      }
      if (uri.startsWith('package:flutter/')) {
        violations.add('$relativePath 严禁引入 Flutter 依赖: $uri');
      }

      // 3. 校验分层依赖边界
      if (sourceLayer != null) {
        final String? targetLayer = _resolveTargetLayer(relativePath, uri);
        if (targetLayer != null) {
          final Set<String>? allowed = _allowedLayerDependencies[sourceLayer];
          if (allowed != null && !allowed.contains(targetLayer)) {
            violations.add(
              '分层边界违规: $relativePath (layer=$sourceLayer) 禁止依赖 $uri (layer=$targetLayer)',
            );
          }
        }
      }
    }
  }
}

void _checkPubspecDependencies(Directory repoRoot, List<String> violations) {
  final File pubspec = File('${repoRoot.path}/pubspec.yaml');
  if (!pubspec.existsSync()) {
    violations.add('缺少 pubspec.yaml');
    return;
  }

  final List<String> lines = pubspec.readAsLinesSync();
  bool inDependencies = false;
  for (final String line in lines) {
    final String trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) {
      continue;
    }
    if (!line.startsWith(' ')) {
      inDependencies = trimmed == 'dependencies:';
      continue;
    }
    if (inDependencies && line.startsWith('  ') && !line.startsWith('    ')) {
      final String depName = trimmed.split(':').first.trim();
      if (depName == 'flutter' || depName == 'flutter_web_plugins') {
        violations.add('pubspec.yaml 核心 dependencies 严禁引入 $depName');
      }
    }
  }
}

void _checkMultipartFileSizeLimit(Directory repoRoot, List<String> violations) {
  final Directory implDir = Directory('${repoRoot.path}/lib/src/client/impl');
  if (!implDir.existsSync()) {
    return;
  }

  final List<File> multipartFiles = implDir
      .listSync()
      .whereType<File>()
      .where(
        (File file) =>
            file.path.endsWith('.dart') &&
            file.uri.pathSegments.last.startsWith('multipart_upload_'),
      )
      .toList()
    ..sort((File a, File b) => a.path.compareTo(b.path));

  if (multipartFiles.isEmpty) {
    violations.add('未找到 multipart_upload_*.dart 实现文件');
    return;
  }

  for (final File file in multipartFiles) {
    final int lineCount = file.readAsLinesSync().length;
    if (lineCount > _maxMultipartFileLines) {
      final String relativePath = _toPosixRelativePath(repoRoot, file);
      violations.add(
        '$relativePath 行数为 $lineCount，超过单文件上限 $_maxMultipartFileLines 行',
      );
    }
  }
}

String _toPosixRelativePath(Directory root, File file) {
  final String rootPath = root.absolute.path.replaceAll('\\', '/');
  final String filePath = file.absolute.path.replaceAll('\\', '/');
  if (filePath.startsWith('$rootPath/')) {
    return filePath.substring(rootPath.length + 1);
  }
  return filePath;
}

String? _extractLayer(String posixRelativePath) {
  const String prefix = 'lib/src/';
  if (!posixRelativePath.startsWith(prefix)) {
    return null;
  }
  final String rest = posixRelativePath.substring(prefix.length);
  final int slashIndex = rest.indexOf('/');
  if (slashIndex <= 0) {
    return null;
  }
  return rest.substring(0, slashIndex);
}

String? _resolveTargetLayer(String sourceRelativePath, String directiveUri) {
  if (directiveUri.startsWith('dart:')) {
    return null;
  }
  if (directiveUri.startsWith('package:$_packageName/')) {
    final String internalPath =
        'lib/${directiveUri.substring('package:$_packageName/'.length)}';
    return _extractLayer(internalPath);
  }
  if (directiveUri.startsWith('package:')) {
    return null;
  }

  final List<String> baseSegments = sourceRelativePath.split('/')..removeLast();
  final List<String> targetSegments = List<String>.from(baseSegments);
  for (final String segment in directiveUri.split('/')) {
    if (segment.isEmpty || segment == '.') {
      continue;
    }
    if (segment == '..') {
      if (targetSegments.isNotEmpty) {
        targetSegments.removeLast();
      }
    } else {
      targetSegments.add(segment);
    }
  }
  return _extractLayer(targetSegments.join('/'));
}

String _stripComments(String source) {
  final String withoutBlockComments = source.replaceAll(
    RegExp(r'/\*[\s\S]*?\*/'),
    '',
  );
  return withoutBlockComments.replaceAll(
    RegExp(r'//[^\n]*'),
    '',
  );
}
