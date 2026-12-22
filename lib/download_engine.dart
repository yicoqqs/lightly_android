import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'download_settings.dart';
import 'quark_share.dart';
import 'app_language.dart';

class DownloadTaskNotFound implements Exception {
  const DownloadTaskNotFound();
  @override
  String toString() => appText('下载引擎中已不存在此任务');
}

typedef QuarkRecoveryInfo = ({
  String source,
  int revision,
  String id,
  String? name,
  int size,
  String? directory,
});

/// One Rust process handles HTTP, magnet links, and torrent files.
class DownloadEngine {
  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  final String secret;
  final bool _external;
  int _port;
  int? _ownedPid;
  Future<void>? _ready;

  DownloadEngine()
    : _external =
          (Platform.environment['CLEAR_DOWNLOAD_RPC_SECRET'] ?? '').isNotEmpty,
      secret =
          Platform.environment['CLEAR_DOWNLOAD_RPC_SECRET'] ?? _newSecret(),
      _port =
          int.tryParse(Platform.environment['CLEAR_DOWNLOAD_RPC_PORT'] ?? '') ??
          16800;

  static String _newSecret() {
    final random = Random.secure();
    return 'cd_${base64UrlEncode(List<int>.generate(32, (_) => random.nextInt(256))).replaceAll('=', '')}';
  }

  Future<void> ensureReady() => _ready ??= _start().catchError((Object error) {
    _ready = null;
    throw error;
  });

  int _httpLimitBytes = 0;
  int _taskLimit = 3;

  Future<void> resetConfiguredLimits() async {
    _httpLimitBytes = 0;
    _taskLimit = 3;
    if (_ready == null) return;
    await call('setHttpDownloadLimit', [0]);
    await call('setDownloadTaskLimit', [3]);
  }

  Future<void> setDownloadTaskLimit(int limit) async {
    final previous = _taskLimit;
    _taskLimit = limit;
    try {
      await call('setDownloadTaskLimit', [limit]);
    } catch (_) {
      _taskLimit = previous;
      rethrow;
    }
  }

  Future<void> setHttpDownloadLimit(int kibPerSecond) async {
    final bytes = kibPerSecond * 1024;
    await call('setHttpDownloadLimit', [bytes]);
    _httpLimitBytes = bytes;
  }

  Future<void> _start() async {
    if (_external) {
      await _callAt(_port, 'getVersion');
      if (_httpLimitBytes > 0) {
        await _callAt(_port, 'setHttpDownloadLimit', [_httpLimitBytes]);
      }
      await _callAt(_port, 'setDownloadTaskLimit', [_taskLimit]);
      return;
    }
    final override =
        Platform.environment['CLEAR_DOWNLOAD_ENGINE_PATH'] ??
        Platform.environment['CLEAR_DOWNLOAD_HTTP_ENGINE_PATH'];
    final binary = File(
      override ?? '${AndroidStorage.nativeLibraries}/libclear_http_engine.so',
    );
    if (!await binary.exists()) throw StateError(appText('程序目录缺少 Rust 下载引擎'));
    final stateDir = Directory(
      Platform.environment['CLEAR_DOWNLOAD_ENGINE_STATE_DIR'] ??
          Platform.environment['CLEAR_DOWNLOAD_HTTP_STATE_DIR'] ??
          '${AndroidStorage.files}/http-tasks',
    );
    await stateDir.create(recursive: true);
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _port = socket.port;
    await socket.close();
    try {
      final process = await Process.start(binary.path, [
        '$_port',
        secret,
        stateDir.path,
        '$_taskLimit',
      ], mode: ProcessStartMode.detached);
      _ownedPid = process.pid;
    } on ProcessException {
      throw StateError(appText('无法启动 Rust 下载引擎'));
    }
    Object? lastError;
    for (var attempt = 0; attempt < 40; attempt++) {
      try {
        await _callAt(_port, 'getVersion').timeout(const Duration(seconds: 1));
        if (_httpLimitBytes > 0) {
          await _callAt(_port, 'setHttpDownloadLimit', [_httpLimitBytes]);
        }
        try {
          await _syncAndroidQuarkSession();
        } on PlatformException {
          // An unavailable Keystore session must not block unrelated downloads.
        } on StateError {
          // Reconnecting the account can repair an invalid stored session.
        }
        try {
          final uc = await androidQuarkLogin.invokeMapMethod<String, String>(
            'readUcAccount',
          );
          if (uc != null) {
            await _callAt(_port, 'setUcAccount', [
              uc['nickname'],
              uc['cookie'],
            ]);
          }
        } on PlatformException {
          // UC can still preview and download as a guest.
        } on StateError {
          // An expired or invalid session can be reconnected from settings.
        }
        return;
      } catch (error) {
        lastError = error;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    if (_ownedPid case final pid?) Process.killPid(pid);
    _ownedPid = null;
    throw StateError(appText('Rust 下载引擎未响应：{0}', [lastError]));
  }

  Future<void> _androidQuarkUpdate = Future.value();

  Future<void> _syncAndroidQuarkSession() {
    final update = _androidQuarkUpdate.then((_) async {
      final account = await androidQuarkLogin.invokeMapMethod<String, String>(
        'readSyncAccount',
      );
      if (account == null) {
        await _callAt(_port, 'clearQuarkAccount');
      } else {
        await _callAt(_port, 'setQuarkAccount', [
          account['nickname'],
          account['cookie'],
        ]);
      }
    });
    _androidQuarkUpdate = update.then<void>((_) {}, onError: (Object _) {});
    return update;
  }

  Future<void> updateAndroidQuarkSession() async {
    if (Platform.isAndroid && _ready != null) {
      await ensureReady();
      await _syncAndroidQuarkSession();
    }
  }

  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    final ready = ensureReady();
    await ready;
    try {
      return await _callAt(_port, method, params);
    } on SocketException {
      if (_external || method.startsWith('add')) rethrow;
      if (identical(_ready, ready)) {
        _ready = null;
        _ownedPid = null;
      }
      await ensureReady();
      return _callAt(_port, method, params);
    }
  }

  Future<dynamic> _callAt(
    int port,
    String method, [
    List<Object?> params = const [],
  ]) async {
    final request = await _client
        .postUrl(Uri.parse('http://127.0.0.1:$port/jsonrpc'))
        .timeout(const Duration(seconds: 5));
    request.headers.contentType = ContentType.json;
    final payload = utf8.encode(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 'clear',
        'method': 'clear.$method',
        'params': ['token:$secret', ...params],
      }),
    );
    request.contentLength = payload.length;
    request.add(payload);
    final response = await request.close().timeout(
      Duration(
        seconds: switch (method) {
          'findPartialSource' => 60,
          'resolveMagnet' => 65,
          'resolveQuarkShareLink' => 25,
          'previewCloudShare' => 60,
          'validateUcAccount' => 20,
          _ => 10,
        },
      ),
    );
    final body =
        jsonDecode(
              await utf8.decoder
                  .bind(response)
                  .join()
                  .timeout(const Duration(seconds: 10)),
            )
            as Map<String, dynamic>;
    if (body['error'] != null) {
      final message =
          (body['error'] as Map?)?['message']?.toString() ?? appText('请检查任务状态');
      if (message.trim() == '任务不存在') throw const DownloadTaskNotFound();
      throw StateError(appText('下载引擎操作失败：{0}', [message]));
    }
    return body['result'];
  }

  Future<String> add(
    String source, {
    String? directory,
    int connections = 8,
    String? sha256,
    String? filename,
    String? referer,
    String? userAgent,
  }) async {
    final options = <String, String>{
      if (directory != null) 'dir': directory,
      'split': '${connections.clamp(1, DownloadSettings.maxConnections)}',
      if (sha256 != null && sha256.isNotEmpty) 'sha256': sha256,
      if (filename != null && filename.isNotEmpty) 'out': filename,
      if (referer != null) 'videoReferer': referer,
      if (userAgent != null && userAgent.isNotEmpty)
        'videoUserAgent': userAgent,
    };
    return await call('addUri', [
          [source],
          options,
        ])
        as String;
  }

  Future<String> addDouyinVideo(
    String source, {
    required String directory,
    required int connections,
    required String title,
  }) async =>
      await call('addUri', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxConnections)}',
              'douyinTitle': title,
            },
          ])
          as String;

  Future<String> addBilibiliVideo(
    String source, {
    required String directory,
    required int connections,
    required String title,
    String? audio,
    List<String> audioBackups = const [],
  }) async =>
      await call('addUri', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxConnections)}',
              'bilibiliTitle': title,
              if (audio != null) 'bilibiliAudio': audio,
              if (audioBackups.isNotEmpty) 'bilibiliAudioBackups': audioBackups,
            },
          ])
          as String;

  Future<({String nickname, String cookie})?> bilibiliSession() async {
    final account = await call('getBilibiliSession') as Map?;
    if (account == null) return null;
    return (
      nickname: account['nickname'] as String,
      cookie: account['cookie'] as String,
    );
  }

  Future<void> saveBilibiliSession(String nickname, String cookie) async {
    await call('setBilibiliSession', [nickname, cookie]);
  }

  Future<void> clearBilibiliSession() async {
    await call('clearBilibiliSession');
  }

  Future<String> addQuarkFile(
    String source, {
    required String directory,
    required int connections,
    required QuarkShareSession? session,
    required QuarkShareEntry file,
  }) async =>
      await call(session == null ? 'addQuarkCloudFile' : 'addQuarkShareFile', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxConnections)}',
            },
            _quarkFileInfo(session, file),
          ])
          as String;

  Future<String> addCloudShareFile(
    String source, {
    required String directory,
    required int connections,
    required String passcode,
    required QuarkShareEntry file,
  }) async =>
      await call('addCloudShareFile', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxConnections)}',
            },
            _cloudShareFile(file, passcode),
          ])
          as String;

  static Map<String, Object> _cloudShareFile(
    QuarkShareEntry file,
    String passcode,
  ) => {
    'id': file.id,
    'name': file.name,
    'size': file.size,
    'directory': file.parentId,
    'passcode': passcode,
  };

  Future<String> resolveQuarkShareLink(
    String source,
    QuarkShareSession session,
    QuarkShareEntry file,
  ) async =>
      await call('resolveQuarkShareLink', [
            source,
            _quarkFileInfo(session, file),
          ])
          as String;

  Future<QuarkRecoveryInfo> quarkRecoveryInfo(String gid) async {
    final data = await call('getQuarkRecoveryInfo', [gid]) as Map;
    return (
      source: data['source'] as String,
      revision: data['revision'] as int,
      id: data['id'] as String,
      name: data['name'] as String?,
      size: data['size'] as int,
      directory: data['directory'] as String?,
    );
  }

  Future<void> markQuarkShareFileMissing(String gid, int revision) async {
    await call('markQuarkShareFileMissing', [gid, revision]);
  }

  Future<void> recoverQuarkShareFile(
    String gid,
    int revision,
    String source,
    QuarkShareSession session,
    QuarkShareEntry file, {
    bool skipContentVerification = false,
  }) async {
    await call('recoverQuarkShareFile', [
      gid,
      revision,
      source,
      _quarkFileInfo(session, file),
      if (skipContentVerification) true,
    ]);
  }

  Future<bool> skipQuarkSourceVerification(String gid) async =>
      await call('skipQuarkSourceVerification', [gid]) == true;

  Map<String, Object> _quarkFileInfo(
    QuarkShareSession? session,
    QuarkShareEntry file,
  ) => {
    'id': file.id,
    if (session != null) 'token': file.token,
    if (session != null) 'session': session.token,
    if (session != null) 'directory': file.parentId,
    'name': file.name,
    'size': file.size,
  };

  Future<Map<String, dynamic>> inspectTorrent(List<int> bytes) async =>
      Map<String, dynamic>.from(
        await call('inspectTorrent', [base64Encode(bytes)]),
      );

  Future<String> addTorrent(
    List<int> bytes, {
    String? directory,
    List<int>? fileIndices,
  }) async =>
      await call('addTorrent', [
            base64Encode(bytes),
            <String>[],
            {
              if (directory != null) 'dir': directory,
              if (fileIndices != null) 'onlyFiles': fileIndices,
            },
          ])
          as String;

  Future<Map<String, dynamic>> resolveMagnet(String source) async =>
      Map<String, dynamic>.from(await call('resolveMagnet', [source]));

  Future<String> addSelectedMagnet(
    String source, {
    required String directory,
    required String torrent,
    required List<int> fileIndices,
  }) async =>
      await call('addUri', [
            [source],
            {'dir': directory, 'torrent': torrent, 'onlyFiles': fileIndices},
          ])
          as String;

  Future<List<Map<String, dynamic>>> pending() async {
    final active = (await call('tellActive') as List).map(
      (item) => Map<String, dynamic>.from(item as Map),
    );
    final waiting = (await call('tellWaiting', [0, 1000]) as List).map(
      (item) => Map<String, dynamic>.from(item as Map),
    );
    return [...active, ...waiting];
  }

  Future<Map<String, dynamic>> status(String gid) async =>
      Map<String, dynamic>.from(await call('tellStatus', [gid]));

  Future<Uri> previewUri(String gid) async {
    await call('previewReady', [gid]);
    return Uri.http(
      '127.0.0.1:$_port',
      '/preview/$gid/${await _previewToken(gid)}',
    );
  }

  Future<Uri> btPreviewUri(String gid, int index, String name) async {
    await ensureReady();
    final token = await _previewToken('$gid:$index');
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _port,
      pathSegments: ['bt-preview', gid, '$index', token, name],
    );
  }

  Future<String> _previewToken(String resource) async {
    final hash = await Sha256().hash(utf8.encode('preview:$secret:$resource'));
    return hash.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Future<void> changeConnections(String gid, int count) async =>
      call('changeConnections', [gid, count]);

  Future<void> pause(String gid) async => call('pause', [gid]);

  Future<String?> quarkAccount() async =>
      await call('getQuarkAccount') as String?;
  Future<String?> quarkPreviewCookie() async =>
      await call('getQuarkPreviewCookie') as String?;
  Future<String> saveQuarkAccount(String nickname, String cookie) async =>
      await call('setQuarkAccount', [nickname, cookie]) as String;
  Future<void> clearQuarkAccount() async => call('clearQuarkAccount');
  Future<void> resume(String gid) async => call('unpause', [gid]);
  Future<void> remove(String gid, {bool deletePartial = false}) async =>
      call('remove', [gid, if (deletePartial) true]);

  void dispose() {
    if (_ownedPid == null) {
      _client.close(force: true);
      return;
    }
    _callAt(_port, 'shutdown').catchError((Object _) {}).whenComplete(() {
      _client.close(force: true);
    });
  }
}
