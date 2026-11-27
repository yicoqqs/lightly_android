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
  });

  final DouyinLink link;
  final bool forCasting;

  @override
  State<DouyinVideoDialog> createState() => _DouyinVideoDialogState();
}

class _DouyinVideoDialogState extends State<DouyinVideoDialog> {
  late Future<DouyinVideo> _pending;
  var _attempt = 0;
  var _selected = 0;
  var _readingWork = false;
  var _signingIn = false;
  bool? _signedIn;
  String? _requestId;
  String? _loginError;

  @override
  void initState() {
    super.initState();
    _readSession();
    _resolve();
  }

  Future<void> _readSession() async {
    try {
      final signedIn = await androidQuarkLogin
          .invokeMethod<bool>('hasDouyinSession')
          .timeout(const Duration(seconds: 5));
      if (mounted && !_signingIn) setState(() => _signedIn = signedIn ?? false);
    } on Exception {
      if (mounted && !_signingIn) {
        setState(() {
          _signedIn = false;
          _loginError ??= appText('无法检查抖音登录状态');
        });
      }
    }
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
          ).whenComplete(() {
            if (attempt == _attempt) {
              _requestId = null;
            }
          })
          ..ignore();
  }

  Future<void> _signIn() async {
    final requestId = _requestId;
    setState(() {
      _signingIn = true;
      _loginError = null;
      _attempt++;
    });
    try {
      if (requestId != null) await DouyinVideo.cancel(requestId);
      if (!mounted) return;
      await DouyinVideo.signIn();
    } catch (_) {
      if (mounted) _loginError = appText('无法打开抖音登录窗口，请重试');
    } finally {
      if (mounted) {
        setState(() {
          _signingIn = false;
          _signedIn = null;
          _resolve();
        });
        await _readSession();
      }
    }
  }

  @override
  void dispose() {
    _attempt++;
    final requestId = _requestId;
    if (requestId != null && !_signingIn) {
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
        final ready =
            !_signingIn && snapshot.connectionState == ConnectionState.done;
        final video = ready ? snapshot.data : null;
        final error = ready ? snapshot.error : null;
        return VideoDownloadDialog(
          site: appText('抖音'),
          forCasting: widget.forCasting,
          selection: video == null || _signedIn == null
              ? null
              : (
                  url: video.options[_selected].url,
                  audioUrl: null,
                  title: video.title,
                ),
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  _signedIn == null
                      ? appText('正在检查抖音登录状态…')
                      : _signedIn!
                      ? appText('已登录')
                      : appText('未登录'),
                ),
                TextButton(
                  onPressed: _signingIn || _signedIn == null ? null : _signIn,
                  child: Text(
                    _signedIn == true ? appText('重新登录') : appText('登录抖音'),
                  ),
                ),
              ],
            ),
            if (_loginError case final message?) Text(message),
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
                _signingIn
                    ? appText('请在抖音网页中完成登录…')
                    : _readingWork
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
