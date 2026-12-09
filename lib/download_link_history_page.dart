import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'download_link_history.dart';

class DownloadLinkHistoryPage extends StatelessWidget {
  const DownloadLinkHistoryPage({super.key, required this.history});

  final DownloadLinkHistory history;

  Future<void> _copyAddress(BuildContext context, String address) async {
    var message = '下载链接已复制';
    try {
      await Clipboard.setData(ClipboardData(text: address));
    } on Exception {
      message = '复制下载链接失败';
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(appText(message))));
  }

  void _change(BuildContext context, VoidCallback action) {
    try {
      action();
    } on Exception {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(appText('无法保存历史下载，请重试'))));
    }
  }

  Future<void> _clear(BuildContext context) async {
    final confirm = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(appText('清空历史下载？')),
        content: Text(appText('将清空保存的下载链接。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(appText('清空')),
          ),
        ],
      ),
    );
    if (confirm == true && context.mounted) _change(context, history.clear);
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: history,
      builder: (context, _) {
        List<DownloadLinkEntry> entries = [];
        var readFailed = false;
        try {
          entries = history.load();
        } on Exception {
          readFailed = true;
        }
        return Scaffold(
          backgroundColor: colors.surface,
          appBar: AppBar(
            backgroundColor: colors.surface,
            centerTitle: true,
            title: Text(appText('历史下载')),
            actions: [
              TextButton(
                onPressed: entries.isEmpty ? null : () => _clear(context),
                child: Text(appText('清空')),
              ),
            ],
          ),
          body: SafeArea(
            top: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: entries.isEmpty
                    ? Text(
                        appText(readFailed ? '无法读取历史下载' : '暂无历史下载'),
                        style: TextStyle(color: colors.onSurfaceVariant),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                        itemCount: entries.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final entry = entries[index];
                          return ListTile(
                            leading: Icon(
                              Icons.download_outlined,
                              color: colors.primary,
                            ),
                            title: Text(
                              entry.name.isEmpty ? entry.address : entry.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: entry.name.isEmpty
                                ? null
                                : Text(
                                    entry.address,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                            trailing: IconButton(
                              tooltip: appText('删除下载链接记录'),
                              icon: const Icon(Icons.delete_outline_rounded),
                              onPressed: () => _change(
                                context,
                                () => history.remove(entry.address),
                              ),
                            ),
                            onTap: () => Navigator.pop(context, entry.address),
                            onLongPress: () =>
                                _copyAddress(context, entry.address),
                          );
                        },
                      ),
              ),
            ),
          ),
        );
      },
    );
  }
}
