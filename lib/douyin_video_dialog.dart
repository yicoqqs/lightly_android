import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'douyin_video.dart';
import 'video_download_dialog.dart';
import 'app_language.dart';

class DouyinVideoDialog extends StatefulWidget {
  const DouyinVideoDialog({
    super.key,
    required this.link,
    this.forCasting = false,
    this.onPreviewReady,
  });

  final DouyinLink link;
  final bool forCasting;
  final ValueChanged<String>? onPreviewReady;

  @override
  State<DouyinVideoDialog> createState() => _DouyinVideoDialogState();
}

class _DouyinVideoDialogState extends State<DouyinVideoDialog> {
  late final _sessionStatus = androidQuarkLogin
      .invokeMethod<bool>('hasDouyinSession')
      .timeout(const Duration(seconds: 5));
  late Future<DouyinVideo> _pending;
  var _attempt = 0;
  var _selected = 0;
  var _readingWork = false;
  String? _requestId;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  void _resolve() {
    final attempt = ++_attempt;
    final requestId = DouyinVideo.newRequestId();
    _requestId = requestId;
    _selected = 0;
    _readingWork = !widget.link.isShortLink;
    _pending =
        DouyinVideo.resolve(
              widget.link,
              requestId: requestId,
              cancelled: () => !mounted || attempt != _attempt,
              onReadingWork: () {
                if (mounted && attempt == _attempt && !_readingWork) {
                  setState(() => _readingWork = true);
                }
              },
            )
            .then((video) {
              if (mounted &&
                  attempt == _attempt &&
                  video.options.isNotEmpty &&
                  (ModalRoute.of(context)?.isCurrent ?? true)) {
                widget.onPreviewReady?.call(video.title);
              }
              return video;
            })
            .whenComplete(() {
              if (attempt == _attempt) {
                _requestId = null;
              }
            })
          ..ignore();
  }

  @override
  void dispose() {
    _attempt++;
    final requestId = _requestId;
    if (requestId != null) {
      DouyinVideo.cancel(requestId).ignore();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return FutureBuilder<DouyinVideo>(
      future: _pending,
      builder: (context, snapshot) {
        final ready = snapshot.connectionState == ConnectionState.done;
        final video = ready ? snapshot.data : null;
        final error = ready ? snapshot.error : null;
        return VideoDownloadDialog(
          site: appText('抖音'),
          forCasting: widget.forCasting,
          selection: video == null
              ? null
              : (
                  url: video.options[_selected].url,
                  audioUrl: null,
                  audioBackups: const [],
                  title: video.title,
                ),
          children: [
            FutureBuilder<bool?>(
              future: _sessionStatus,
              builder: (context, session) {
                final label = session.connectionState != ConnectionState.done
                    ? '正在检查抖音登录状态…'
                    : switch (session.data) {
                        true => '已登录',
                        false => '未登录',
                        null => '无法检查抖音登录状态',
                      };
                return Text(appText(label));
              },
            ),
            const SizedBox(height: 12),
            if (video != null) ...[
              VideoWorkInfo(title: video.title, author: video.author),
              const SizedBox(height: 16),
              VideoQualityField(
                value: _selected,
                options: {
                  for (final (index, option) in video.options.indexed)
                    index: option.width == 0
                        ? appText('当前可用画质')
                        : '${option.width < option.height ? option.width : option.height}P（${option.width} × ${option.height}）',
                },
                onChanged: (index) => setState(() => _selected = index),
              ),
            ] else if (error != null) ...[
              Text(switch (error) {
                FormatException(:final message) => message,
                PlatformException(code: 'runtime_unavailable') => appText(
                  '无法启动系统 WebView，请稍后重试',
                ),
                PlatformException(code: 'timed_out') => appText(
                  '等待抖音返回视频地址超时，可以重试或登录后再解析',
                ),
                _ => appText('无法解析该作品，请检查链接后重试'),
              }),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(_resolve),
                  child: Text(appText('重试解析')),
                ),
              ),
            ] else ...[
              Text(
                _readingWork
                    ? appText('正在读取抖音作品页并等待视频地址…')
                    : appText('正在展开抖音分享短链…'),
              ),
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
          ],
        );
      },
    );
  }
}
