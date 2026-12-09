import 'package:flutter/material.dart';

import 'android_storage.dart';
import 'bilibili_video.dart';
import 'transfer_format.dart';

import 'video_download_dialog.dart';
import 'app_language.dart';

class BilibiliVideoDialog extends StatefulWidget {
  const BilibiliVideoDialog({
    super.key,
    required this.link,
    this.forCasting = false,
    this.onPreviewReady,
  });

  final BilibiliLink link;
  final bool forCasting;
  final ValueChanged<String>? onPreviewReady;

  @override
  State<BilibiliVideoDialog> createState() => _BilibiliVideoDialogState();
}

class _BilibiliVideoDialogState extends State<BilibiliVideoDialog> {
  BilibiliClient _client = BilibiliClient();
  late Future<BilibiliVideo> _inspection;
  Future<BilibiliMedia>? _media;
  int _selected = 0;
  int? _quality;
  Map<int, String> _qualities = {};
  String? _nickname;
  String? _authError;
  bool _authBusy = true;
  bool _reportedPreview = false;

  @override
  void initState() {
    super.initState();
    _inspection = _restoreAccount();
  }

  Future<BilibiliVideo> _restoreAccount() async {
    BilibiliClient? candidate;
    try {
      final cookie = await androidQuarkLogin.invokeMethod<String>(
        'bilibiliWebSession',
      );
      if (mounted && cookie != null && cookie.isNotEmpty) {
        candidate = BilibiliClient(cookie: cookie);
        final nickname = await candidate.accountName();
        if (mounted) {
          _client.close();
          _client = candidate;
          candidate = null;
          _nickname = nickname;
        }
      }
    } on Exception {
      _authError = appText('无法检查 B 站登录状态');
    } finally {
      candidate?.close();
    }
    if (!mounted) throw StateError(appText('B 站解析窗口已关闭'));
    setState(() => _authBusy = false);
    return _inspect();
  }

  Future<BilibiliVideo> _inspect() {
    final client = _client;
    return client.inspect(widget.link).then((video) {
      if (mounted && identical(client, _client)) {
        _select(video, video.initialPart);
      }
      return video;
    });
  }

  void _select(BilibiliVideo video, int index, {int? quality}) {
    _selected = index;
    _quality = quality;
    if (quality == null) _qualities = {};
    final request = _client.media(
      video,
      video.parts[index],
      quality: quality,
      progressiveOnly: widget.forCasting,
    );
    _media = request;
    request.then<void>((media) {
      if (!mounted || !identical(_media, request)) return;
      setState(() {
        _qualities = {..._qualities, ...media.qualities};
        _quality = media.qualityCode;
      });
      if (!_reportedPreview && (ModalRoute.of(context)?.isCurrent ?? true)) {
        _reportedPreview = true;
        widget.onPreviewReady?.call(video.title);
      }
    }, onError: (Object _) {});
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  String _error(Object? error) => error is FormatException
      ? error.message
      : appText('无法连接 B 站或读取作品数据，请稍后重试');

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return FutureBuilder<BilibiliVideo>(
      future: _inspection,
      builder: (context, inspection) {
        final video = inspection.connectionState == ConnectionState.done
            ? inspection.data
            : null;
        return FutureBuilder<BilibiliMedia>(
          future: _media,
          builder: (context, media) {
            final resolved = media.connectionState == ConnectionState.done
                ? media.data
                : null;
            final part = video?.parts[_selected];
            return VideoDownloadDialog(
              site: appText('B 站'),
              forCasting: widget.forCasting,
              selection: video == null || resolved == null || _authBusy
                  ? null
                  : (
                      url: resolved.url,
                      audioUrl: resolved.audioUrl,
                      audioBackups: resolved.audioBackups,
                      title: video.parts.length > 1
                          ? '${video.title} - P${part!.index} ${part.title}'
                          : video.title,
                    ),
              children: [
                Text(
                  _authBusy
                      ? appText('正在检查 B 站登录状态…')
                      : _authError ??
                            (_nickname == null
                                ? appText('未登录')
                                : appText('已登录 · {0}', [_nickname])),
                ),
                const SizedBox(height: 12),
                if (inspection.hasError)
                  Text(_error(inspection.error))
                else if (video == null) ...[
                  Text(appText('正在读取 B 站作品…')),
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(),
                ] else ...[
                  VideoWorkInfo(title: video.title, author: video.author),
                  if (video.parts.length > 1) ...[
                    const SizedBox(height: 16),
                    DropdownButtonFormField<int>(
                      initialValue: _selected,
                      isExpanded: true,
                      decoration: InputDecoration(labelText: appText('分 P')),
                      items: [
                        for (final (index, part) in video.parts.indexed)
                          DropdownMenuItem(
                            value: index,
                            child: Text(
                              'P${part.index} ${part.title}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (index) {
                        if (index != null) {
                          setState(() => _select(video, index));
                        }
                      },
                    ),
                  ],
                  const SizedBox(height: 16),
                  if (_qualities.isNotEmpty) ...[
                    VideoQualityField(
                      key: ValueKey(_selected),
                      value: _quality,
                      options: _qualities,
                      onChanged: (code) => setState(
                        () => _select(video, _selected, quality: code),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (media.connectionState != ConnectionState.done) ...[
                    Text(appText('正在获取当前分 P 的视频地址…')),
                    const SizedBox(height: 12),
                    const LinearProgressIndicator(),
                  ] else if (resolved != null) ...[
                    if (widget.forCasting)
                      Text(appText('投屏使用音视频合一的码流，清晰度以 B 站返回为准')),
                    if (resolved.audioUrl != null)
                      Text(appText('音视频分轨，下载后自动合成 MP4')),
                    if (resolved.size > 0)
                      Text(
                        appText('文件大小 {0}', [
                          formatTransferBytes(resolved.size),
                        ]),
                      ),
                  ] else
                    Text(_error(media.error)),
                ],
              ],
            );
          },
        );
      },
    );
  }
}
