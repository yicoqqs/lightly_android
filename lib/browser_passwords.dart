import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'lightly_palette.dart';
import 'app_language.dart';

typedef BrowserLogin = ({String id, String site, String username});

const _credentials = MethodChannel('clear_download/browser_passwords');

Future<List<BrowserLogin>> loadBrowserLogins() async {
  final records = await _credentials.invokeListMethod<Map>('list') ?? [];
  return [
    for (final record in records)
      (
        id: record['id'] as String,
        site: record['site'] as String,
        username: record['username'] as String,
      ),
  ]..sort((a, b) {
    final siteOrder = a.site.compareTo(b.site);
    return siteOrder == 0 ? a.username.compareTo(b.username) : siteOrder;
  });
}

/// Stores a site login in the platform credential store.
Future<void> saveBrowserLogin({
  required String site,
  required String username,
  required String password,
}) async {
  await _credentials.invokeMethod<void>('save', {
    'id': _newLoginId(),
    'site': site,
    'username': username,
    'password': password,
  });
}

String _newLoginId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String? _origin(String input) {
  final value = input.trim();
  if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;
  final uri = Uri.tryParse(value.contains('://') ? value : 'https://$value');
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      (uri.scheme != 'https' && uri.scheme != 'http')) {
    return null;
  }
  final origin = uri.origin;
  return origin.length <= 256 ? origin : null;
}

class BrowserPasswordsPage extends StatefulWidget {
  const BrowserPasswordsPage({
    super.key,
    this.siteRequest = 0,
    this.requestedSite,
  });

  final int siteRequest;
  final String? requestedSite;

  @override
  State<BrowserPasswordsPage> createState() => _BrowserPasswordsPageState();
}

class _BrowserPasswordsPageState extends State<BrowserPasswordsPage> {
  List<BrowserLogin> _entries = [];
  final _search = TextEditingController();
  late String? _site = _origin(widget.requestedSite ?? '');
  String _query = '';
  bool _loading = true;
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant BrowserPasswordsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.siteRequest != widget.siteRequest) {
      _site = _origin(widget.requestedSite ?? '');
      _query = '';
      _search.clear();
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final entries = await loadBrowserLogins();
      if (mounted) setState(() => _entries = entries);
    } on PlatformException {
      if (mounted) setState(() => _loadFailed = true);
    } on MissingPluginException {
      if (mounted) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openEditor([BrowserLogin? login]) async {
    final saved = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (_) =>
          _LoginDialog(login: login, entries: _entries, site: _site),
    );
    if (mounted && saved == true) await _load();
  }

  Future<void> _delete(BrowserLogin login) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => AlertDialog(
        title: Text(appText('删除已保存的密码？')),
        content: Text('${login.site}\n${login.username}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(appText('取消')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(appText('删除')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await _credentials.invokeMethod<void>('delete', {'id': login.id});
      if (mounted) await _load();
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法删除密码，请重试'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final visible = _entries
        .where(
          (login) =>
              (_site == null || login.site == _site) &&
              (login.site.toLowerCase().contains(_query) ||
                  login.username.toLowerCase().contains(_query)),
        )
        .toList();
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                runSpacing: 8,
                spacing: 12,
                children: [
                  Text(
                    appText('密码管理'),
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _loading || _loadFailed ? null : _openEditor,
                        icon: const Icon(Icons.add, size: 18),
                        label: Text(appText('添加密码')),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                appText('密码保存在此设备，可按站点或账号搜索。'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _search,
                onChanged: (value) =>
                    setState(() => _query = value.trim().toLowerCase()),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: appText('搜索站点或账号'),
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: colors.surface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              if (_site case final site?)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: InputChip(
                      avatar: const Icon(Icons.language, size: 16),
                      label: Text(site, overflow: TextOverflow.ellipsis),
                      deleteButtonTooltipMessage: appText('显示所有站点'),
                      onDeleted: () => setState(() => _site = null),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _loadFailed
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(appText('无法读取 Windows 凭据')),
                            TextButton(
                              onPressed: _load,
                              child: Text(appText('重试')),
                            ),
                          ],
                        ),
                      )
                    : visible.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _query.isEmpty
                                  ? Icons.lock_outline
                                  : Icons.search_off,
                              size: 36,
                              color: colors.onSurfaceVariant,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              _query.isNotEmpty
                                  ? appText('没有匹配的密码')
                                  : _site != null
                                  ? appText('当前站点还没有保存的密码')
                                  : appText('还没有保存的密码'),
                            ),
                          ],
                        ),
                      )
                    : ListView.separated(
                        itemCount: visible.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final login = visible[index];
                          return Material(
                            color: colors.surface,
                            borderRadius: BorderRadius.circular(12),
                            clipBehavior: Clip.antiAlias,
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 6,
                              ),
                              leading: Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: LightlyPalette.primaryContainer,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                padding: const EdgeInsets.all(9),
                                child: _PasswordSiteIcon(site: login.site),
                              ),
                              title: Text(
                                login.site,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(
                                login.username.isEmpty
                                    ? appText('未保存账号')
                                    : login.username,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () => _openEditor(login),
                              trailing: Theme(
                                data: theme.copyWith(
                                  hoverColor: LightlyPalette.surfaceLow,
                                  focusColor: LightlyPalette.primaryContainer,
                                  splashColor: LightlyPalette.primary
                                      .withValues(alpha: .14),
                                ),
                                child: PopupMenuButton<String>(
                                  tooltip: appText('密码操作'),
                                  color: Colors.white,
                                  surfaceTintColor: Colors.transparent,
                                  shadowColor: const Color(0x24322724),
                                  elevation: 6,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(14),
                                    side: const BorderSide(
                                      color: LightlyPalette.outline,
                                    ),
                                  ),
                                  onSelected: (action) {
                                    if (action == 'edit') {
                                      _openEditor(login);
                                    } else {
                                      _delete(login);
                                    }
                                  },
                                  itemBuilder: (_) => [
                                    PopupMenuItem(
                                      value: 'edit',
                                      child: Row(
                                        children: [
                                          Icon(
                                            Icons.edit_outlined,
                                            size: 18,
                                            color: LightlyPalette.primary,
                                          ),
                                          SizedBox(width: 12),
                                          Text(
                                            appText('查看或编辑'),
                                            style: TextStyle(
                                              color: LightlyPalette.ink,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    PopupMenuItem(
                                      value: 'delete',
                                      child: Row(
                                        children: [
                                          Icon(
                                            Icons.delete_outline,
                                            size: 18,
                                            color: Color(0xffae3545),
                                          ),
                                          SizedBox(width: 12),
                                          Text(
                                            appText('删除'),
                                            style: TextStyle(
                                              color: Color(0xffae3545),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LoginDialog extends StatefulWidget {
  const _LoginDialog({required this.login, required this.entries, this.site});

  final BrowserLogin? login;
  final List<BrowserLogin> entries;
  final String? site;

  @override
  State<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends State<_LoginDialog> {
  final _form = GlobalKey<FormState>();
  late final _site = TextEditingController(
    text: widget.login?.site ?? widget.site,
  );
  late final _username = TextEditingController(text: widget.login?.username);
  final _password = TextEditingController();
  bool _loading = false;
  bool _readFailed = false;
  bool _saving = false;
  bool _revealed = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    final login = widget.login;
    if (login != null) _read(login);
  }

  Future<void> _read(BrowserLogin login) async {
    _loading = true;
    try {
      final value = await _credentials.invokeMethod<String>('read', {
        'id': login.id,
      });
      if (mounted) _password.text = value ?? '';
    } on PlatformException {
      if (mounted) _readFailed = true;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _site.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    final site = _origin(_site.text)!;
    final username = _username.text.trim();
    if (widget.entries.any(
      (entry) =>
          entry.id != widget.login?.id &&
          entry.site == site &&
          entry.username == username,
    )) {
      setState(() => _message = appText('此站点已保存同一账号，请编辑已有记录'));
      return;
    }
    setState(() {
      _saving = true;
      _message = null;
    });
    try {
      final id = widget.login?.id ?? _newLoginId();
      await _credentials.invokeMethod<void>('save', {
        'id': id,
        'site': site,
        'username': username,
        'password': _password.text,
      });
      if (mounted) Navigator.pop(context, true);
    } on PlatformException {
      if (mounted) setState(() => _message = appText('无法保存密码，请重试'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _copyPassword() async {
    if (_password.text.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: _password.text));
      if (mounted) setState(() => _message = appText('密码已复制到系统剪贴板'));
    } on PlatformException {
      if (mounted) setState(() => _message = appText('无法复制密码'));
    }
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final canEdit = !_loading && !_readFailed && !_saving;
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
        contentPadding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
        actionsPadding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: LightlyPalette.primaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(
                Icons.key_outlined,
                color: LightlyPalette.primary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                widget.login == null ? appText('添加密码') : appText('查看或编辑密码'),
              ),
            ),
          ],
        ),
        scrollable: true,
        content: SizedBox(
          width: 460,
          child: Form(
            key: _form,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: _site,
                  enabled: canEdit,
                  autofocus: widget.login == null,
                  decoration: InputDecoration(
                    prefixIcon: Icon(Icons.language_outlined),
                    labelText: appText('站点'),
                    hintText: 'https://example.com',
                  ),
                  validator: (value) {
                    final origin = _origin(value ?? '');
                    return origin == null
                        ? appText('请输入有效的 HTTP 或 HTTPS 网址')
                        : null;
                  },
                ),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _username,
                  enabled: canEdit,
                  decoration: InputDecoration(
                    prefixIcon: Icon(Icons.person_outline),
                    labelText: appText('账号（可选）'),
                  ),
                  validator: (value) {
                    final username = (value ?? '').trim();
                    return username.length > 513
                        ? appText('账号最多 513 个字符')
                        : null;
                  },
                ),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _password,
                  enabled: canEdit,
                  obscureText: !_revealed,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.lock_outline),
                    labelText: appText('密码'),
                    suffixIcon: IconButton(
                      tooltip: _revealed ? appText('隐藏密码') : appText('显示密码'),
                      onPressed: canEdit
                          ? () => setState(() => _revealed = !_revealed)
                          : null,
                      icon: Icon(
                        _revealed ? Icons.visibility_off : Icons.visibility,
                      ),
                    ),
                  ),
                  validator: (value) {
                    final password = value ?? '';
                    if (password.isEmpty) return appText('请输入密码');
                    if (utf8.encode(password).length > 2560)
                      return appText('密码过长');
                    return null;
                  },
                ),
                if (_loading)
                  const LinearProgressIndicator()
                else if (_readFailed)
                  Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text(appText('无法读取密码，请关闭后重试')),
                  ),
                if (widget.login != null && canEdit)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: _copyPassword,
                      icon: const Icon(Icons.copy_outlined, size: 16),
                      label: Text(appText('复制密码')),
                    ),
                  ),
                if (_message case final message?)
                  Semantics(liveRegion: true, child: Text(message)),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: canEdit ? _save : null,
            child: Text(_saving ? appText('正在保存…') : appText('保存')),
          ),
        ],
      ),
    );
  }
}

class _PasswordSiteIcon extends StatefulWidget {
  const _PasswordSiteIcon({required this.site});
  final String site;

  @override
  State<_PasswordSiteIcon> createState() => _PasswordSiteIconState();
}

class _PasswordSiteIconState extends State<_PasswordSiteIcon> {
  static final _cache = <String, Future<Uint8List?>>{};
  late Future<Uint8List?> _icon = _load();

  Future<Uint8List?> _load() {
    final origin = _origin(widget.site);
    if (origin == null) return Future.value();
    if (_cache.length >= 128) _cache.remove(_cache.keys.first);
    return _cache.putIfAbsent(origin, () async {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4);
      try {
        final request = await client
            .getUrl(Uri.parse(origin).resolve('/favicon.ico'))
            .timeout(const Duration(seconds: 4));
        final response = await request.close().timeout(
          const Duration(seconds: 4),
        );
        if (response.statusCode != 200 || response.contentLength > 262144) {
          return null;
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(
          const Duration(seconds: 4),
        )) {
          if (bytes.length + chunk.length > 262144) return null;
          bytes.add(chunk);
        }
        return bytes.length == 0 ? null : bytes.takeBytes();
      } on Exception {
        return null;
      } finally {
        client.close(force: true);
      }
    });
  }

  @override
  void didUpdateWidget(covariant _PasswordSiteIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.site != widget.site) _icon = _load();
  }

  Widget _fallback() => Image.asset(
    'assets/red-pony-swallow.png',
    width: 22,
    height: 22,
    excludeFromSemantics: true,
  );

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return FutureBuilder<Uint8List?>(
      future: _icon,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (snapshot.connectionState != ConnectionState.done || bytes == null) {
          return _fallback();
        }
        return Image.memory(
          bytes,
          width: 22,
          height: 22,
          excludeFromSemantics: true,
          errorBuilder: (_, _, _) => _fallback(),
        );
      },
    );
  }
}
