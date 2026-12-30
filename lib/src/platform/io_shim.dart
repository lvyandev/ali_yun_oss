import 'io_shim_io.dart'
    if (dart.library.js_interop) 'io_shim_stub.dart'
    if (dart.library.html) 'io_shim_stub.dart' as platform;

export 'io_shim_io.dart'
    if (dart.library.js_interop) 'io_shim_stub.dart'
    if (dart.library.html) 'io_shim_stub.dart'
    show File, FileStat, RandomAccessFile, isFileSystemException;

/// 仅用于单元测试覆盖当前 Web 环境判定，生产代码应保持为 `null`。
bool? debugOverrideIsWeb;

/// 当前是否运行在 Web / Wasm 浏览器环境。
bool get isWeb => debugOverrideIsWeb ?? platform.isWebPlatform;
