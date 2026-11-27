import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'app_language.dart';

class BrowserPermissionOverview extends StatefulWidget {
  const BrowserPermissionOverview({
    super.key,
    required this.channel,
    required this.tabId,
  });

  final MethodChannel channel;
  final int tabId;

  @override
  State<BrowserPermissionOverview> createState() =>
      _BrowserPermissionOverviewState();
}

class _BrowserPermissionOverviewState extends State<BrowserPermissionOverview> {
  static const _labels = {
    'microphone': '麦克风',
    'camera': '摄像头',
    'location': '位置',
    'popups': '弹出式窗口',
  };

  List<Map<Object?, Object?>>? _rules;
  String _permission = '';
  String _decision = '';
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final rows = await widget.channel.invokeListMethod<Map<Object?, Object?>>(
        'sitePermissionRules',
        {'id': widget.tabId},
      );
      if (mounted) {
        setState(() {
          _rules = rows ?? [];
          _error = null;
        });
      }
    } on PlatformException {
      if (mounted) setState(() => _error = appText('无法读取网站权限规则'));
    } on MissingPluginException {
      if (mounted) setState(() => _error = appText('当前版本无法读取网站权限规则'));
    }
  }

  Future<void> _remove(Map<Object?, Object?> row) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.channel.invokeMethod<void>('removeSitePermissionRule', {
        'id': widget.tabId,
        'permission': row['permission'],
        'pattern': row['pattern'],
        'decision': row['decision'],
      });
      if (mounted) await _refresh();
    } on PlatformException {
      if (mounted) setState(() => _error = appText('无法撤销此规则，请刷新后重试'));
    } on MissingPluginException {
      if (mounted) setState(() => _error = appText('当前版本无法撤销此规则'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _site(String pattern) {
    if (pattern.endsWith(',*')) return pattern.substring(0, pattern.length - 2);
    return pattern.replaceFirst(',', ' · ');
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final visible =
        (_rules ?? []).where((row) {
          return (_permission.isEmpty || row['permission'] == _permission) &&
              (_decision.isEmpty || row['decision'] == _decision);
        }).toList()..sort(
          (a, b) => (a['pattern'] as String).compareTo(b['pattern'] as String),
        );

    return AlertDialog(
      title: Text(appText('网站权限总览')),
      content: SizedBox(
        width: 540,
        height: 390,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(appText('撤销规则后，该网站将使用浏览器默认权限。')),
            Wrap(
              spacing: 20,
              children: [
                DropdownButton<String>(
                  value: _permission,
                  onChanged: (value) => setState(() => _permission = value!),
                  items: [
                    DropdownMenuItem(value: '', child: Text(appText('所有权限'))),
                    for (final permission in _labels.entries)
                      DropdownMenuItem(
                        value: permission.key,
                        child: Text(appText(permission.value)),
                      ),
                  ],
                ),
                DropdownButton<String>(
                  value: _decision,
                  onChanged: (value) => setState(() => _decision = value!),
                  items: [
                    DropdownMenuItem(value: '', child: Text(appText('所有状态'))),
                    DropdownMenuItem(
                      value: 'allow',
                      child: Text(appText('已允许')),
                    ),
                    DropdownMenuItem(
                      value: 'block',
                      child: Text(appText('已阻止')),
                    ),
                  ],
                ),
              ],
            ),
            if ((_rules == null && _error == null) || _busy)
              const LinearProgressIndicator(),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Text(_rules == null ? '' : appText('没有符合条件的权限规则')),
                    )
                  : ListView.builder(
                      itemCount: visible.length,
                      itemBuilder: (_, index) {
                        final row = visible[index];
                        final site = _site(row['pattern'] as String);
                        final permission = appText(
                          _labels[row['permission']] ?? '',
                        );
                        final state = row['decision'] == 'allow'
                            ? appText('已允许')
                            : appText('已阻止');
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(site),
                          subtitle: Text('$permission · $state'),
                          trailing: TextButton(
                            onPressed: _busy || row['writable'] != true
                                ? null
                                : () => _remove(row),
                            child: Text(appText('撤销规则')),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : _refresh,
          child: Text(appText('刷新')),
        ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(appText('关闭')),
        ),
      ],
    );
  }
}
