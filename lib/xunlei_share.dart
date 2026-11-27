import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'cloud_share.dart';
import 'app_language.dart';

Future<void> showXunleiShare(BuildContext context, CloudShare share) async {
  final open = await showDialog<bool>(
    context: context,
    useRootNavigator: false,
    builder: (context) => AlertDialog(
      title: Text(appText('迅雷网盘分享')),
      content: Text(
        appText('打开迅雷官方分享页后，可以进入文件夹并勾选文件。请按页面提示保存所选文件，并在迅雷 App 里下载。'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(appText('取消')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(appText('打开分享页')),
        ),
      ],
    ),
  );
  if (open != true || !context.mounted) return;
  const channel = MethodChannel('clear_download/android_downloads');
  try {
    await channel.invokeMethod<void>('openXunleiShare', {
      'id': share.id,
      'passcode': share.passcode ?? '',
    });
  } on PlatformException {
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(appText('无法打开迅雷分享页，请检查系统浏览器后重试。'))));
  }
}
