import 'package:xml/xml.dart';

/// 阿里云 OSS XML 响应解析辅助工具。
///
/// 统一使用 `package:xml` 解析服务端 XML，自动支持 XML 实体解码、换行缩进、
/// 自闭合标签及带默认 `xmlns` 命名空间的响应节点，替代脆弱的正则匹配。
class OSSXmlUtils {
  OSSXmlUtils._();

  /// 解析完整 XML 文档，遇到语法错误时统一抛出 [FormatException]。
  static XmlDocument parseDocument(String xmlString) {
    try {
      return XmlDocument.parse(xmlString);
    } on XmlException catch (e) {
      throw FormatException('Invalid XML format: ${e.message}');
    }
  }

  /// 解析单个 XML 片段为目标元素。
  ///
  /// 同时兼容两种输入：
  /// 1. 已包裹外层标签的完整元素，如 `<Part><ETag>...</ETag></Part>`；
  /// 2. 仅包含子标签的内部片段，如 `<ETag>...</ETag><PartNumber>1</PartNumber>`。
  static XmlElement parseFragmentElement(
    String xmlFragment,
    String wrapperTag,
  ) {
    final XmlDocument document = parseDocument(
      '<$wrapperTag>$xmlFragment</$wrapperTag>',
    );
    final XmlElement root = document.rootElement;
    final List<XmlElement> childElements = root.childElements.toList();
    if (childElements.length == 1 &&
        childElements.first.name.local == wrapperTag) {
      return childElements.first;
    }
    return root;
  }

  /// 读取直接子元素的文本内容（忽略 XML 命名空间差异）。
  ///
  /// 当 [treatEmptyAsNull] 为 `true` 时，空标签（`<Tag/>` 或 `<Tag></Tag>`）
  /// 返回 `null`；为 `false` 时，存在该标签即返回其 `innerText`（可能为空串）。
  static String? readChildText(
    XmlElement element,
    String tagName, {
    bool treatEmptyAsNull = false,
  }) {
    XmlElement? child;
    for (final XmlElement candidate in element.childElements) {
      if (candidate.name.local == tagName) {
        child = candidate;
        break;
      }
    }
    if (child == null) {
      return null;
    }
    final String text = child.innerText;
    if (treatEmptyAsNull && text.isEmpty) {
      return null;
    }
    return text;
  }

  /// 查找所有指定本地名的直接子元素（忽略 XML 命名空间差异）。
  static Iterable<XmlElement> findChildElements(
    XmlElement element,
    String tagName,
  ) {
    return element.childElements.where(
      (XmlElement candidate) => candidate.name.local == tagName,
    );
  }

  /// 从 OSS 错误响应 XML 中安全提取 `<Error><Code>...</Code></Error>` 错误码。
  ///
  /// 非 XML 响应或非 OSS Error 报文返回 `null`，不抛出异常。
  static String? extractErrorCode(String responseBody) {
    if (responseBody.trim().isEmpty) {
      return null;
    }
    try {
      final XmlDocument document = XmlDocument.parse(responseBody);
      final XmlElement root = document.rootElement;
      if (root.name.local != 'Error') {
        return null;
      }
      return readChildText(root, 'Code', treatEmptyAsNull: true);
    } on XmlException {
      return null;
    }
  }
}
