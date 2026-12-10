import "package:html/dom.dart" as dom;
import "package:html/parser.dart" as htmlp;
import "package:xml/xml.dart" as xml;
import "package:xml/xpath.dart";

/// XPath / CSS 双通道网页解析引擎。
///
/// 设计参考 Kazumi: 每个上游源一份解析规则 (xpath 路径 / css 选择器),
/// 抓取层只负责拿 HTML, 结构化统一走这里, 源失效时只改规则不改代码。
///
/// 用法:
///   final doc = ParserEngine.parse(html);
///   doc.xpathText("//div[@class='title']/a");
///   doc.cssAll(".card img").map((e) => e.attributes["src"]);
class ParserEngine {
  ParserEngine._(this._doc);
  final dom.Document _doc;
  xml.XmlDocument? _xmlDoc;
  bool _xmlTried = false;

  static ParserEngine parse(String html) => ParserEngine._(htmlp.parse(html));

  /// XML 树用于 XPath 通道; 对非良构 HTML 解析失败时静默回退 (调用方可用 CSS 规则兜底)
  xml.XmlDocument? get _xpathDoc {
    if (!_xmlTried) {
      _xmlTried = true;
      try {
        _xmlDoc = xml.XmlDocument.parse(_doc.outerHtml ?? "");
      } catch (_) {
        _xmlDoc = null;
      }
    }
    return _xmlDoc;
  }

  /// XPath 查询, 返回原始节点 (元素 / 属性 / 文本)
  List<xml.XmlNode> xpathAll(String path) {
    final doc = _xpathDoc;
    if (doc == null) return const [];
    try {
      return doc.xpath(path).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  /// 取首个命中节点的文本: 属性取 value, 元素/文本取拼接文本
  String? xpathText(String path) {
    final nodes = xpathAll(path);
    if (nodes.isEmpty) return null;
    final n = nodes.first;
    final v = switch (n) {
      xml.XmlAttribute() => n.value,
      xml.XmlElement() => n.innerText,
      xml.XmlText() => n.value,
      _ => n.toString(),
    };
    final t = v.trim();
    return t.isEmpty ? null : t;
  }

  /// 取命中节点的全部文本 (列表场景)
  List<String> xpathTexts(String path) => xpathAll(path)
      .map((n) => switch (n) {
            xml.XmlAttribute() => n.value,
            xml.XmlElement() => n.innerText,
            xml.XmlText() => n.value,
            _ => n.toString(),
          })
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);

  List<dom.Element> cssAll(String selector) => _doc.querySelectorAll(selector);

  String? cssText(String selector) => _doc.querySelector(selector)?.text.trim();

  String? cssAttr(String selector, String attr) =>
      _doc.querySelector(selector)?.attributes[attr];
}
