import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';

import 'bookmark_store.dart';
import 'browser_passwords.dart';
import 'browser_sync.dart';
import 'browser_sync_page.dart';
import 'lightly_palette.dart';
import 'app_language.dart';
import 'app_version.dart';

class BrowserPreferences {
  static const _desktopSitePrefix = 'desktopSite:';

  const BrowserPreferences({
    this.homeUrl,
    this.openHomeInNewTabs = false,
    this.recordHistory = true,
  });

  final String? homeUrl;
  final bool openHomeInNewTabs;
  final bool recordHistory;

  static String? parseHomeUrl(String input) {
    final value = input.trim();
    if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;
    final uri = Uri.tryParse(value.contains('://') ? value : 'https://$value');
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri.toString();
  }

  static BrowserPreferences load(File? file) {
    if (file == null) return const BrowserPreferences();
    try {
      final data = _read(file);
      final storedUrl = data['homeUrl'];
      final url = storedUrl is String ? parseHomeUrl(storedUrl) : null;
      return BrowserPreferences(
        homeUrl: url,
        openHomeInNewTabs: url != null && data['openHomeInNewTabs'] == true,
        recordHistory: data['recordHistory'] != false,
      );
    } on FileSystemException {
      return const BrowserPreferences();
    }
  }

  void save(File? file) {
    if (file == null) return;
    _update(file, (data) {
      data['homeUrl'] = homeUrl;
      data['openHomeInNewTabs'] = openHomeInNewTabs;
      data['recordHistory'] = recordHistory;
    });
  }

  static Set<String> loadDesktopSites(File file) =>
      _enabledDesktopSites(_read(file));

  static Set<String> saveDesktopSite(File file, String site, bool enabled) =>
      _enabledDesktopSites(
        _update(file, (data) {
          data['$_desktopSitePrefix$site'] = enabled;
        }),
      );

  static void importDesktopSites(File file, Iterable<String> sites) {
    _update(file, (data) {
      for (final site in sites) {
        data.putIfAbsent('$_desktopSitePrefix$site', () => true);
      }
    });
  }

  // Each site is a settings field so different sites can sync independently.
  static Set<String> _enabledDesktopSites(Map<String, dynamic> data) => {
    for (final entry in data.entries)
      if (entry.key.startsWith(_desktopSitePrefix) && entry.value == true)
        entry.key.substring(_desktopSitePrefix.length),
  };

  static Map<String, dynamic> _read(File file) {
    try {
      final data = jsonDecode(file.readAsStringSync());
      return data is Map<String, dynamic> ? data : {};
    } on PathNotFoundException {
      return {};
    } on FormatException {
      return {};
    }
  }

  static Map<String, dynamic> _update(
    File file,
    void Function(Map<String, dynamic>) change,
  ) => withProfileFileWriteLock(file, () {
    final data = _read(file);
    final before = jsonEncode(data);
    change(data);
    final after = jsonEncode(data);
    if (after != before) {
      final temporary = File('${file.path}.$pid.tmp');
      temporary.writeAsStringSync(after, flush: true);
      temporary.renameSync(file.path);
    }
    return data;
  });
}

enum BrowserPrivacyPage {
  clearBrowsingData,
  privacyGuide,
  thirdPartyCookies,
  security,
  siteSettings,
}

class BrowserSettingsPage extends StatefulWidget {
  const BrowserSettingsPage({
    super.key,
    required this.preferences,
    required this.onSave,
    this.onOpenPrivacyPage,
    this.passwordPageRequest = 0,
    this.passwordPageSite,
    this.sync,
  });

  final BrowserPreferences preferences;
  final bool Function(BrowserPreferences) onSave;
  final ValueChanged<BrowserPrivacyPage>? onOpenPrivacyPage;
  final int passwordPageRequest;
  final String? passwordPageSite;
  final BrowserSync? sync;

  @override
  State<BrowserSettingsPage> createState() => _BrowserSettingsPageState();
}

class _BrowserSettingsPageState extends State<BrowserSettingsPage> {
  late final _home = TextEditingController(text: widget.preferences.homeUrl);
  final _search = TextEditingController();
  final _version = loadBundledAppVersion();
  String? _homeError;
  late String? _section = widget.passwordPageRequest != 0 ? 'passwords' : null;
  late int _seenLocalDataRevision;

  @override
  void initState() {
    super.initState();
    _seenLocalDataRevision = widget.sync?.localDataRevision ?? 0;
    widget.sync?.addListener(_onLocalDataReset);
  }

  void _onLocalDataReset() {
    final revision = widget.sync?.localDataRevision ?? 0;
    if (!mounted || revision == _seenLocalDataRevision) return;
    _seenLocalDataRevision = revision;
    setState(() {
      _home.clear();
      _homeError = null;
    });
  }

  @override
  void didUpdateWidget(covariant BrowserSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sync != widget.sync) {
      oldWidget.sync?.removeListener(_onLocalDataReset);
      widget.sync?.addListener(_onLocalDataReset);
      _seenLocalDataRevision = widget.sync?.localDataRevision ?? 0;
    }
    if (oldWidget.preferences.homeUrl != widget.preferences.homeUrl &&
        _home.text == (oldWidget.preferences.homeUrl ?? '')) {
      _home.text = widget.preferences.homeUrl ?? '';
    }
    if (oldWidget.passwordPageRequest != widget.passwordPageRequest) {
      _section = 'passwords';
    }
  }

  @override
  void dispose() {
    widget.sync?.removeListener(_onLocalDataReset);
    _home.dispose();
    _search.dispose();
    super.dispose();
  }

  void _saveHome() {
    final url = BrowserPreferences.parseHomeUrl(_home.text);
    if (url == null && _home.text.trim().isNotEmpty) {
      setState(() => _homeError = appText('请输入有效的 HTTP 或 HTTPS 网址'));
      return;
    }
    if (widget.onSave(
      BrowserPreferences(
        homeUrl: url,
        openHomeInNewTabs: url != null && widget.preferences.openHomeInNewTabs,
        recordHistory: widget.preferences.recordHistory,
      ),
    )) {
      _home.text = url ?? '';
      setState(() => _homeError = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(appText('主页设置已保存'))));
    }
  }

  static const _accent = LightlyPalette.primary;
  static const _ink = LightlyPalette.ink;
  static const _muted = LightlyPalette.mutedInk;
  static const _line = LightlyPalette.outline;

  Widget _card(IconData icon, String title, List<Widget> children) => Container(
    padding: const EdgeInsets.all(20),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _line),
      borderRadius: BorderRadius.circular(18),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0a322724),
          blurRadius: 12,
          offset: Offset(0, 4),
        ),
      ],
    ),
    child: Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: LightlyPalette.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: _accent, size: 19),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    color: _ink,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          ...children,
        ],
      ),
    ),
  );

  Widget _homeCard(BrowserPreferences preferences) {
    final address = TextField(
      controller: _home,
      keyboardType: TextInputType.url,
      onSubmitted: (_) => _saveHome(),
      decoration: InputDecoration(
        labelText: appText('主页网址'),
        hintText: 'https://example.com',
        errorText: _homeError,
        filled: true,
        fillColor: LightlyPalette.surface,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
    final save = FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: _accent,
        minimumSize: const Size(0, 46),
      ),
      onPressed: _saveHome,
      child: Text(appText('保存主页')),
    );
    return _card(Icons.home_outlined, appText('主页'), [
      Text(
        appText('选择「空白页」会显示「轻」的首页，选择「自定义主页」会打开保存的网址。'),
        style: TextStyle(color: _muted, height: 1.5),
      ),
      const SizedBox(height: 14),
      LayoutBuilder(
        builder: (context, constraints) {
          final inline =
              constraints.maxWidth >=
              410 * MediaQuery.textScalerOf(context).scale(1);
          if (inline) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: address),
                const SizedBox(width: 12),
                Padding(padding: const EdgeInsets.only(top: 5), child: save),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [address, const SizedBox(height: 10), save],
          );
        },
      ),
      const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Divider(color: _line),
      ),
      InputDecorator(
        decoration: InputDecoration(
          labelText: appText('启动、主页按钮和新标签页'),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<bool>(
            isDense: true,
            isExpanded: true,
            borderRadius: BorderRadius.circular(12),
            value: preferences.openHomeInNewTabs,
            items: [
              DropdownMenuItem(value: false, child: Text(appText('空白页'))),
              DropdownMenuItem(value: true, child: Text(appText('自定义主页'))),
            ],
            onChanged: preferences.homeUrl == null
                ? null
                : (value) {
                    if (value == null) return;
                    widget.onSave(
                      BrowserPreferences(
                        homeUrl: preferences.homeUrl,
                        openHomeInNewTabs: value,
                        recordHistory: preferences.recordHistory,
                      ),
                    );
                  },
          ),
        ),
      ),
    ]);
  }

  Widget _activityCard(BrowserPreferences preferences) =>
      _card(Icons.history, appText('活动'), [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(appText('记录浏览历史')),
          subtitle: Text(appText('关闭后仍可查看已有记录')),
          value: preferences.recordHistory,
          onChanged: (value) => widget.onSave(
            BrowserPreferences(
              homeUrl: preferences.homeUrl,
              openHomeInNewTabs: preferences.openHomeInNewTabs,
              recordHistory: value,
            ),
          ),
        ),
      ]);

  Widget _privacySection(double gutter) {
    final open = widget.onOpenPrivacyPage!;
    final items = [
      (
        Icons.delete_outline,
        appText('删除浏览数据'),
        appText('清除浏览历史、Cookie 和网页缓存'),
        BrowserPrivacyPage.clearBrowsingData,
      ),
      (
        Icons.rule_outlined,
        appText('隐私保护指南'),
        appText('逐步检查隐私和安全设置'),
        BrowserPrivacyPage.privacyGuide,
      ),
      (
        Icons.cookie_outlined,
        appText('第三方 Cookie'),
        appText('管理跨网站 Cookie 和例外规则'),
        BrowserPrivacyPage.thirdPartyCookies,
      ),
      (
        Icons.lock_outline,
        appText('安全'),
        appText('管理 HTTPS 安全连接设置'),
        BrowserPrivacyPage.security,
      ),
      (
        Icons.tune,
        appText('网站设置'),
        appText('管理位置、摄像头、麦克风和弹出式窗口等权限'),
        BrowserPrivacyPage.siteSettings,
      ),
    ];
    return SingleChildScrollView(
      padding: EdgeInsets.all(gutter),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: _card(Icons.shield_outlined, appText('隐私与安全'), [
            for (final (index, item) in items.indexed) ...[
              if (index > 0) const Divider(height: 1, color: _line),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(item.$1, color: _accent),
                title: Text(item.$2),
                subtitle: Text(item.$3),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => open(item.$4),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _homeAndActivity() => SingleChildScrollView(
    padding: const EdgeInsets.all(16),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final home = _homeCard(widget.preferences);
            final activity = _activityCard(widget.preferences);
            final wide =
                constraints.maxWidth >=
                860 * MediaQuery.textScalerOf(context).scale(1);
            return wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 5, child: home),
                      const SizedBox(width: 20),
                      Expanded(flex: 3, child: activity),
                    ],
                  )
                : Column(
                    children: [home, const SizedBox(height: 16), activity],
                  );
          },
        ),
      ),
    ),
  );

  Widget _settingsList() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final groups = [
      (
        title: '浏览器',
        items: [
          (id: 'home', label: '主页与活动', icon: Icons.home_outlined),
          if (widget.onOpenPrivacyPage != null)
            (id: 'privacy', label: '隐私与安全', icon: Icons.shield_outlined),
        ],
      ),
      (
        title: '数据与同步',
        items: [
          (id: 'passwords', label: '密码管理', icon: Icons.key_outlined),
          if (widget.sync != null)
            (id: 'sync', label: '同步', icon: Icons.sync_outlined),
        ],
      ),
      (
        title: '关于轻',
        items: [(id: 'version', label: '版本', icon: Icons.info_outline)],
      ),
    ];

    return FutureBuilder<String?>(
      future: _version,
      builder: (context, snapshot) {
        final buildType = appText(kReleaseMode ? '发布版' : '测试版');
        final version =
            snapshot.data ??
            (snapshot.connectionState == ConnectionState.done
                ? appText('未知')
                : null);
        final query = _search.text.trim().toLowerCase();
        final visible = [
          for (final group in groups)
            (
              title: group.title,
              items: group.items.where((item) {
                final terms = [
                  group.title,
                  appText(group.title),
                  item.label,
                  appText(item.label),
                  if (item.id == 'version' && version != null) version,
                  if (item.id == 'version') buildType,
                ];
                return terms.any((term) => term.toLowerCase().contains(query));
              }).toList(),
            ),
        ].where((group) => group.items.isNotEmpty);

        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              children: [
                TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: appText('搜索设置'),
                    prefixIcon: const Icon(Icons.search_rounded),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: appText('清除'),
                            onPressed: () => setState(_search.clear),
                            icon: const Icon(Icons.close_rounded),
                          ),
                    filled: true,
                    fillColor: colors.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                if (visible.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 36),
                    child: Text(
                      appText('没有匹配的设置'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ),
                for (final group in visible) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 24, 12, 8),
                    child: Semantics(
                      header: true,
                      child: Text(
                        appText(group.title),
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  Material(
                    color: colors.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(color: colors.outlineVariant),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        for (final (index, item) in group.items.indexed) ...[
                          if (index > 0)
                            const Divider(height: 1, indent: 52, endIndent: 16),
                          ListTile(
                            minTileHeight: 60,
                            leading: Icon(
                              item.icon,
                              color: colors.primary,
                              size: 21,
                            ),
                            title: Text(appText(item.label)),
                            subtitle: item.id == 'version'
                                ? Wrap(
                                    spacing: 8,
                                    children: [
                                      if (version != null) Text(version),
                                      Text(buildType),
                                    ],
                                  )
                                : null,
                            trailing: item.id == 'version'
                                ? null
                                : Icon(
                                    Icons.chevron_right_rounded,
                                    color: colors.onSurfaceVariant,
                                  ),
                            onTap: item.id == 'version'
                                ? null
                                : () {
                                    FocusScope.of(context).unfocus();
                                    setState(() => _section = item.id);
                                  },
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final title = switch (_section) {
      'home' => '主页与活动',
      'privacy' => '隐私与安全',
      'passwords' => '密码管理',
      'sync' => '同步',
      _ => '浏览器设置',
    };
    final content = switch (_section) {
      'home' => _homeAndActivity(),
      'privacy' when widget.onOpenPrivacyPage != null => _privacySection(16),
      'passwords' => ListenableBuilder(
        listenable: widget.sync ?? const AlwaysStoppedAnimation(0),
        builder: (context, _) => BrowserPasswordsPage(
          key: ValueKey((
            widget.sync?.lastSync,
            widget.sync?.localDataRevision,
          )),
          siteRequest: widget.passwordPageRequest,
          requestedSite: widget.passwordPageSite,
        ),
      ),
      'sync' when widget.sync != null => BrowserSyncPage(sync: widget.sync!),
      _ => _settingsList(),
    };
    return PopScope(
      canPop: _section == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _section != null) setState(() => _section = null);
      },
      child: Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
        appBar: AppBar(
          centerTitle: true,
          title: Text(appText(title)),
          leading: _section == null
              ? null
              : BackButton(onPressed: () => setState(() => _section = null)),
        ),
        body: SafeArea(top: false, child: content),
      ),
    );
  }
}
