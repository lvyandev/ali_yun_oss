/// 当前编译目标是否为 Web / Wasm 浏览器环境。
const bool isWebPlatform = true;

/// Web / WASM 平台的本地文件类型占位桩。
///
/// 保持 [IOSSService] 在全平台上的 API 签名一致；在非 IO 平台调用
/// 依赖本地文件系统的方法时会抛出明确的 [UnsupportedError]，提示改用
/// `putObjectFromBytes` / `putObjectFromString` / `multipartUploadFromBytes` 等内存接口。
abstract class File {
  String get path;

  bool existsSync();

  Future<bool> exists();

  int lengthSync();

  Future<int> length();

  FileStat statSync();

  Future<FileStat> stat();

  Stream<List<int>> openRead([int? start, int? end]);

  Future<RandomAccessFile> open();
}

/// Web / WASM 平台的 [FileStat] 占位桩。
abstract class FileStat {
  int get size;

  DateTime get modified;
}

/// Web / WASM 平台的 [RandomAccessFile] 占位桩。
abstract class RandomAccessFile {
  Future<RandomAccessFile> setPosition(int position);

  Future<int> readInto(List<int> buffer, [int start = 0, int? end]);

  Future<void> close();
}

/// 在非 IO 平台上不存在 `dart:io` 的 `FileSystemException`，始终返回 `false`。
bool isFileSystemException(Object error) => false;
