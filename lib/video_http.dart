import 'dart:io';

import 'browser_navigation.dart';
import 'app_language.dart';

/// Keeps the originating player's headers when a media CDN redirects.
Future<({Uri url, HttpClientResponse response})> requestVideo(
  HttpClient client,
  Uri url, {
  String method = 'GET',
  String? referer,
  String? userAgent,
  String? range,
  required Duration timeout,
}) async {
  for (var redirects = 0; redirects <= 5; redirects++) {
    final request = await client.openUrl(method, url);
    request.followRedirects = false;
    if (referer != null && referer.isNotEmpty) {
      request.headers.set(HttpHeaders.refererHeader, referer);
    }
    if (userAgent != null && userAgent.isNotEmpty) {
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    }
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close().timeout(timeout);
    final location = response.headers.value(HttpHeaders.locationHeader);
    if (!response.isRedirect || location == null) {
      return (url: url, response: response);
    }
    await response.drain<void>().timeout(timeout);
    final next = browserWebAddress(url.resolve(location).toString());
    if (next == null) throw FormatException(appText('视频重定向地址无效'));
    url = next;
  }
  throw FormatException(appText('视频重定向次数过多'));
}
