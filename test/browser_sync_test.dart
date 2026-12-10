import 'dart:convert';
import 'dart:io';

import 'package:lightly_android/android_browser_profile.dart';
import 'package:lightly_android/browser_settings.dart';
import 'package:lightly_android/browser_sync.dart';
import 'package:lightly_android/browser_sync_state.dart';
import 'package:lightly_android/download_settings.dart';
import 'package:lightly_android/live_tv_playlist.dart';
import 'package:lightly_android/quark_session_sync.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryGist extends GistSyncApi {
  _MemoryGist(String platform) : super(platform, 'fixture-key', 'fixture-id');
  final files = <String, String>{};
  final writtenNames = <String>[];
  final deletedNames = <String>[];
  bool failCleanup = false;
  int requests = 0;
  bool offline = false;
  bool loseResponse = false;
  @override
  Future<Map<String, dynamic>> request(
    String method, [
    String? content,
    String fileName = syncFileName,
    List<String> deleteFiles = const [],
  ]) async {
    requests++;
    if (offline) throw SyncFailure('offline');
    if (deleteFiles.isNotEmpty) {
      if (failCleanup) throw SyncFailure('cleanup failed');
      assert(method == 'PATCH' && content == null);
      for (final name in deleteFiles) {
        deletedNames.add(name);
        files.remove(name);
      }
    }
    if (method == 'PATCH' && content != null) {
      writtenNames.add(fileName);
      files[fileName] = content;
      if (loseResponse) {
        loseResponse = false;
        throw SyncFailure('response lost');
      }
    }
    final snapshot = <String, dynamic>{
      'files': {
        for (final entry in files.entries) entry.key: {'content': entry.value},
      },
    };
    return snapshot;
  }

  Future<SyncState> state() async {
    var state = SyncState();
    for (final entry in files.entries.where(
      (entry) => entry.key == syncSharedFileName || entry.key.startsWith(syncDevicePrefix),
    )) {
      state = state.merge(
        SyncState.fromJson(
          await SyncCipher.decrypt(entry.value, 'fixture-password'),
        ),
      );
    }
    return state;
  }
}

class _MemoryQuarkSessions implements QuarkSessionStore {
  _MemoryQuarkSessions([this.account]);

  QuarkSession? account;
  void Function()? beforeReplace;

  @override
  File? get changeFile => null;

  @override
  Future<QuarkSession?> read() async => account;

  @override
  Future<bool> replace(QuarkSession? expected, QuarkSession? next) async {
    beforeReplace?.call();
    if (account != expected) return false;
    account = next;
    return true;
  }

  @override
  Future<void> clear() async {
    account = null;
  }
}

class _Fixture {
  final root = Directory.systemTemp.createTempSync('sync_clients_');
  final _MemoryGist gist;
  final clients = <BrowserSync>[];
  final passwords = <String, Map<String, dynamic>>{};
  bool failSyncCredentialDelete = false;

  _Fixture({String platform = 'github'}) : gist = _MemoryGist(platform) {
    const vault = MethodChannel('clear_download/browser_passwords');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(vault, (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'list':
          return [
            for (final entry in passwords.entries)
              if (entry.key != syncCredentialId)
                {
                  'id': entry.key,
                  'site': entry.value['site'],
                  'username': entry.value['username'],
                },
          ];
        case 'read':
          return passwords[args!['id']]?['password'];
        case 'save':
          passwords[args!['id'] as String] = Map<String, dynamic>.from(args);
          return null;
        case 'delete':
          if (args!['id'] == syncCredentialId && failSyncCredentialDelete) {
            throw PlatformException(code: 'fixture_delete_failed');
          }
          passwords.remove(args['id']);
          return null;
      }
      throw MissingPluginException();
    });
    addTearDown(() {
      for (final client in clients) {
        client.dispose();
      }
      messenger.setMockMethodCallHandler(vault, null);
      root.deleteSync(recursive: true);
    });
  }

  BrowserSync client(String name, {QuarkSessionStore? quarkSessions}) {
    final directory = Directory('${root.path}/$name')
      ..createSync(recursive: true);
    final sync =
        BrowserSync(
            directory,
            apiFactory: (_, _, _) => gist,
            quarkSessions: quarkSessions,
            clearLocalPasswords: () async {
              if (failSyncCredentialDelete) {
                throw PlatformException(code: 'fixture_delete_failed');
              }
              passwords.clear();
            },
          )
          ..token = 'fixture-key'
          ..gistId = 'fixture-id'
          ..password = 'fixture-password'
          ..automatic = false
          ..loaded = true;
    clients.add(sync);
    return sync;
  }

  File file(BrowserSync client, String name) =>
      File('${client.directory.path}/$name');
  void write(BrowserSync client, String name, Object data) =>
      file(client, name).writeAsStringSync(jsonEncode(data));
  dynamic read(BrowserSync client, String name) =>
      jsonDecode(file(client, name).readAsStringSync());
  Future<void> sync(BrowserSync client, {bool? local}) async {
    await client.synchronize(preferLocal: local);
    expect(client.status, '同步成功');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'syncs M3U sources independently and propagates source deletion',
    () async {
      final f = _Fixture();
      final first = f.client('first');
      final second = f.client('second');
      final newDevice = f.client('new-device');
      final a = LiveTvProfile(first.directory);
      final b = LiveTvProfile(second.directory);
      final url = Uri.parse('https://tv.example/list.m3u');
      final firstList = LiveTvPlaylist.parse(
        'News,https://tv.example/news.m3u8',
        name: 'Subscription',
        subscription: url,
      );
      final local = LiveTvLibrary().importSource(firstList);
      final edited = local.updateCurrent(
        local.current.withChecks({
          firstList.channels.single.url: LiveTvCheck.playable,
        }),
      );
      edited
          .selectSource(null)
          .updateCurrent(
            edited.manual.addManualChannel(
              'Local manual',
              Uri.parse('http://tv.local/live'),
            ),
          )
          .selectSource(0)
          .save(a.legacy);

      final remoteLocal = b.read();
      b.save(
        remoteLocal,
        remoteLocal.importSource(
          LiveTvPlaylist.parse(
            'Movies,https://tv.example/movies.m3u8',
            name: 'Pasted',
          ),
        ),
      );
      await f.sync(first);
      await f.sync(second);
      await f.sync(first);

      final saved = a.read();
      final index = saved.sources.indexWhere(
        (source) => source.subscription == url,
      );
      expect(saved.sources, hasLength(2));
      expect(saved.sources[index].checks.values, [LiveTvCheck.playable]);
      expect(saved.manual.channels.single.name, 'Local manual');
      expect(
        b.read().sources.map((source) => source.name),
        containsAll(['Subscription', 'Pasted']),
      );
      expect(b.read().sources.every((source) => source.checks.isEmpty), isTrue);
      expect(b.read().manual.channels, isEmpty);

      a.save(saved, saved.removeSource(index));
      await f.sync(first);
      await f.sync(second);
      await f.sync(newDevice);
      expect(b.read().sources.single.name, 'Pasted');
      expect(
        LiveTvProfile(newDevice.directory).read().sources.single.name,
        'Pasted',
      );
      expect(a.read().manual.channels.single.name, 'Local manual');
      final state = await f.gist.state();
      expect(
        state.records.values.any(
          (versions) => versions.any((version) => version['deleted'] == true),
        ),
        isTrue,
      );
      expect(
        syncCanonical(state.toJson()),
        isNot(contains(LiveTvProfile.localStateField)),
      );
    },
  );

  test('transfers an encrypted Quark session and propagates its removal', () async {
    final f = _Fixture();
    const session = (nickname: '测试账号', cookie: '__pus=fixture-quark-secret');
    final desktopStore = _MemoryQuarkSessions(session);
    final phoneStore = _MemoryQuarkSessions();
    final offlineStore = _MemoryQuarkSessions();
    final desktop = f.client('desktop', quarkSessions: desktopStore);
    final phone = f.client('phone', quarkSessions: phoneStore);
    final offline = f.client('offline', quarkSessions: offlineStore);

    await f.sync(desktop);
    await f.sync(phone);
    await f.sync(offline);
    expect(phoneStore.account, session);
    expect(offlineStore.account, session);
    expect(f.gist.files.values.every((file) => !file.contains(session.cookie)), isTrue);
    expect(f.file(phone, 'sync-state-v2.json').readAsStringSync(), isNot(contains(session.cookie)));

    await phoneStore.clear();
    await f.sync(phone);
    await f.sync(offline);
    await f.sync(desktop);
    expect(offlineStore.account, isNull);
    expect(desktopStore.account, isNull);
    expect((await f.gist.state()).values().containsKey(jsonEncode([quarkSessionSyncKey])), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('shows Quark account conflicts without exposing the session', () async {
    final f = _Fixture();
    const first = (nickname: '电脑账号', cookie: '__pus=fixture-local');
    const second = (nickname: '手机账号', cookie: '__pus=fixture-remote');
    final desktop = f.client('desktop', quarkSessions: _MemoryQuarkSessions(first));
    final phoneStore = _MemoryQuarkSessions(second);
    final phone = f.client('phone', quarkSessions: phoneStore);

    await f.sync(desktop);
    await phone.synchronize();
    final conflict = phone.conflictItems.single;
    expect(conflict.subtitle, '夸克网盘');
    final labels = conflict.options.map((option) => option.summary).join(' ');
    expect(labels, contains('电脑账号'));
    expect(labels, contains('手机账号'));
    expect(labels, isNot(contains('__pus')));
    final choice = conflict.options.singleWhere((option) => option.summary.contains('电脑账号'));
    await phone.synchronize(resolutions: {conflict.key: choice.id});
    await f.sync(phone);
    expect(phoneStore.account, first);
    final remote = Map<String, String>.of(f.gist.files);
    await phone.disconnect();
    expect(phoneStore.account, isNull);
    expect(f.gist.files, remote);
  });

  test('retains a Quark login that changes while sync applies a session', () async {
    final f = _Fixture();
    const remote = (nickname: '远端账号', cookie: '__pus=fixture-other');
    const local = (nickname: '刚登录', cookie: '__pus=fixture-recent');
    final desktop = f.client('desktop', quarkSessions: _MemoryQuarkSessions(remote));
    final phoneStore = _MemoryQuarkSessions();
    final phone = f.client('phone', quarkSessions: phoneStore);
    await f.sync(desktop);

    phoneStore.beforeReplace = () => phoneStore.account = local;
    await phone.synchronize();
    expect(phoneStore.account, local);
    expect(phone.status, '本地数据已变更，将合并最新修改后重试');
    expect(f.file(phone, 'sync-pending.json').existsSync(), isFalse);
    phoneStore.beforeReplace = null;
    await phone.synchronize();
    expect(phone.conflictItems.single.subtitle, '夸克网盘');
  });

  test('Phones merge desktop site choices and sync turning them off', () async {
    final f = _Fixture();
    final a = f.client('phone-a');
    final b = f.client('phone-b');
    final settingsA = AndroidBrowserProfile(a.directory).preferencesFile;
    final settingsB = AndroidBrowserProfile(b.directory).preferencesFile;
    await f.sync(a);
    await f.sync(b);

    BrowserPreferences.saveDesktopSite(settingsA, 'a.example', true);
    BrowserPreferences.saveDesktopSite(settingsB, 'b.example', true);
    const BrowserPreferences(recordHistory: false).save(settingsA);
    await f.sync(a);
    await f.sync(b);
    await f.sync(a);
    for (final file in [settingsA, settingsB]) {
      expect(BrowserPreferences.loadDesktopSites(file), {
        'a.example',
        'b.example',
      });
      expect(BrowserPreferences.load(file).recordHistory, isFalse);
    }

    BrowserPreferences.saveDesktopSite(settingsB, 'a.example', false);
    await f.sync(b);
    await f.sync(a);
    BrowserPreferences.importDesktopSites(settingsA, ['a.example']);
    for (final file in [settingsA, settingsB]) {
      expect(BrowserPreferences.loadDesktopSites(file), {'b.example'});
    }
  });

  test(
    'Android and desktop profiles exchange bookmarks, settings and logins',
    () async {
      final f = _Fixture();
      final desktop = f.client('desktop');
      final phone = f.client('android');
      final profile = AndroidBrowserProfile(phone.directory);
      const url = 'https://example.com/desktop';
      const copy = '$url\u0000copy';
      f.write(desktop, 'bookmarks.json', {
        'defaultFolderId': '\u0000',
        'bookmarks': {url: 'Desktop bookmark', copy: 'Copied bookmark'},
        'folders': ['\u0000', '工作'],
        'locations': {url: '\u0000', copy: '工作'},
        'order': {
          '': ['url:$url'],
          '工作': ['url:$copy'],
        },
      });
      f.write(desktop, 'browser-settings.json', {
        'homeUrl': 'https://example.com/',
        'openHomeInNewTabs': true,
        'recordHistory': false,
      });
      f.write(desktop, 'bookmarks-bar.json', true);
      f.write(desktop, 'settings.json', {
        'directory': r'D:\Downloads',
        'connections': 12,
      });
      f.passwords['desktop-login'] = {
        'site': 'https://example.com',
        'username': 'fixture-user',
        'password': 'fixture-site-password',
      };
      await f.sync(desktop);
      f.passwords.clear();

      f.write(phone, 'settings.json', {
        'directory': '/storage/emulated/0/app/Download',
      });
      DownloadSettingsStore(
        f.file(phone, 'settings.json'),
      ).migrateAndroidDirectory();
      profile.importLegacyBookmarks([
        (
          url: 'https://example.com/mobile',
          title: 'Existing phone bookmark',
          folder: null,
        ),
      ]);
      await f.sync(phone);
      expect(
        profile.readBookmarks().map((entry) => (entry.title, entry.folder)),
        containsAll([
          ('Desktop bookmark', null),
          ('Copied bookmark', '工作'),
          ('Existing phone bookmark', null),
        ]),
      );
      expect(profile.preferences.openHomeInNewTabs, isTrue);
      expect(profile.preferences.recordHistory, isFalse);
      expect(profile.bookmarkBar, isTrue);
      expect(f.read(phone, 'settings.json')['directory'], r'D:\Downloads');
      expect(f.passwords.values.single['password'], 'fixture-site-password');
      expect(phone.appliedDataRevision, 1);

      profile.toggleBookmark('https://example.com/new', 'Added on Android');
      await f.sync(phone);
      await f.sync(desktop);
      final bookmarks = f.read(desktop, 'bookmarks.json')['bookmarks'] as Map;
      expect(bookmarks['https://example.com/new'], 'Added on Android');
      expect(bookmarks[copy], 'Copied bookmark');
    },
  );

  test(
    'Disconnect clears local bookmarks settings history and passwords without cloud requests',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      f.passwords['login'] = {
        'site': 'https://example.com',
        'username': 'alice',
        'password': 'keep-login',
      };
      f.write(a, 'bookmarks.json', {'https://example.com': 'Keep bookmark'});
      f.write(a, 'browser-settings.json', {'homeUrl': 'https://example.com'});
      f.write(a, 'browser-history.json', [
        {
          'url': 'https://example.com',
          'title': 'Old visit',
          'time': '2026-11-18T00:00:00Z',
        },
      ]);
      f.write(a, 'settings.json', {
        'connections': 20,
        'directory': 'D:/old-downloads',
      });
      f.file(a, 'downloaded.zip').writeAsStringSync('keep downloaded file');
      f.gist.files['remote-file'] = 'keep remote';
      for (final name in [
        'sync-device.json',
        'sync-baseline.json',
        'sync-state-v2.json',
        'sync-outbox-v2.json',
        'sync-pending.json',
        'sync-config.json.123.tmp',
        'sync-state-v2.json.lock',
      ]) {
        f.file(a, name).writeAsStringSync('fixture');
      }
      await a.disconnect();
      expect(a.configured, isFalse);
      expect(a.hasLocalSyncInfo, isFalse);
      expect([a.token, a.password, a.gistId], ['', '', '']);
      expect(a.lastSync, isNull);
      expect(a.nextSync, isNull);
      expect(f.passwords.containsKey(syncCredentialId), isFalse);
      expect(f.passwords, isEmpty);
      expect(f.read(a, 'bookmarks.json')['bookmarks'], isEmpty);
      expect(f.read(a, 'browser-settings.json'), {
        'homeUrl': null,
        'openHomeInNewTabs': false,
        'recordHistory': true,
      });
      expect(f.read(a, 'browser-history.json'), isEmpty);
      expect(f.read(a, 'settings.json')['connections'], 8);
      expect(
        f.read(a, 'settings.json')['directory'],
        isNot('D:/old-downloads'),
      );
      expect(
        f.file(a, 'downloaded.zip').readAsStringSync(),
        'keep downloaded file',
      );
      expect(f.gist.requests, 0);
      expect(f.gist.files, {'remote-file': 'keep remote'});
      final remaining = a.directory
          .listSync()
          .map((entry) => entry.path.split(Platform.pathSeparator).last)
          .toSet();
      expect(remaining.where((name) => name.startsWith('sync-')), {'sync-run'});
      await a.disconnect(); // Repeated disconnect is safe.
      expect(a.hasLocalSyncInfo, isFalse);
    },
  );

  test(
    'Cached windows cannot upload after disconnect or after reconnection to the same Gist',
    () async {
      final f = _Fixture();
      final a = f.client('shared');
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      final b = f.client('shared');
      await b.initialize();
      final c = f.client('shared');
      await c.initialize();
      expect(b.configured, isTrue);
      expect(c.configured, isTrue);
      final generation = f.read(a, 'sync-config.json')['generation'];
      await a.disconnect();
      await b.synchronize();
      expect(b.configured, isFalse);
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      expect(f.read(a, 'sync-config.json')['generation'], isNot(generation));
      await c.synchronize();
      expect(c.configured, isFalse);
      expect(a.configured, isTrue);
      expect(f.gist.requests, 0);
      expect(f.passwords.containsKey(syncCredentialId), isTrue);
    },
  );

  test(
    'Credential deletion failure keeps a durable disabled marker and can be retried',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      f.failSyncCredentialDelete = true;
      await expectLater(a.disconnect(), throwsA(isA<SyncFailure>()));
      expect(a.configured, isFalse);
      expect(a.hasLocalSyncInfo, isTrue);
      expect(f.read(a, 'sync-config.json'), {
        'disconnected': true,
        'automatic': false,
        'clearUserData': true,
      });
      final restart = f.client('a');
      await restart.initialize();
      expect(restart.configured, isFalse);
      expect(restart.nextSync, isNull);
      expect(f.gist.requests, 0);
      f.failSyncCredentialDelete = false;
      await a.disconnect();
      expect(a.hasLocalSyncInfo, isFalse);
      expect(f.passwords.containsKey(syncCredentialId), isFalse);
    },
  );

  test(
    'Large bookmark state includes icons and compresses below the Gist limit',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      final icons = 'A' * 1100000;
      final entries = {
        for (var i = 0; i < 4000; i++)
          'https://example.com/articles/$i': 'Bookmark $i',
      };
      f.write(a, 'bookmarks.json', {
        'bookmarks': entries,
        'defaultFolderId': '\u0000',
        'folders': ['\u0000'],
        'locations': <String, String>{},
        'icons': {'https://example.com': icons},
      });
      await f.sync(a);
      final encrypted = f.gist.files.values.single;
      expect(utf8.encode(encrypted).length, lessThan(maxSyncFileBytes));
      expect((jsonDecode(encrypted) as Map)['version'], 2);
      final state = await f.gist.state();
      expect(
        state.records.keys.any(
          (key) => (jsonDecode(key) as List).contains('icons'),
        ),
        isTrue,
      );
      expect(
        (f.read(a, 'bookmarks.json') as Map)['icons']['https://example.com'] ==
            icons,
        isTrue,
      );
      await f.sync(b);
      final remoteBookmarks = f.read(b, 'bookmarks.json') as Map;
      expect((remoteBookmarks['bookmarks'] as Map).length, 4000);
      expect(remoteBookmarks['icons']['https://example.com'] == icons, isTrue);
      (remoteBookmarks['bookmarks'] as Map)['https://example.com/articles/1'] =
          'Changed on B';
      remoteBookmarks['icons']['https://example.com'] = 'updated-site-icon';
      f.write(b, 'bookmarks.json', remoteBookmarks);
      await f.sync(b);
      await f.sync(a);
      final updated = f.read(a, 'bookmarks.json') as Map;
      expect(
        updated['bookmarks']['https://example.com/articles/1'],
        'Changed on B',
      );
      expect(updated['icons']['https://example.com'], 'updated-site-icon');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Compressed ciphertext authenticates its contents and old uncompressed files remain readable',
    () async {
      final large = {'records': 'compress-me-' * 20000};
      final encrypted = await SyncCipher.encrypt(large, 'fixture-password');
      expect((jsonDecode(encrypted) as Map)['version'], 2);
      expect(await SyncCipher.decrypt(encrypted, 'fixture-password'), large);
      await expectLater(
        SyncCipher.decrypt(encrypted, 'wrong-password'),
        throwsA(anything),
      );
      final small = await SyncCipher.encrypt({
        'legacy': true,
      }, 'fixture-password');
      expect((jsonDecode(small) as Map)['version'], 1);
      expect(await SyncCipher.decrypt(small, 'fixture-password'), {
        'legacy': true,
      });
    },
  );

  test('Authenticated encryption rejects wrong keys and tampering', () async {
    final data = {
      'file:browser-settings.json': {'recordHistory': false},
    };
    final encrypted = await SyncCipher.encrypt(data, 'fixture-password');
    expect(encrypted, isNot(contains('recordHistory')));
    expect(await SyncCipher.decrypt(encrypted, 'fixture-password'), data);
    await expectLater(
      SyncCipher.decrypt(encrypted, 'wrong-password'),
      throwsA(anything),
    );
    final corrupt = jsonDecode(encrypted) as Map;
    final bytes = base64Decode(corrupt['data'] as String)..[0] ^= 1;
    corrupt['data'] = base64Encode(bytes);
    await expectLater(
      SyncCipher.decrypt(jsonEncode(corrupt), 'fixture-password'),
      throwsA(anything),
    );
  });

  test(
    'Unchanged sync writes no data, while credentials and deletion sync securely',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      f.write(a, 'browser-settings.json', {'recordHistory': false});
      f.passwords['fixture'] = {
        'site': 'https://example.com',
        'username': 'user',
        'password': 'fixture-secret',
      };
      await f.sync(a);
      final checkpoint = f.file(a, 'sync-state-v2.json').readAsStringSync();
      expect(checkpoint, isNot(contains('fixture-secret')));
      final writes = f.gist.writtenNames.length;
      await f.sync(a);
      expect(f.gist.writtenNames.length, writes);
      expect(f.file(a, 'sync-state-v2.json').readAsStringSync(), checkpoint);
      f.passwords.clear();
      await f.sync(a);
      final state = await f.gist.state();
      expect(
        expandSyncRecords(
          state.values(),
        ).keys.where((key) => key.startsWith('login:')),
        isEmpty,
      );
      expect(
        state.records.values.any(
          (versions) => versions.any((item) => item['deleted'] == true),
        ),
        isTrue,
      );
      f.gist.offline = true;
      f.write(a, 'browser-settings.json', {'recordHistory': true});
      await a.synchronize();
      expect(a.status, 'offline');
      expect(f.read(a, 'browser-settings.json'), {'recordHistory': true});
    },
  );

  test(
    'Legacy data migrates into one shared file; device identity survives restart',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final legacy = await SyncCipher.encrypt({
        'file:browser-settings.json': {'homeUrl': 'legacy'},
      }, 'fixture-password');
      f.gist.files[syncFileName] = legacy;
      await f.sync(a);
      expect(f.read(a, 'browser-settings.json'), {'homeUrl': 'legacy'});
      expect(f.gist.files.keys, [syncSharedFileName]);
      expect(f.gist.deletedNames, [syncFileName]);
      expect(f.gist.writtenNames.single, syncSharedFileName);
      final id = f.read(a, 'sync-device.json');
      final restarted = f.client('a');
      await f.sync(restarted);
      expect(f.read(restarted, 'sync-device.json'), id);
      expect(f.gist.writtenNames, hasLength(1));
    },
  );

  test('A full Gitee gist reuses a device file and syncs to a new client', () async {
    final f = _Fixture(platform: 'gitee');
    const device = '11111111111111111111111111111111';
    const fileName = '$syncDevicePrefix$device.json';
    const homeUrl = 'https://only-on-cloud.test';
    final state = SyncState.legacy({
      'file:browser-settings.json': {'homeUrl': homeUrl},
    });
    final unrelatedFiles = {
      for (var index = 0; index < 9; index++) 'other-$index.txt': 'keep me',
    };
    f.gist.files.addAll(unrelatedFiles);
    f.gist.files[fileName] = await SyncCipher.encrypt({
      ...state.toJson(),
      'device': device,
    }, 'fixture-password');

    await f.sync(f.client('desktop')..platform = 'gitee');

    final content = f.gist.files[fileName]!;
    final payload = await SyncCipher.decrypt(content, 'fixture-password');
    expect(payload['shared'], isTrue);
    expect(payload.containsKey('device'), isFalse);
    expect(f.gist.files, {...unrelatedFiles, fileName: content});
    expect(f.gist.deletedNames, isEmpty);

    final phone = f.client('phone')..platform = 'gitee';
    await f.sync(phone);
    expect(f.read(phone, 'browser-settings.json'), {'homeUrl': homeUrl});
    expect(f.gist.writtenNames, [fileName]);
  });

  test(
    'Each upload reads the shared file first and merges changes from both devices',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {'homeUrl': 'local-a'});
      f.write(b, 'browser-settings.json', {'recordHistory': false});
      f.write(a, 'bookmarks.json', {'https://a.test': 'A'});
      f.write(b, 'bookmarks.json', {'https://b.test': 'B'});
      await f.sync(a);
      await f.sync(b);
      expect(f.gist.files.keys, [syncSharedFileName]);
      expect(f.gist.writtenNames, [syncSharedFileName, syncSharedFileName]);
      await f.sync(a);
      await f.sync(b);
      for (final client in [a, b]) {
        expect(f.read(client, 'browser-settings.json'), {
          'homeUrl': 'local-a',
          'recordHistory': false,
        });
        expect((f.read(client, 'bookmarks.json') as Map)['bookmarks'], {
          'https://a.test': 'A',
          'https://b.test': 'B',
        });
      }
    },
  );

  test(
    'Concurrent same-field edits remain conflicts until explicitly resolved',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {'homeUrl': 'baseline'});
      await f.sync(a);
      await f.sync(b);
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'choice-a',
        'recordHistory': true,
      });
      f.write(b, 'browser-settings.json', {
        'homeUrl': 'choice-b',
        'recordHistory': false,
      });
      await f.sync(b);
      final cloud = Map<String, String>.of(f.gist.files);
      final checkpoint = f.file(a, 'sync-state-v2.json').readAsStringSync();
      await a.synchronize();
      expect(a.conflicts, hasLength(2));
      expect(f.gist.files, cloud);
      expect(f.file(a, 'sync-state-v2.json').readAsStringSync(), checkpoint);
      expect(f.read(a, 'browser-settings.json'), {
        'homeUrl': 'choice-a',
        'recordHistory': true,
      });
      Map<String, String> choose() => {
        for (final item in a.conflictItems)
          item.key: item.title.contains('主页')
              ? 'local'
              : item.options.singleWhere((option) => option.summary == '关闭').id,
      };
      final previousRevision = a.conflictRevision;
      final stale = choose();
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'changed-after-review',
        'recordHistory': true,
      });
      await a.synchronize(resolutions: stale);
      expect(a.status, '冲突内容已变化，请重新检查并选择');
      expect(a.conflictRevision, greaterThan(previousRevision));
      expect(f.gist.files, cloud);
      expect(f.file(a, 'sync-state-v2.json').readAsStringSync(), checkpoint);
      await a.synchronize(resolutions: choose());
      expect(a.status, '同步成功');
      await f.sync(b);
      expect(f.read(b, 'browser-settings.json'), {
        'homeUrl': 'changed-after-review',
        'recordHistory': false,
      });
      expect((await f.gist.state()).conflicts, isEmpty);
    },
  );

  test(
    'Offline unchanged records do not resurrect deletions; a new device sees tombstones',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'old',
        'recordHistory': true,
      });
      f.write(a, 'bookmarks.json', {'https://deleted.test': 'Delete me'});
      await f.sync(a);
      await f.sync(b);
      f.write(a, 'browser-settings.json', {'recordHistory': true});
      f.write(a, 'bookmarks.json', <String, String>{});
      await f.sync(a);
      f.write(b, 'browser-settings.json', {
        'homeUrl': 'old',
        'recordHistory': false,
      });
      await f.sync(b);
      await f.sync(a);
      final c = f.client('c');
      await f.sync(c);
      for (final client in [a, b, c]) {
        expect(f.read(client, 'browser-settings.json'), {
          'recordHistory': false,
        });
        expect((f.read(client, 'bookmarks.json') as Map)['bookmarks'], isEmpty);
      }
    },
  );

  test(
    'Lost upload acknowledgement preserves causal context and safely retries',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      f.write(a, 'browser-settings.json', {'homeUrl': 'first'});
      f.gist.loseResponse = true;
      await a.synchronize();
      expect(a.status, 'response lost');
      expect(f.file(a, 'sync-outbox-v2.json').existsSync(), isTrue);
      f.write(a, 'browser-settings.json', {'homeUrl': 'second'});
      await f.sync(a);
      expect(f.file(a, 'sync-outbox-v2.json').existsSync(), isFalse);
      final b = f.client('b');
      await f.sync(b);
      expect(f.read(b, 'browser-settings.json'), {'homeUrl': 'second'});
      expect(f.gist.files, hasLength(1));
    },
  );

  test('Truncated remote files are rejected without following raw URLs', () {
    final api = GistSyncApi('github', 'fixture', 'fixture');
    expect(
      () => api.content({
        'files': {
          syncFileName: {'truncated': true, 'content': 'incomplete'},
        },
      }),
      throwsA(isA<SyncFailure>()),
    );
  });
}
