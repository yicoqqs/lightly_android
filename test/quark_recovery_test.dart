import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/cloud_share.dart';
import 'package:lightly_android/download_engine.dart';
import 'package:lightly_android/download_settings.dart';
import 'package:lightly_android/main.dart';
import 'package:lightly_android/quark_recovery.dart';
import 'package:lightly_android/quark_share.dart';
import 'package:lightly_android/task_history.dart';

class _ShareClient extends QuarkShareClient {
  final requested = <String>[];

  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async {
    requested.add(directory);
    if (directory == '0') {
      return [
        const QuarkShareEntry(
          id: 'folder',
          name: 'folder',
          isDirectory: true,
          size: 0,
          token: '',
        ),
      ];
    }
    return [
      for (final id in ['one', 'two'])
        QuarkShareEntry(
          id: id,
          name: '$id.mkv',
          isDirectory: false,
          size: 42,
          token: 'new-$id',
          parentId: directory,
        ),
    ];
  }
}

class _FixtureHttpOverrides extends HttpOverrides {
  _FixtureHttpOverrides(this.origin);

  final Uri origin;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FixtureHttpClient(super.createHttpClient(context), origin);
}

class _FixtureHttpClient implements HttpClient {
  _FixtureHttpClient(this._client, this.origin);

  final HttpClient _client;
  final Uri origin;

  @override
  set connectionTimeout(Duration? timeout) =>
      _client.connectionTimeout = timeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    expect(url.host, 'drive-pc.quark.cn');
    return _client.openUrl(
      method,
      origin.replace(path: url.path, query: url.query),
    );
  }

  @override
  void close({bool force = false}) => _client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ReplacementEngine extends DownloadEngine {
  final submissions = <(String, int, String, String, String)>[];
  final newFiles = <String>[];
  final directResumes = <String>{};

  @override
  Future<void> ensureReady() async {}

  @override
  Future<void> setDownloadTaskLimit(int value) async {}

  @override
  Future<void> setHttpDownloadLimit(int value) async {}

  @override
  Future<List<Map<String, dynamic>>> pending() async => [];

  @override
  Future<String?> quarkAccount() async => null;

  @override
  Future<String?> quarkPreviewCookie() async => null;

  @override
  Future<Map<String, dynamic>> status(String gid) async {
    final resumed = submissions.any((row) => row.$1 == gid);
    final verifying = resumed && !directResumes.contains(gid);
    return {
      'status': resumed
          ? 'active'
          : gid.startsWith('http-added-')
          ? 'waiting'
          : 'error',
      'totalLength': 42,
      'completedLength': 21,
      if (verifying) ...{
        'verifyingSource': true,
        'canSkipSourceVerification': true,
        'verifiedSourceBytes': 7,
      } else
        'errorMessage': 'file not found',
    };
  }

  @override
  Future<QuarkRecoveryInfo> quarkRecoveryInfo(String gid) async => (
    source: 'https://pan.quark.cn/s/old',
    revision: 7,
    id: gid == 'http-a' ? 'stable' : gid,
    name: '$gid.mkv',
    size: 42,
    directory: null,
  );

  @override
  Future<void> recoverQuarkShareFile(
    String gid,
    int revision,
    String source,
    QuarkShareSession session,
    QuarkShareEntry file, {
    bool skipContentVerification = false,
  }) async {
    submissions.add((gid, revision, source, session.token, file.id));
    if (skipContentVerification) directResumes.add(gid);
  }

  @override
  Future<bool> skipQuarkSourceVerification(String gid) async =>
      directResumes.add(gid);

  @override
  Future<String> addQuarkFile(
    String source, {
    required String directory,
    required int connections,
    required QuarkShareSession? session,
    required QuarkShareEntry file,
  }) async {
    newFiles.add(file.id);
    return 'http-added-${file.id}';
  }
}

void main() {
  test(
    'a batch reopens a share once and matches legacy tasks by file ID',
    () async {
      final share = CloudShare.parse('https://pan.quark.cn/s/abcdef')!;
      final client = _ShareClient();
      var opened = 0;
      final batch = QuarkRecoveryBatch((_) async {
        opened++;
        return QuarkRecoveryIndex(
          client,
          const QuarkShareSession('abcdef', 'new-session', ''),
        );
      });
      addTearDown(batch.close);
      final first = (await batch.open(share))!;
      expect((await first.find('one'))?.token, 'new-one');
      final second = (await batch.open(share))!;
      expect((await second.find('two', directory: 'folder'))?.token, 'new-two');
      expect(await second.find('removed'), isNull);
      expect(opened, 1);
      expect(client.requested, ['0', 'folder']);
    },
  );

  test(
    'batch replacement prefers file IDs and only binds unique name and size pairs',
    () {
      QuarkShareEntry file(
        String id,
        String name,
        int size, {
        String token = 'new',
      }) => QuarkShareEntry(
        id: id,
        name: name,
        isDirectory: false,
        size: size,
        token: token,
      );
      final files = [
        file('stable', 'renamed.mkv', 10),
        file('copy-id', 'episode-02.mkv', 12),
        file('same-name-other-size', 'episode-02.mkv', 16),
        file('first-duplicate', 'episode-03.mkv', 13),
        file('second-duplicate', 'episode-03.mkv', 13),
        file('one-claimed-copy', 'episode-04.mkv', 14),
        file('changed', 'episode-05.mkv', 18),
        file('unavailable', 'episode-06.mkv', 14, token: ''),
      ];
      final result = matchQuarkReplacementFiles([
        (gid: 'rename', id: 'stable', name: 'previous.mkv', size: 10),
        (gid: 'copy', id: 'old-2', name: 'episode-02.mkv', size: 12),
        (gid: 'duplicate', id: 'old-3', name: 'episode-03.mkv', size: 13),
        (gid: 'claim-a', id: 'old-4a', name: 'episode-04.mkv', size: 14),
        (gid: 'claim-b', id: 'old-4b', name: 'episode-04.mkv', size: 14),
        (gid: 'changed', id: 'changed', name: 'episode-05.mkv', size: 17),
        (gid: 'unavailable', id: 'old-6', name: 'episode-06.mkv', size: 14),
        (gid: 'missing', id: 'old-7', name: 'episode-07.mkv', size: 10),
        (gid: 'unknown-size', id: 'old-8', name: 'episode-02.mkv', size: 0),
      ], files);

      expect(result['rename']?.kind, QuarkReplacementKind.fileId);
      expect(result['rename']?.file?.name, 'renamed.mkv');
      expect(result['copy']?.kind, QuarkReplacementKind.nameAndSize);
      expect(result['copy']?.file?.id, 'copy-id');
      for (final id in ['duplicate', 'claim-a', 'claim-b']) {
        expect(result[id]?.kind, QuarkReplacementKind.ambiguous);
        expect(result[id]?.file, isNull);
      }
      expect(result['changed']?.kind, QuarkReplacementKind.sizeChanged);
      expect(result['unavailable']?.kind, QuarkReplacementKind.noCredential);
      expect(result['missing']?.kind, QuarkReplacementKind.missing);
      expect(result['unknown-size']?.kind, QuarkReplacementKind.missing);
    },
  );

  test(
    'a file claimed by an exact ID is reserved during fallback matching',
    () {
      const files = [
        QuarkShareEntry(
          id: 'first',
          name: 'same.mkv',
          isDirectory: false,
          size: 10,
          token: 'token',
        ),
        QuarkShareEntry(
          id: 'second',
          name: 'same.mkv',
          isDirectory: false,
          size: 10,
          token: 'token',
        ),
      ];
      final result = matchQuarkReplacementFiles([
        (gid: 'fallback', id: 'old', name: 'same.mkv', size: 10),
        (gid: 'exact', id: 'first', name: 'same.mkv', size: 10),
      ], files);
      expect(result['exact']?.file?.id, 'first');
      expect(result['fallback']?.file?.id, 'second');
    },
  );

  testWidgets(
    'download menus omit manual source replacement and keep resume actions',
    (tester) async {
      final engine = _ReplacementEngine()
        ..submissions.add((
          'http-a',
          7,
          'https://pan.quark.cn/s/new',
          'new-session',
          'stable',
        ));
      final history = TaskHistoryStore.memory();
      await history.save([
        for (final (gid, state) in [('http-a', 'waiting'), ('http-b', 'error')])
          (DownloadTask('https://pan.quark.cn/s/old', CloudPlatform.quark.label)
                ..gid = gid
                ..state = state
                ..filename = 'local-$gid.mkv')
              .toRecord(),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: engine,
            historyStore: history,
            settingsStore: DownloadSettingsStore.memory(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final failedRow = find
          .ancestor(
            of: find.text('local-http-b.mkv'),
            matching: find.byType(InkWell),
          )
          .first;
      await tester.tap(
        find.descendant(of: failedRow, matching: find.byTooltip('更多操作')),
      );
      await tester.pumpAndSettle();
      expect(find.text('更换下载源'), findsNothing);
      expect(find.text('刷新凭证并继续'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('编辑下载任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('全选'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('开始下载'), findsOneWidget);
      await tester.tap(find.byType(PopupMenuButton<VoidCallback>));
      await tester.pumpAndSettle();
      expect(find.text('批量更换下载源'), findsNothing);
      expect(find.text('正在校验新下载源 · 校验进度 33.33%'), findsOneWidget);
      await tester.tap(find.text('直接续传'));
      await tester.pumpAndSettle();
      expect(find.text('直接续传 1 项'), findsOneWidget);
      expect(engine.directResumes, isEmpty);
      await tester.tap(find.widgetWithText(FilledButton, '直接续传'));
      await tester.pumpAndSettle();
      expect(engine.directResumes, {'http-a'});
      expect(find.text('正在校验新下载源 · 校验进度 33.33%'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'new Quark downloads can resume checked matches and add only unmatched files',
    (tester) async {
      await tester.runAsync(() async {
        final destination = Directory.systemTemp.createTempSync(
          'quark-new-match-',
        );
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final origin = Uri.http('127.0.0.1:${server.port}');
        final opened = <String>[];
        final listed = <String>[];
        server.listen((request) async {
          final token = request.uri.path.endsWith('/token');
          final query = request.uri.queryParameters;
          if (token) {
            final body =
                jsonDecode(await utf8.decoder.bind(request).join()) as Map;
            opened.add(body['pwd_id'] as String);
          } else {
            listed.add(query['pdir_fid']!);
          }
          final entries = query['_page'] != '1'
              ? []
              : query['pdir_fid'] == '0'
              ? [
                  {'fid': 'folder', 'file_name': 'Episodes', 'dir': true},
                ]
              : [
                  for (final (id, name) in [
                    ('stable', 'renamed.mkv'),
                    ('new-b', 'http-b.mkv'),
                    ('fresh', 'new-video.mkv'),
                  ])
                    {
                      'fid': id,
                      'file_name': name,
                      'size': 42,
                      'share_fid_token': 'new-$id',
                    },
                ];
          request.response.write(
            jsonEncode({
              'status': 200,
              'data': token
                  ? {'stoken': 'new-session', 'title': 'replacement'}
                  : {'list': entries},
            }),
          );
          await request.response.close();
        });
        Future<void> waitFor(Finder target) async {
          for (
            var attempt = 0;
            attempt < 28 && target.evaluate().isEmpty;
            attempt++
          ) {
            await tester.pump(const Duration(milliseconds: 100));
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(target, findsOneWidget);
          await tester.pump(const Duration(milliseconds: 300));
        }

        try {
          await HttpOverrides.runWithHttpOverrides(() async {
            final settings = DownloadSettingsStore.memory()
              ..save(
                DownloadSettings(directory: destination.path, connections: 8),
              );
            final engine = _ReplacementEngine();
            final history = TaskHistoryStore.memory();
            await history.save([
              for (final gid in ['http-a', 'http-b'])
                (DownloadTask(
                        'https://pan.quark.cn/s/old',
                        CloudPlatform.quark.label,
                      )
                      ..gid = gid
                      ..state = 'error'
                      ..filename = 'local-$gid.mkv')
                    .toRecord(),
            ]);
            await tester.pumpWidget(
              MaterialApp(
                home: DownloadHome(
                  downloadEngine: engine,
                  historyStore: history,
                  settingsStore: settings,
                ),
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('新建下载'));
            await tester.pumpAndSettle();
            await tester.enterText(
              find.widgetWithText(TextField, '粘贴下载链接，每行一个。'),
              'https://pan.quark.cn/s/new',
            );
            await tester.pump();
            await tester.tap(find.text('预览分享'));
            final selectFolder = find.byTooltip('下载整个文件夹');
            await waitFor(selectFolder);
            await tester.tap(selectFolder);
            await tester.pump();
            await tester.tap(find.text('下载所选项目（1）'));
            await waitFor(find.text('匹配到未完成任务'));
            expect(find.text('替换 2 项，新增 1 项'), findsOneWidget);
            expect(engine.newFiles, isEmpty);
            expect(engine.submissions, isEmpty);
            await tester.tap(
              find.widgetWithText(CheckboxListTile, 'local-http-b.mkv'),
            );
            await tester.pump();
            expect(find.text('替换 1 项，新增 1 项'), findsOneWidget);
            await tester.tap(find.text('直接续传'));
            await tester.pumpAndSettle();
            expect(find.text('直接续传 1 项'), findsOneWidget);
            expect(engine.submissions, isEmpty);
            await tester.tap(find.widgetWithText(FilledButton, '直接续传'));
            await waitFor(find.text('new-video.mkv'));
            expect(engine.submissions, [
              (
                'http-a',
                7,
                'https://pan.quark.cn/s/new',
                'new-session',
                'stable',
              ),
            ]);
            expect(engine.newFiles, ['fresh']);
            expect(engine.directResumes, {'http-a'});
            expect(opened, ['new']);
            expect(listed, ['0', '0', 'folder', 'folder']);
            await tester.pumpWidget(const SizedBox());
          }, _FixtureHttpOverrides(origin));
        } finally {
          await server.close(force: true);
          destination.deleteSync(recursive: true);
        }
      });
    },
  );
}
