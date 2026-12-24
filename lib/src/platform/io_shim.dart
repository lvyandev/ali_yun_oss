export 'io_shim_io.dart'
    if (dart.library.js_interop) 'io_shim_stub.dart'
    if (dart.library.html) 'io_shim_stub.dart';
