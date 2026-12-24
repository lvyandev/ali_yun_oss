# 更新日志

[English](CHANGELOG.md) | [中文](CHANGELOG_zh.md)

## 1.5.0 - 2026-12-24

- **Web/WASM 跨平台支持**：通过条件导出（`io_shim_io.dart` 默认 / `if (dart.library.js_interop) io_shim_stub.dart`）隔离 `dart:io`，新增纯 Dart `DateFormatter.formatHttpDate` 替代 `HttpDate.format`。
- **XML 解析全面重构**：使用 `package:xml`（`xml_utils.dart`）替换全部 7 处正则解析，支持 XML 实体与命名空间并修复 `ListMultipartUploadsResult` 多 `<CommonPrefixes>` 漏解析问题。
- **流式分片与 Dio 隔离修复**：修复空 `params` 丢失取消令牌与进度回调；`_uploadPartStreaming` 改为 `async*` 流式生成器并确保 `try/finally` 关闭句柄；外部传入 `Dio` 时派生独立实例避免污染宿主拦截器，`dispose()` 仅清理匹配自身的 `_defaultInstance`。
- 新增 `test/wave1_fixes_regression_test.dart` 与 `test/wave2_web_and_xml_test.dart`。

## 1.4.4 - 2026-12-14

- 在 `OSSClient` 初始化时实际挂载 `config.interceptors` 自定义拦截器列表。
- 为 `OSSLogInterceptor` 与 `OSSException.toString()` 新增预签名 Query 参数（`Signature`、`x-oss-security-token`、`OSSAccessKeyId`、`x-oss-credential` 等）及 `x-oss-security-token` 请求头脱敏；修复 `OSSConfig.toString()` 短密钥掩码越界。
- 修复 `OSSRequestManager.getToken()` 误复用已取消令牌、分片失败清理复用已取消 `CancelToken`、流关闭/取消竞态，以及断点续传 `checkpoint` 并发写入加 `Lock` 保护。
- 修复 `AliOssV1SignUtils` 补充 `versionId` 子资源签名、`AliOssV4SignUtils` 大小写不敏感提取默认签名头与 `InitiateMultipartUploadImpl` 的安全类型转换。
- 新增 `test/ali_yun_oss_fixes_regression_test.dart` 回归测试。

## 1.4.3 - 2026-10-08

- 排除 Pub 包中的 `build/` 构建产物，修正 1.4.2 意外携带测试缓存的问题，运行时代码不变。

## 1.4.2 - 2026-10-07

- 等待上传和拦截器异步请求完成后再处理成功/失败，保证上传异常及取消能够正确透传和清理状态。
- 增加上传失败、取消与状态释放回归。

## 1.4.1

### 🐛 修复
- 修复 Dart 3.13 严格类型推断下 `multipart_upload_impl.dart` 中跨 `await` 丢失流控制器非空类型提升的问题。

## 1.4.0

### ✨ 增强
- 为 `OSSClient` 新增真正的多实例支持，可在同一应用中为不同 Bucket、Region、自定义域名或凭证创建独立客户端。
- 新增推荐写法 `OSSClient(config)`，同时保留 `OSSClient.init(config)` 作为旧代码兼容入口。
- 继续保留 `OSSClient.instance` 作为兼容默认实例，指向最近一次通过 `OSSClient.init(config)` 创建的客户端。
- 新增 `OSSClient.dispose()`，用于取消当前客户端管理的请求，并释放 SDK 内部创建的 HTTP 资源。

### 🧪 测试
- 新增多客户端隔离回归测试，覆盖签名隔离、默认实例兼容、请求管理器隔离和 `dispose()` 行为。

### 📚 文档
- 更新中英文 README 示例，推荐使用显式 `OSSClient(config)` 客户端实例。

### 🔄 兼容性
- 对于只初始化一次并使用返回客户端或 `OSSClient.instance` 的旧项目保持兼容。
- 行为说明：重复调用 `OSSClient.init(config)` 现在会创建独立客户端，并将 `OSSClient.instance` 更新为最近一次创建的客户端，不再因 `LateInitializationError` 失败。

## 1.3.1

### 📦 依赖
- 将 `xml` 依赖约束放宽为 `>=6.6.1 <8.0.0`，允许仍解析到 `xml` 6.x 的项目使用本包，同时继续兼容 `xml` 7.x。

### 🔄 兼容性
- 向后兼容：仅调整依赖约束，不包含 API 或行为变更。

## 1.3.0

### 🐛 修复
- 修复包含空格、加号、括号和非 ASCII 字符的对象键在 OSS V1/V4 签名 URL 与请求签名中验签失败的问题。
- 修复 V4 规范查询字符串排序逻辑，改为按 OSS UriEncode 后的结果排序，与阿里云 OSS 服务端验签规则一致。
- 修复 V1 CanonicalizedResource 生成逻辑，仅将 OSS 子资源和响应头覆盖参数纳入签名。
- 修复对象列举等 Bucket 根路径请求的签名资源路径。
- 修复 `getObjectMeta` 请求方法，统一使用 `HEAD`。
- 修复分片上传时分片字节数据的流式发送方式。
- 修复签名过程中原地修改 `OSSRequestParams.queryParameters` 或直接传入 query map 的副作用。

### ✨ 增强
- 新增共享 OSS UriEncode 处理，用于请求 URL 构造和签名计算。
- 从公共 models barrel 导出 `ListBucketResultV2` 和 `ObjectMeta`。
- 新增签名编码、Bucket 根路径签名和 query 参数不可变性的回归测试。
- 新增显式环境变量开关控制的真实 OSS 集成测试，不读取本机凭证文件。

### 📦 依赖
- 更新 `crypto` 到 `^3.0.7`、`dio` 到 `^5.9.2`、`xml` 到 `^7.0.1`、`lints` 到 `^6.1.0`、`test` 到 `^1.31.1`。

### 🔄 兼容性
- 向后兼容：修复签名正确性与 URL 编码行为，不包含破坏性 API 变更。

## 1.2.3

### ✨ 增强
- 日志拦截器：默认启用“分组输出”，一次请求/响应/错误仅打印一条多行日志，显著降噪。
- 新增参数 `groupPrint`（默认 true），设置 `groupPrint: false` 可回退为逐行输出。
- 默认 `maxLogLength` 从 500 提升到 4000，减少日志内容被截断的情况。
- 继续保留敏感头脱敏与二进制体仅打印长度的策略。
- 默认日志方法恢复为 `print`。

### 🔄 兼容性
- 向后兼容：仅新增/默认行为调整，无破坏性变更。

## 1.2.2

### 🐛 修复
- 修复：使用 STS 的 V4 头部签名请求返回 403 的问题。
  - 头部签名路径显式将 `host` 加入签名（AdditionalHeaders）。
  - 当存在 STS 时，确保 `x-oss-security-token` 参与签名。
  - 规范化阶段自动包含所有存在的 `x-oss-*`、`content-type`、`content-md5`，与阿里云文档一致。
  - 关联修复：#6。

### 🔄 兼容性
- 向后兼容：仅行为收敛与规范化，不包含破坏性变更。

### 📚 文档
- 参考：阿里云文档《在URL中包含V4签名》。

## 1.2.1

### ✨ 功能增强
- 新增：删除对象 API 实现（`deleteObject`）。
- 新增：对象列举 V2（`listObjectsV2`），支持分页、前缀、分隔符等；新增结果模型 `ListBucketResultV2`。
- 新增：对象元数据模型 `ObjectMeta`，完善对象信息解析能力。
- 新增：`Service` 接口与错误类型扩展，统一服务能力与异常表达。
- 改进：下载对象实现（`getObject`）更完善，健壮性提升。
- 示例：更新 `example/example.dart` 展示上述能力。

### 🔄 兼容性
- 向后兼容：仅新增能力，无破坏性变更。

### 📚 文档
- 更新中文更新日志，记录 1.2.1 版本内容。

## 1.2.0

### ✨ 主要新功能

#### 🌐 自定义域名(CNAME)支持
- **企业级域名定制化**：完整支持自定义域名(CNAME)配置功能
  - 在 `OSSConfig` 类中添加 `cname` 参数，实现无缝自定义域名集成
  - 增强 `buildOssUri` 方法，自动选择合适的域名格式
  - V1 和 V4 签名算法完整支持自定义域名
  - 签名URL生成完全兼容自定义域名配置
  - 解决 **GitHub Issue #3**：【功能请求】支持一下自定义域名

#### 🔧 高级查询参数支持
- **灵活的URL查询参数处理**：增强V4签名URL，支持自定义查询参数
  - 添加 `queryParameters` 支持，满足图片处理等高级OSS功能需求
  - 示例：`?x-oss-process=image/resize,l_100` 用于图片变换处理
  - 内置参数冲突检测，防止与OSS保留参数冲突
  - 为V1签名添加等效功能，保持API一致性
  - 全面的参数验证和错误处理，确保参数安全性
  - 解决 **GitHub Issue #5**：【功能请求】url请求的v4签名增加自定义queryParams

### 🛠️ 技术实现

#### 自定义域名架构
- **向后兼容设计**：默认 `cname=false` 保持现有行为不变
- **灵活的URI构造**：根据配置智能选择域名格式
- **完整签名支持**：V1和V4算法无缝处理自定义域名
- **企业就绪**：完美适配品牌一致性和企业级需求

#### 查询参数增强
- **类型安全的参数处理**：强大的验证机制防止配置冲突
- **全面测试覆盖**：所有参数组合的完整测试覆盖
- **开发者友好的API**：直观的参数传递和清晰的错误提示
- **性能优化**：高效的参数处理，无额外性能开销

### 📚 文档和示例
- **完整的CNAME文档**：中英文README中的详细设置指南
- **专门的示例程序**：
  - `example/cname_demo.dart` - 完整的CNAME功能演示
  - `example/query_params_example.dart` - 高级查询参数使用示例
- **集成主示例**：增强的 `example/example.dart` 包含新功能演示
- **全面的代码注释**：所有新功能的详细内联文档

### 🧪 测试和质量保证
- **广泛的测试覆盖**：
  - `test/cname_test.dart` - 完整的CNAME功能测试
  - `test/query_params_test.dart` - 全面的查询参数验证测试
- **向后兼容性验证**：所有现有功能保持不变
- **跨平台测试**：在多个Dart/Flutter环境中验证
- **性能基准测试**：确保新功能不会导致性能回退

### 🔄 迁移和兼容性
- **零破坏性变更**：现有代码无需修改即可继续工作
- **可选功能采用**：新功能采用选择性启用，保持稳定性
- **清晰的升级路径**：简单的配置更改即可启用新功能
- **生产就绪**：经过充分测试，适合企业部署场景

## 1.1.0

### ✨ 主要新功能

#### 🔐 动态凭证管理
- **动态 AccessKey/Secret/STS 令牌支持**：增强 `OSSConfig` 以支持动态凭证获取
  - 添加 `accessKeyIdProvider`、`accessKeySecretProvider` 和 `securityTokenProvider` 函数
  - 支持自动 STS 令牌刷新，无需重新初始化客户端
  - 通过 `OSSConfig.static()` 保持与静态凭证配置的向后兼容性
  - 非常适合需要自动凭证轮换的生产环境

#### 📤 扩展上传方法
- **多类型上传支持**：为不同数据类型添加便利的上传方法
  - `putObjectFromString()` - 上传字符串内容，自动 UTF-8 编码
  - `putObjectFromBytes()` - 直接上传字节数组数据
  - 保持与现有 `putObject()` 文件上传的完全兼容性
  - 作为扩展方法在实现类中实现，保持接口清洁

### 📚 文档和示例
- **增强 STS 文档**：提供静态和动态 STS 令牌管理的完整示例
- **全面示例**：在 `example.dart` 中添加所有上传类型的示例
- **README 同步**：确保中英文版本完全对应

### 🧪 测试和质量
- **全面测试覆盖**：为新功能添加了广泛的单元测试
- **所有测试通过**：21/21 测试通过，包括新的多类型上传测试
- **签名兼容性**：验证了与 V1 和 V4 签名算法的兼容性

## 1.0.4

### 错误修复
- 🐛 修复 `createSignedHeaders` 方法中的类型不匹配问题
- 🔨 改进头部 content-type 提取逻辑，避免运行时类型错误

## 1.0.3

### 代码重构和接口改进
- ✨ 版本升级至 1.0.3
- 🔨 优化 createSignedHeaders 方法

## 1.0.2

### 代码重构和接口改进
- 在 OSSRequestParams 类中添加 queryParameters 参数，统一查询参数处理
- 将 URI 构建逻辑重构为专用的 buildOssUri 方法
- 使用 jsonEncode 改进复杂查询参数类型的处理
- 更新所有实现类，使用统一的查询参数方式
- 移除实现类中冗余的 URI 构建代码
- 优化 createSignedHeaders 方法，移除 uri 参数并添加 queryParameters 支持

### 错误修复
- 更新包元数据中的仓库链接

## 1.0.1

### 接口改进
- 统一进度回调参数，将所有回调移至 OSSRequestParams 类中
- 在 OSSRequestParams 类中添加 onSendProgress 参数
- 移除各方法中独立的 onSendProgress/onProgress 参数
- 更新所有网络请求，使用统一的进度回调方式
- 更新示例代码，使用新的参数传递方式
- 简化进度显示格式

### 包可发现性优化
- 改进包元数据，提高在 pub.dev 上的可发现性
- 更新包描述和关键词
- 添加正确的许可证引用

### OSS签名改进
- 修复V1和V4签名URL生成问题，确保与阿里云API兼容
- 添加签名版本选择功能，支持在所有示例方法中选择V1或V4签名
- 优化代码结构，将签名URL实现移至独立文件
- 添加DateFormatter工具类，统一日期格式处理

## 1.0.0

- 初始版本发布
- 支持文件的上传和下载
- 支持大文件的分片上传
- 支持上传和下载进度监控
- 支持分片上传的管理操作（列出、终止等）
- 支持V1和V4两种签名算法
