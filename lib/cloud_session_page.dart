import 'package:flutter/material.dart';

import 'app_language.dart';
import 'cloud_session_card.dart';
import 'quark_login_platform.dart';
import 'quark_session_sync.dart';
import 'quark_share.dart';
import 'uc_session_card.dart';

class CloudSessionPage extends StatefulWidget {
  const CloudSessionPage({super.key, required this.quark});

  final QuarkLoginPlatform quark;

  @override
  State<CloudSessionPage> createState() => _CloudSessionPageState();
}

class _CloudSessionPageState extends State<CloudSessionPage> {
  late Future<String?> _account = widget.quark.account();
  String? _operation;
  String? _error;

  @override
  void initState() {
    super.initState();
    syncedQuarkSessionRevision.addListener(_reload);
  }

  @override
  void dispose() {
    syncedQuarkSessionRevision.removeListener(_reload);
    super.dispose();
  }

  void _reload() => setState(() {
    _error = null;
    _account = widget.quark.account();
  });

  Future<void> _signIn() async {
    if (_operation != null) return;
    setState(() {
      _operation = appText('正在等待夸克登录…');
      _error = null;
    });
    try {
      final cookie = await widget.quark.openBrowser();
      if (cookie == null || !mounted) return;
      final client = QuarkShareClient();
      try {
        final name = await client.accountNickname(cookie);
        if (!mounted) return;
        final saved = await widget.quark.save(name, cookie);
        if (mounted) setState(() => _account = Future.value(saved));
      } finally {
        client.close();
      }
    } catch (_) {
      if (mounted) setState(() => _error = appText('无法登录或保存夸克会话，请重试。'));
    } finally {
      if (mounted) setState(() => _operation = null);
    }
  }

  Future<void> _clear() async {
    if (_operation != null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => AlertDialog(
        title: Text(appText('清除夸克登录会话？')),
        content: Text(appText('清除后，夸克分享会以游客身份获取下载链接。启用同步时，这次清除也会同步到其他设备。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(appText('清除')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _operation != null) return;
    setState(() {
      _operation = appText('正在清除会话…');
      _error = null;
    });
    try {
      await widget.quark.clear();
      if (mounted) setState(() => _account = Future.value(null));
    } catch (_) {
      if (mounted) setState(() => _error = appText('无法清除夸克会话，请重试。'));
    } finally {
      if (mounted) setState(() => _operation = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(
        centerTitle: true,
        backgroundColor: colors.surfaceContainerLow,
        title: Text(
          appText('网盘登录会话'),
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 576),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                FutureBuilder<String?>(
                  future: _account,
                  builder: (context, snapshot) {
                    final loading =
                        snapshot.connectionState != ConnectionState.done;
                    final busy = loading || _operation != null;
                    final account = snapshot.data;
                    return CloudSessionCard(
                      title: appText('夸克网盘'),
                      icon: Icons.cloud_outlined,
                      saved: account != null,
                      status: loading || snapshot.hasError
                          ? null
                          : appText(account == null ? '游客模式' : '已保存登录会话'),
                      subtitle: account,
                      message: loading ? appText('正在读取本机会话…') : _operation,
                      error:
                          _error ??
                          (snapshot.hasError ? appText('无法读取本机会话') : null),
                      busy: busy,
                      actions: [
                        FilledButton(
                          onPressed: busy ? null : _signIn,
                          child: Text(
                            appText(account == null ? '登录夸克' : '更新会话'),
                          ),
                        ),
                        if (account != null || snapshot.hasError)
                          OutlinedButton(
                            onPressed: busy ? null : _clear,
                            child: Text(appText('清除会话')),
                          ),
                        if (snapshot.hasError)
                          TextButton(
                            onPressed: busy ? null : _reload,
                            child: Text(appText('重新读取')),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 12),
                UcSessionCard(engine: widget.quark.engine),
                const SizedBox(height: 12),
                CloudSessionCard(
                  title: appText('蓝奏云'),
                  icon: Icons.cloud_download_outlined,
                  accent: CloudSessionAccent.neutral,
                  subtitle: appText('分享下载免登录'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
