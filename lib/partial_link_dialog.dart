import 'package:flutter/material.dart';

import 'app_language.dart';
import 'transfer_format.dart';

Uri? _sourceUri(String? value) {
  if (value == null ||
      value.contains(RegExp(r'[\x00-\x20\\]')) ||
      !(value.startsWith('https://') || value.startsWith('http://'))) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
  return uri;
}

typedef PartialResumeChoice = ({String url, bool skipRemote});

const skipRemoteLabel = '跳过本次远程核对';
const skipRemoteWarning =
    '仅当新旧文件是同一版本时才直接续传。仍会检查文件大小、分段范围和已有的本地校验值，但版本不同可能导致文件损坏。';

Future<PartialResumeChoice?> showPartialResumeDialog(
  BuildContext context, {
  required Map manifest,
  String? recovered,
}) {
  final name = manifest['name'] as String;
  final done = manifest['completed'] as int;
  final total = manifest['total'] as int;
  final source = manifest['source'] as String?;
  final original = _sourceUri(source) != null ? source : recovered;
  final uri = _sourceUri(original);
  var skipRemote = false;
  var manual = uri == null;
  var replacement = '';
  final form = GlobalKey<FormState>();

  return showDialog<PartialResumeChoice>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: Text(appText('导入续传文件')),
        scrollable: true,
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: done / total),
              const SizedBox(height: 8),
              Text(
                '${formatTransferBytes(done)} / ${formatTransferBytes(total)} · ${(100 * done / total).toStringAsFixed(1)}%',
              ),
              const SizedBox(height: 16),
              if (uri != null) ...[
                Row(
                  children: [
                    Icon(
                      Icons.link,
                      size: 18,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(uri.origin, textDirection: TextDirection.ltr),
                    ),
                    TextButton(
                      onPressed: () => update(() {
                        manual = !manual;
                        replacement = '';
                      }),
                      child: Text(appText(manual ? '使用原链接' : '更换链接')),
                    ),
                  ],
                ),
                if (source == null) Text(appText('已从本机的匹配任务找回下载链接。')),
              ] else
                Text(appText('文件未携带可用链接。请在原设备重新导出并携带链接，或粘贴同一文件的直链。')),
              if (manual) ...[
                const SizedBox(height: 12),
                TextFormField(
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(
                    labelText: appText('同一文件的 HTTP 或 HTTPS 直链'),
                  ),
                  onChanged: (v) => replacement = v.trim(),
                  validator: (v) => _sourceUri(v?.trim()) == null
                      ? appText('请输入有效的下载直链')
                      : null,
                ),
              ],
              const SizedBox(height: 12),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(appText(skipRemoteLabel)),
                value: skipRemote,
                onChanged: (value) => update(() => skipRemote = value ?? false),
              ),
              if (skipRemote)
                Text(
                  appText(skipRemoteWarning),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                )
              else
                Text(
                  appText(
                    '请只导入可信文件。原文件会保留。换链或缺少校验信息时，会重新读取已下载的内容进行比对，可能消耗较多流量。',
                  ),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                // Keep the exact signature and query encoding used by the sender.
                Navigator.pop(ctx, (
                  url: manual ? replacement : original!,
                  skipRemote: skipRemote,
                ));
              }
            },
            child: Text(appText(skipRemote ? '直接续传' : '继续下载')),
          ),
        ],
      ),
    ),
  );
}
