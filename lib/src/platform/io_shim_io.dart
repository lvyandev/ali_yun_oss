import 'dart:io' as io;

export 'dart:io' show File, FileStat, RandomAccessFile;

/// 判断错误是否为 `dart:io` 的 [io.FileSystemException]。
bool isFileSystemException(Object error) => error is io.FileSystemException;
