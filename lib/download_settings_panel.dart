import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'download_settings.dart';

class DownloadSettingsPanel extends StatelessWidget {
  const DownloadSettingsPanel({
    super.key,
    required this.settings,
    required this.saving,
    required this.directoryLabel,
    required this.showPublicFolderOption,
    required this.onOpenDirectory,
    required this.onOpenCloudSessions,
    required this.onUpdate,
    this.appVersion,
    this.errorMessage,
  });

  final DownloadSettings settings;
  final bool saving;
  final String directoryLabel;
  final bool showPublicFolderOption;
  final VoidCallback onOpenDirectory;
  final VoidCallback onOpenCloudSessions;
  final Future<void> Function(DownloadSettings Function(DownloadSettings))
  onUpdate;
  final String? appVersion;
  final String? errorMessage;

  Future<int?> _chooseDownloadCount(
    BuildContext context,
    String title,
    int value,
    List<int> choices,
  ) => showModalBottomSheet<int>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheet) => FractionallySizedBox(
      heightFactor: .66,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(title, style: Theme.of(sheet).textTheme.titleMedium),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: choices.length,
              itemBuilder: (context, index) {
                final count = choices[index];
                return ListTile(
                  title: Text(count.toString()),
                  selected: count == value,
                  trailing: count == value
                      ? const Icon(Icons.check_rounded)
                      : null,
                  onTap: () => Navigator.pop(sheet, count),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );

  Future<void> _editHttpLimit(BuildContext context) async {
    var input = settings.httpLimitKiB.toString();
    String? error;
    final limit = await showDialog<int>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(appText('全局 HTTP 限速')),
          content: TextFormField(
            initialValue: input,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(7),
            ],
            onChanged: (value) => input = value,
            decoration: InputDecoration(
              suffixText: 'KiB/s',
              helperText: appText('所有 HTTP 任务共享，0 表示不限速'),
              helperMaxLines: 2,
              errorText: error,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('取消')),
            ),
            FilledButton(
              onPressed: () {
                final value = int.tryParse(input);
                if (value != null && value >= 0 && value <= 1048576) {
                  Navigator.pop(dialogContext, value);
                } else {
                  update(() => error = appText('请输入 0 到 1048576 之间的整数'));
                }
              },
              child: Text(appText('保存')),
            ),
          ],
        ),
      ),
    );
    if (limit != null) {
      await onUpdate((current) => current.copyWith(httpLimitKiB: limit));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget separator() => Divider(height: 1, color: colors.outlineVariant);
    Widget option(
      String label,
      String value,
      VoidCallback onTap, {
      String? detail,
    }) => ListTile(
      minVerticalPadding: 16,
      title: Text(label),
      subtitle: detail == null ? null : Text(detail),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(value, style: TextStyle(color: colors.onSurfaceVariant)),
          const SizedBox(width: 8),
          const Icon(Icons.chevron_right_rounded),
        ],
      ),
      onTap: saving ? null : onTap,
    );
    Widget toggle(
      String label,
      bool value,
      ValueChanged<bool> onChanged, {
      String? detail,
    }) => SwitchListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      title: Text(label),
      subtitle: detail == null ? null : Text(detail),
      value: value,
      onChanged: saving ? null : onChanged,
    );

    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        ListTile(
          minVerticalPadding: 16,
          title: Text(appText('网盘登录会话')),
          subtitle: Text(appText('管理夸克和 UC 网盘的登录会话')),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: onOpenCloudSessions,
        ),
        separator(),
        ListTile(
          minVerticalPadding: 16,
          title: Text(appText('下载目录')),
          subtitle: Text(
            directoryLabel,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: onOpenDirectory,
        ),
        separator(),
        if (showPublicFolderOption) ...[
          toggle(
            settings.folder.treeUri == null
                ? appText('保存到手机 Download')
                : appText('保存到所选手机文件夹'),
            settings.saveToPublicDownloads,
            (value) => onUpdate(
              (current) => current.copyWith(
                saveToPublicDownloads: value,
                folder: const DownloadFolder(),
              ),
            ),
            detail: appText('新下载完成后可在系统文件管理器中查看'),
          ),
          separator(),
        ],
        toggle(
          appText('仅 Wi-Fi 下载'),
          settings.wifiOnly,
          (value) => onUpdate((current) => current.copyWith(wifiOnly: value)),
        ),
        separator(),
        option(appText('下载线程数'), settings.connections.toString(), () async {
          final count = await _chooseDownloadCount(
            context,
            appText('下载线程数'),
            settings.connections,
            DownloadSettings.connectionChoices(settings.connections),
          );
          if (count != null) {
            await onUpdate((current) => current.copyWith(connections: count));
          }
        }),
        separator(),
        toggle(
          appText('下载完成提示'),
          settings.notifyOnCompletion,
          (value) => onUpdate(
            (current) => current.copyWith(notifyOnCompletion: value),
          ),
        ),
        separator(),
        ExpansionTile(
          title: Text(appText('高级下载设置')),
          shape: const Border(),
          collapsedShape: const Border(),
          children: [
            option(
              appText('全局 HTTP 限速'),
              settings.httpLimitKiB == 0
                  ? appText('不限速')
                  : '${settings.httpLimitKiB} KiB/s',
              () => _editHttpLimit(context),
            ),
            option(
              appText('最大同时下载任务数'),
              settings.taskLimit.toString(),
              () async {
                final count = await _chooseDownloadCount(
                  context,
                  appText('最大同时下载任务数'),
                  settings.taskLimit,
                  List.generate(
                    DownloadSettings.maxTaskLimit,
                    (index) => index + 1,
                  ),
                );
                if (count != null) {
                  await onUpdate(
                    (current) => current.copyWith(taskLimit: count),
                  );
                }
              },
              detail: appText('普通下载和分片视频队列各自使用此上限'),
            ),
          ],
        ),
        if (appVersion case final version?) ...[
          separator(),
          ListTile(title: Text(appText('版本')), subtitle: Text(version)),
        ],
        if (errorMessage case final message?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(message, style: TextStyle(color: colors.error)),
          ),
      ],
    );
  }
}
