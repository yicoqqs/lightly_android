import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'app_language.dart';

const quarkSessionSyncKey = 'cloud-session:quark';
final syncedQuarkSessionRevision = ValueNotifier<int>(0);

typedef QuarkSession = ({String nickname, String cookie});

QuarkSession? decodeQuarkSession(Object? value) {
  if (value == null) return null;
  if (value is Map) {
    final nickname = value['nickname'];
    final cookie = value['cookie'];
    if (nickname is String &&
        nickname.trim().isNotEmpty &&
        nickname.length <= 512 &&
        cookie is String &&
        cookie.isNotEmpty &&
        cookie.length <= 16_384 &&
        cookie.codeUnits.every((unit) => unit >= 0x20 && unit <= 0x7e)) {
      return (nickname: nickname, cookie: cookie);
    }
  }
  throw FormatException(appText('无效的夸克同步会话'));
}

Map<String, String>? encodeQuarkSession(QuarkSession? session) =>
    session == null
    ? null
    : {'nickname': session.nickname, 'cookie': session.cookie};

abstract interface class QuarkSessionStore {
  File? get changeFile;

  Future<QuarkSession?> read();

  Future<bool> replace(QuarkSession? expected, QuarkSession? next);

  Future<void> clear();
}

class LocalQuarkSessionStore implements QuarkSessionStore {
  LocalQuarkSessionStore(this.profileDirectory, {this.onAndroidChanged});

  final Directory profileDirectory;
  final Future<void> Function()? onAndroidChanged;

  String get _windowsStateDirectory =>
      Platform.environment['CLEAR_DOWNLOAD_ENGINE_STATE_DIR'] ??
      Platform.environment['CLEAR_DOWNLOAD_HTTP_STATE_DIR'] ??
      '${profileDirectory.path}${Platform.pathSeparator}http-tasks';

  @override
  File get changeFile => Platform.isAndroid
      ? File('${profileDirectory.path}/quark-session-changed')
      : File('$_windowsStateDirectory/quark-account.dpapi');

  @override
  Future<QuarkSession?> read() async => decodeQuarkSession(
    Platform.isAndroid
        ? await androidQuarkLogin.invokeMapMethod<String, String>(
            'readSyncAccount',
          )
        : await _windowsAccount('read'),
  );

  @override
  Future<bool> replace(QuarkSession? expected, QuarkSession? next) async {
    final arguments = {
      'expected': encodeQuarkSession(expected),
      'next': encodeQuarkSession(next),
    };
    final applied = Platform.isAndroid
        ? await androidQuarkLogin.invokeMethod<bool>(
            'replaceSyncAccount',
            arguments,
          )
        : await _windowsAccount('replace', arguments);
    if (applied is! bool) {
      throw PlatformException(code: 'quark_session_response');
    }
    if (applied) await _notifyChange();
    return applied;
  }

  @override
  Future<void> clear() async {
    if (Platform.isAndroid) {
      await androidQuarkLogin.invokeMethod<void>('clear');
    } else {
      await _windowsAccount('clear');
    }
    await _notifyChange();
  }

  Future<void> _notifyChange() async {
    if (Platform.isAndroid) await onAndroidChanged?.call();
    syncedQuarkSessionRevision.value++;
  }

  Future<Object?> _windowsAccount(
    String action, [
    Map<String, Object?>? arguments,
  ]) async {
    final override =
        Platform.environment['CLEAR_DOWNLOAD_ENGINE_PATH'] ??
        Platform.environment['CLEAR_DOWNLOAD_HTTP_ENGINE_PATH'];
    final engine =
        override ??
        '${File(Platform.resolvedExecutable).parent.path}\\clear_http_engine.exe';
    late final Process process;
    try {
      process = await Process.start(engine, [
        '--quark-session',
        _windowsStateDirectory,
        action,
      ]);
    } on ProcessException {
      throw PlatformException(code: 'quark_session_storage');
    }
    // Pass account data over stdin, where it won't appear in process arguments.
    final response = Future.wait<Object?>([
      process.stdout.transform(utf8.decoder).join(),
      process.exitCode,
      process.stderr.drain<void>(),
    ]);
    try {
      if (arguments != null)
        process.stdin.add(utf8.encode(jsonEncode(arguments)));
      await process.stdin.close();
      final values = await response.timeout(const Duration(seconds: 10));
      if (values[1] != 0)
        throw PlatformException(code: 'quark_session_storage');
      return jsonDecode(values[0] as String);
    } on TimeoutException {
      process.kill();
      throw PlatformException(code: 'quark_session_storage');
    }
  }
}
