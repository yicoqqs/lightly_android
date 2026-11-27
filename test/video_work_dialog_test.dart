import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/bilibili_video.dart';
import 'package:lightly_android/bilibili_video_dialog.dart';
import 'package:lightly_android/douyin_video.dart';
import 'package:lightly_android/douyin_video_dialog.dart';
import 'package:lightly_android/video_download_dialog.dart';

class _FixtureHttp extends HttpOverrides {
  _FixtureHttp(this.reply);

  final Object Function(Uri, Map<String, Object>) reply;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FixtureClient(reply);
}

class _FixtureClient extends Fake implements HttpClient {
  _FixtureClient(this.reply);

  final Object Function(Uri, Map<String, Object>) reply;

  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FixtureRequest(url, reply);

  @override
  void close({bool force = false}) {}
}

class _FixtureRequest extends Fake implements HttpClientRequest {
  _FixtureRequest(this.url, this.reply);

  final Uri url;
  final Object Function(Uri, Map<String, Object>) reply;

  @override
  final _FixtureHeaders headers = _FixtureHeaders();

  @override
  set followRedirects(bool value) {}

  @override
  Future<HttpClientResponse> close() async =>
      _FixtureResponse(utf8.encode(jsonEncode(reply(url, headers.values))));
}

class _FixtureHeaders extends Fake implements HttpHeaders {
  final values = <String, Object>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value;
  }
}

class _FixtureResponse extends Stream<List<int>> implements HttpClientResponse {
  _FixtureResponse(this.body);

  final List<int> body;

  @override
  int get statusCode => 200;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(body).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const douyin = MethodChannel('clear_download/douyin');

  tearDown(() {
    messenger.setMockMethodCallHandler(androidQuarkLogin, null);
    messenger.setMockMethodCallHandler(douyin, null);
  });

  Future<Completer<VideoSelection?>> open(
    WidgetTester tester,
    Widget dialog,
  ) async {
    final result = Completer<VideoSelection?>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result.complete(
                await showDialog<VideoSelection>(
                  context: context,
                  builder: (_) => dialog,
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    return result;
  }

  Future<void> choose(
    WidgetTester tester,
    String quality, {
    String action = '下载视频',
  }) async {
    await tester.tap(find.byType(VideoQualityField));
    await tester.pumpAndSettle();
    await tester.tap(find.text(quality).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Bilibili validates a browser session and returns the selected DASH tracks',
    (tester) async {
      final requests = <Uri>[];
      messenger.setMockMethodCallHandler(androidQuarkLogin, (call) async {
        expect(call.method, 'bilibiliWebSession');
        return 'SESSDATA=fixture';
      });
      await HttpOverrides.runWithHttpOverrides(
        () async {
          final result = await open(
            tester,
            BilibiliVideoDialog(
              link: BilibiliLink.parse(
                'https://www.bilibili.com/video/BV1GJ411x7h7/',
              )!,
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('已登录 · 测试账号'), findsOneWidget);
          await choose(tester, '720P');
          expect(await result.future, (
            title: 'B 站样片',
            url: Uri.parse('https://cdn.bilivideo.com/video-720.m4s'),
            audioUrl: Uri.parse('https://cdn.bilivideo.com/audio.m4s'),
          ));
          expect(requests.first.path, '/x/web-interface/nav');
          expect(requests.last.queryParameters['qn'], '64');
          expect(requests.last.queryParameters['fnval'], '4048');
        },
        _FixtureHttp((uri, headers) {
          expect(uri.host, 'api.bilibili.com');
          expect(headers[HttpHeaders.cookieHeader], 'SESSDATA=fixture');
          requests.add(uri);
          return {
            'code': 0,
            'data': switch (uri.path) {
              '/x/web-interface/nav' => {'isLogin': true, 'uname': '测试账号'},
              '/x/web-interface/view' => {
                'bvid': 'BV1GJ411x7h7',
                'title': 'B 站样片',
                'pages': [
                  {'cid': 123, 'page': 1, 'part': '样片'},
                ],
              },
              '/x/player/playurl' => {
                'dash': {
                  'video': [
                    {
                      'id': 80,
                      'baseUrl': 'https://cdn.bilivideo.com/video-1080.m4s',
                    },
                    {
                      'id': 64,
                      'baseUrl': 'https://cdn.bilivideo.com/video-720.m4s',
                    },
                  ],
                  'audio': [
                    {'baseUrl': 'https://cdn.bilivideo.com/audio.m4s'},
                  ],
                },
              },
              _ => throw StateError('Unexpected Bilibili request: ${uri.path}'),
            },
          };
        }),
      );
    },
  );

  testWidgets(
    'Bilibili casting selects the current part and a combined stream',
    (tester) async {
      final mediaRequests = <Uri>[];
      messenger.setMockMethodCallHandler(androidQuarkLogin, (call) async {
        expect(call.method, 'bilibiliWebSession');
        return 'SESSDATA=fixture';
      });
      await HttpOverrides.runWithHttpOverrides(
        () async {
          final result = await open(
            tester,
            BilibiliVideoDialog(
              link: BilibiliLink.parse(
                'https://www.bilibili.com/video/BV1GJ411x7h7/?p=2',
              )!,
              forCasting: true,
            ),
          );
          await tester.pumpAndSettle();
          await choose(tester, '720P', action: '开始投屏');
          expect(await result.future, (
            title: '投屏样片 - P2 第二集',
            url: Uri.parse('https://cdn.bilivideo.com/video-64.mp4'),
            audioUrl: null,
          ));
          expect(mediaRequests, hasLength(2));
          for (final request in mediaRequests) {
            expect(request.queryParameters['cid'], '222');
            expect(request.queryParameters['fnval'], '1');
          }
        },
        _FixtureHttp((uri, headers) {
          final data = switch (uri.path) {
            '/x/web-interface/nav' => {'isLogin': true, 'uname': '测试账号'},
            '/x/web-interface/view' => {
              'bvid': 'BV1GJ411x7h7',
              'title': '投屏样片',
              'pages': [
                {'cid': 111, 'part': '第一集'},
                {'cid': 222, 'part': '第二集'},
              ],
            },
            '/x/player/playurl' => _combinedStream(uri, mediaRequests),
            _ => throw StateError('Unexpected Bilibili request: ${uri.path}'),
          };
          return {'code': 0, 'data': data};
        }),
      );
    },
  );

  testWidgets('Douyin rechecks sign-in and applies the chosen resolution', (
    tester,
  ) async {
    var signedIn = false;
    var resolves = 0;
    messenger.setMockMethodCallHandler(androidQuarkLogin, (call) async {
      if (call.method == 'openDouyin') signedIn = true;
      return signedIn;
    });
    messenger.setMockMethodCallHandler(douyin, (call) async {
      if (call.method != 'resolve') return null;
      resolves++;
      return jsonEncode({
        'title': '抖音样片',
        'options': [
          {
            'url': 'https://v3-web.douyinvod.com/1080.mp4',
            'width': 1080,
            'height': 1920,
          },
          {
            'url': 'https://v3-web.douyinvod.com/720.mp4',
            'width': 720,
            'height': 1280,
          },
        ],
      });
    });
    final result = await open(
      tester,
      DouyinVideoDialog(
        link: DouyinLink.parse(
          'https://www.douyin.com/video/7706444912656534810',
        )!,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('未登录'), findsOneWidget);
    await tester.tap(find.text('登录抖音'));
    await tester.pumpAndSettle();
    expect(find.text('已登录'), findsOneWidget);
    await choose(tester, '720P（720 × 1280）');
    expect(
      (await result.future)?.url.toString(),
      'https://v3-web.douyinvod.com/720.mp4',
    );
    expect(resolves, 2);
  });
}

Map<String, Object> _combinedStream(Uri uri, List<Uri> requests) {
  requests.add(uri);
  final quality = uri.queryParameters['qn'] == '64' ? 64 : 80;
  return {
    'quality': quality,
    'accept_quality': [80, 64],
    'durl': [
      {'url': 'https://cdn.bilivideo.com/video-$quality.mp4'},
    ],
  };
}
