import 'app_language.dart';

const browserTabLimit = 12;

Uri? browserWebAddress(String? value) {
  final uri = value == null ? null : Uri.tryParse(value);
  return uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

enum BrowserSearchEngine {
  baidu('百度', 'www.baidu.com', '/s', 'wd'),
  wikipedia('维基百科', 'zh.wikipedia.org', '/wiki/Special:Search', 'search'),
  bing('Bing', 'www.bing.com', '/search', 'q'),
  duckDuckGo('DuckDuckGo', 'duckduckgo.com', '/', 'q'),
  google('Google', 'www.google.com', '/search', 'q'),
  perplexity('Perplexity', 'www.perplexity.ai', '/search', 'q');

  const BrowserSearchEngine(this._label, this._host, this._path, this._query);

  final String _label;
  String get label => appText(_label);
  final String _host;
  final String _path;
  final String _query;

  static BrowserSearchEngine restore(Object? value) =>
      values.where((engine) => engine.name == value).firstOrNull ?? bing;

  Uri search(String keywords) => Uri.https(_host, _path, {_query: keywords});
}

Uri? resolveBrowserInput(
  String input, {
  BrowserSearchEngine engine = BrowserSearchEngine.bing,
}) {
  final value = input.trim();
  if (value.isEmpty) return null;
  final explicit = browserWebAddress(value);
  if (explicit != null) return explicit;
  if (!value.contains(RegExp(r'\s|://'))) {
    final inferred = browserWebAddress('https://$value');
    if (inferred != null &&
        (inferred.host.contains('.') || inferred.host == 'localhost')) {
      return inferred;
    }
  }
  return engine.search(value);
}
