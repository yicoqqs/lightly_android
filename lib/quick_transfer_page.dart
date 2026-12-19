import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'app_language.dart';
import 'download_directory_page.dart';
import 'quick_transfer_file_view.dart';
import 'quick_transfer_file_picker.dart';
import 'quick_transfer_history_page.dart';
import 'quick_transfer_radar.dart';
import 'quick_transfer_send_contents.dart';
import 'transfer_format.dart';

const _methods = MethodChannel('lightly/quick_transfer');
const _events = EventChannel('lightly/quick_transfer/events');

enum _TransferMode { send, receive }

class QuickTransferPage extends StatefulWidget {
  const QuickTransferPage({
    super.key,
    this.takeDownloads,
    this.startInSendMode = false,
    this.sharedFiles,
  });

  final Future<List<Map<String, Object?>>> Function()? takeDownloads;
  final bool startInSendMode;
  final List<String>? sharedFiles;
  static final _openPages = Expando<_QuickTransferPageState>();

  static Future<void> openSharedFiles(
    BuildContext context,
    List<String> files,
  ) async {
    final navigator = Navigator.of(context);
    if (_openPages[navigator] case final page?) {
      final route = page._route!;
      if (route.isActive) {
        page._pendingSharedFiles = files;
        if (page._atRadar) {
          navigator.popUntil((candidate) => candidate == route);
          await page._loadSharedFiles();
        } else {
          page._message(appText('已暂存分享文件，结束当前快传后可发送'));
        }
        return;
      }
      await route.completed;
      if (!context.mounted) return;
      return openSharedFiles(context, files);
    }
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) =>
              QuickTransferPage(startInSendMode: true, sharedFiles: files),
        ),
      ),
    );
    await WidgetsBinding.instance.endOfFrame;
  }

  @override
  State<QuickTransferPage> createState() => _QuickTransferPageState();
}

class _QuickTransferPageState extends State<QuickTransferPage> {
  late final StreamSubscription<Object?> _subscription;
  NavigatorState? _navigator;
  ModalRoute<dynamic>? _route;
  _TransferMode _mode = _TransferMode.receive;
  Map<String, Object?> _state = const {};
  Map<String, Object?> _sendDraft = const {};
  List<QuickTransferSendEntry> _sendEntries = const [];
  QuickTransferIncomingManifest? _incoming;
  Set<int> _receiveSelection = const {};
  final _senderCode = TextEditingController();
  final _receiverCode = TextEditingController();
  bool _calling = false;
  bool _pairing = false;
  bool _showInvitationQr = false;
  bool _useIpv6 = false;
  late bool _receiveExpanded = !widget.startInSendMode;
  bool _sendExpanded = true;
  late List<String>? _pendingSharedFiles = widget.sharedFiles;
  bool _sharedDraft = false;

  String get _status => _state['status'] as String? ?? 'idle';
  bool get _editingSend =>
      (_atRadar || (_mode == _TransferMode.send && _status == 'error')) &&
      _sendDraft['status'] != 'reading';
  bool get _showShare => _status == 'sharing' || _status == 'share_finished';
  bool get _hasSendSelection =>
      _sendEntries.isNotEmpty ||
      (_mode == _TransferMode.send && _state['hasSelection'] == true);
  bool get _atRadar =>
      _mode == _TransferMode.receive &&
      const {
        'idle',
        'searching',
        'results',
        'finding_hotspot',
        'wifi_disabled',
        'error',
      }.contains(_status);

  @override
  void initState() {
    super.initState();
    _subscription = _events.receiveBroadcastStream().listen(
      (event) {
        if (mounted && event is Map) {
          if (event['sendDraft'] case final Map draft) {
            setState(() {
              _sendDraft = Map<String, Object?>.from(draft);
              _sendEntries =
                  (draft['contents'] as List?)
                      ?.cast<Map>()
                      .map(QuickTransferSendEntry.fromMap)
                      .toList() ??
                  const [];
            });
            return;
          }
          if (event['status'] == 'pairing_code') _receiverCode.clear();
          setState(() {
            final next = Map<String, Object?>.from(event);
            if (next['status'] != 'confirm') {
              _incoming = null;
              _receiveSelection = const {};
            } else if (_incoming == null ||
                next['incomingId'] != _state['incomingId']) {
              final items =
                  (next['items'] as List?)?.cast<Map>() ?? const <Map>[];
              _incoming = QuickTransferIncomingManifest(items);
              _receiveSelection = const {};
            }
            if (const {
              'starting',
              'sender_wifi_disabled',
              'sharing',
              'share_finished',
            }.contains(next['status'])) {
              _mode = _TransferMode.send;
            }
            final shareId = next['shareId'];
            if (next['status'] == 'sharing' &&
                shareId != null &&
                shareId == _state['shareId']) {
              for (final field in ['qr', 'ipv6Qr']) {
                if (next[field] != null)
                  next[field] = _state[field] ?? next[field];
              }
            } else {
              _showInvitationQr = false;
              _useIpv6 = false;
            }
            _state = next;
          });
          if (_atRadar && _route?.isCurrent == true) {
            unawaited(_loadSharedFiles());
          }
        }
      },
      onError: (Object error) {
        if (mounted) _message(appText('无法启动文件快传'));
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_openHome());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (_navigator != null || route == null) return;
    _route = route;
    final navigator = _navigator = Navigator.of(context);
    QuickTransferPage._openPages[navigator] = this;
  }

  @override
  void dispose() {
    final navigator = _navigator;
    if (navigator != null && QuickTransferPage._openPages[navigator] == this) {
      QuickTransferPage._openPages[navigator] = null;
    }
    unawaited(_subscription.cancel());
    _senderCode.dispose();
    _receiverCode.dispose();
    super.dispose();
  }

  void _message(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _call(String action, [Map<String, Object?>? options]) async {
    if (_calling) return;
    _calling = true;
    try {
      await _methods.invokeMethod<void>(action, options);
    } on PlatformException catch (error) {
      if (mounted) _message(_errorLabel(error.code));
    } on MissingPluginException {
      if (mounted) _message(appText('无法启动文件快传'));
    } finally {
      _calling = false;
    }
  }

  Future<void> _scan() async {
    String? ticket;
    try {
      ticket = await androidDownloads.invokeMethod<String>('scanQrCode');
    } on PlatformException catch (error) {
      if (mounted) _message(error.message ?? appText('无法打开扫一扫'));
    }
    if (!mounted) return;
    if (ticket != null) {
      await _connect(ticket);
    } else if (!_atRadar) {
      await _resumeRadar();
    }
  }

  Future<void> _connect(String ticket) => _call('connect', {'ticket': ticket});

  Future<void> _pasteInvitation() async {
    final ticket = (await Clipboard.getData(
      Clipboard.kTextPlain,
    ))?.text?.trim();
    if (!mounted) return;
    if (ticket == null || ticket.isEmpty) {
      _message(appText('剪贴板中没有连接信息'));
      return;
    }
    await _connect(ticket);
  }

  Future<bool> _confirm(
    String title,
    String description,
    String action,
  ) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(appText(title)),
          content: Text(description),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(appText('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(appText(action)),
            ),
          ],
        ),
      ) ==
      true;

  Future<void> _reviewOffer(Map<Object?, Object?> offer) async {
    if (_pairing) return;
    _pairing = true;
    final choosingHotspotSender = _status == 'hotspot_sender_choice';
    try {
      if (offer['kind'] == 'hotspot') {
        await _call('joinHotspot', {'id': offer['id']});
        return;
      }
      if (choosingHotspotSender) {
        await _call('connectDiscoveredHotspot', {'id': offer['id']});
      } else {
        await _connect(offer['ticket'] as String);
      }
    } finally {
      _pairing = false;
    }
  }

  Future<void> _goHome() async {
    if (const {
      'sharing',
      'pairing_code',
      'checking_conflicts',
      'receive_conflicts',
      'queued',
      'receiving',
      'confirm',
    }.contains(_status)) {
      if (!await _confirm('退出本次快传？', appText('退出将结束当前连接。'), '退出') || !mounted)
        return;
    }
    final leavingSend = _mode == _TransferMode.send;
    if (leavingSend) await _call('reset');
    if (!mounted) return;
    if (leavingSend && widget.startInSendMode && _pendingSharedFiles == null) {
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
      return;
    }
    if (leavingSend) _senderCode.clear();
    _receiverCode.clear();
    setState(() {
      _mode = _TransferMode.receive;
      _state = const {};
      if (leavingSend) {
        _sendDraft = const {};
        _sendEntries = const [];
      }
    });
    await _resumeRadar();
    if (mounted) await _loadSharedFiles();
  }

  String _errorLabel(String? code) => appText(switch (code) {
    'invalid_ticket' => '这不是有效的「轻」快传二维码',
    'no_wifi' => '请连接发送方所在的 Wi-Fi 后再试',
    'wifi_permission' => '请允许附近设备访问，才能使用临时热点',
    'hotspot_unsupported' => '当前系统无法创建临时热点，请连接同一 Wi-Fi',
    'hotspot_unavailable' => '系统未能开启临时热点，可重试或使用同一 Wi-Fi',
    'hotspot_busy' => '当前 Wi-Fi 模式与临时热点冲突，可稍后重试',
    'hotspot_no_channel' => '系统找不到可用于临时热点的 Wi-Fi 信道',
    'hotspot_disallowed' => '系统禁止创建临时热点，可改用同一 Wi-Fi',
    'hotspot_permission' => '系统拒绝创建热点，请检查应用的附近设备权限',
    'hotspot_start_timeout' => '系统创建临时热点超时，请重试',
    'hotspot_address_unavailable' => '热点已开启，未能获取快传网络地址',
    'hotspot_stopped' => '系统已停止快传热点，请重试',
    'hotspot_connect_failed' => '未能自动加入热点',
    'hotspot_sender_not_found' => '已连接热点，未找到正在发送的设备',
    'offer_expired' => '等待接收超时，可以重新开始发送',
    'rejected' => '发送方拒绝了本次连接',
    'invalid_pairing_code' => '请输入有效的配对码',
    'pairing_code_attempts' => '配对码错误次数过多，请重新连接',
    'album_unavailable' => '相册仅支持图片和视频',
    'invalid_receive_selection' => '请选择要接收的文件',
    'album_permission' => '请允许存储权限，或选择自定义文件夹',
    'not_enough_space' => '存储空间不足，腾出空间后可重试',
    'read_failed' => '无法读取所选文件，请重新选择',
    'search_failed' => '搜索失败，请重试',
    'cleanup_failed' => '传输失败，部分接收文件可能需要手动清理',
    'destination_conflict' => '目标位置已有同名项目，请选择其他保存位置',
    'send_failed' => '发送失败，请重试',
    'ipv6_send_failed' => '无法启动 IPv6 文件快传',
    'receive_connection_timeout' => '等待发送端响应超时，请重新连接',
    'receive_connection_lost' => '传输连接已断开，请重新连接发送方',
    'receive_folder_unreadable' => '无法读取接收文件夹，请重新选择',
    'receive_write_failed' => '无法写入接收位置，请检查文件夹权限和可用空间',
    'receive_integrity_failed' => '接收的文件校验未通过，请重新传输',
    'receive_failed' => '接收中断，请重新连接发送方',
    _ => '无法连接发送设备，请重试',
  });

  String _summary([Map<String, Object?>? details]) {
    final data = details ?? _state;
    final directories = data['directories'] as int? ?? 0;
    final bytes = data['bytes'] as int?;
    return [
      appText('{0} 个文件', [data['files'] ?? 0]),
      if (directories > 0) appText('{0} 个文件夹', [directories]),
      if (bytes != null) formatTransferBytes(bytes),
    ].join(' · ');
  }

  Future<void> _resumeRadar() => _call('search');

  Future<void> _openHome() async {
    await _resumeRadar();
    if (!mounted) return;
    if (_pendingSharedFiles != null) {
      await _loadSharedFiles();
      return;
    }
    if (_sharedDraft) return;
    final downloads = await widget.takeDownloads?.call();
    if (!mounted || _sharedDraft) return;
    if (downloads != null && downloads.isNotEmpty) {
      await _call('addDownloadSources', {'entries': downloads});
    }
  }

  Future<void> _loadSharedFiles() async {
    final files = _pendingSharedFiles;
    if (files == null || !_atRadar) return;
    _pendingSharedFiles = null;
    _senderCode.clear();
    setState(() {
      _sharedDraft = true;
      _sendEntries = const [];
      _sendDraft = const {'status': 'reading'};
      _receiveExpanded = false;
      _sendExpanded = true;
    });
    try {
      await _methods.invokeMethod<void>('replaceSharedSources', {
        'uris': files,
      });
    } on PlatformException catch (error) {
      if (mounted)
        setState(() => _sendDraft = {'status': 'error', 'error': error.code});
    } on MissingPluginException {
      if (mounted)
        setState(
          () => _sendDraft = const {'status': 'error', 'error': 'read_failed'},
        );
    }
  }

  Future<void> _openHistory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => const QuickTransferHistoryPage(methods: _methods),
      ),
    );
  }

  Future<void> _pickSendFiles() async {
    final entries = await Navigator.of(context)
        .push<List<Map<String, Object?>>>(
          MaterialPageRoute(
            builder: (_) => const QuickTransferFilePicker(methods: _methods),
          ),
        );
    if (mounted && entries != null) {
      await _call('addSendSources', {'entries': entries});
    }
  }

  Future<void> _back() => _goHome();

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return PopScope(
      canPop: _atRadar,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_atRadar) unawaited(_back());
      },
      child: Scaffold(
        appBar: AppBar(
          centerTitle: true,
          backgroundColor: colors.surfaceContainerLow,
          leading: _atRadar ? null : BackButton(onPressed: _back),
          title: Text(
            appText(switch (_mode) {
              _TransferMode.send => _showShare ? '本次发送' : '发送文件',
              _TransferMode.receive => _atRadar ? '文件快传' : '接收文件',
            }),
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          actions: [
            if (_atRadar) ...[
              IconButton(
                tooltip: appText('扫码连接'),
                onPressed: _scan,
                icon: const Icon(Icons.qr_code_scanner_rounded),
              ),
              IconButton(
                tooltip: appText('粘贴连接信息'),
                onPressed: _pasteInvitation,
                icon: const Icon(Icons.content_paste_outlined),
              ),
              IconButton(
                tooltip: appText('接收历史'),
                onPressed: _openHistory,
                icon: const Icon(Icons.history_rounded),
              ),
            ],
          ],
        ),
        body: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: _atRadar || _mode == _TransferMode.send
                  ? QuickTransferSendContents(
                      key: ValueKey(_atRadar),
                      header: _atRadar ? _homeSections() : _sendPage(),
                      title: _showShare ? '发送内容' : '本次发送',
                      entries: _sendEntries,
                      methods: _methods,
                      showEntries: !_atRadar || _sendExpanded,
                      summary: _sendEntries.isEmpty
                          ? null
                          : _summary(_sendDraft),
                      onRemove: _editingSend
                          ? (paths) =>
                                _call('removeSendItems', {'paths': paths})
                          : null,
                    )
                  : CustomScrollView(
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(
                            16,
                            14,
                            16,
                            _status == 'confirm' ? 4 : 28,
                          ),
                          sliver: SliverToBoxAdapter(child: _receivePage()),
                        ),
                        if (_incoming case final manifest?)
                          QuickTransferIncomingContents(
                            key: ObjectKey(manifest),
                            methods: _methods,
                            manifest: manifest,
                            incomingId: _state['incomingId'] as String?,
                            selected: _receiveSelection,
                            selectionEnabled:
                                _state['receiveFolderBusy'] != true,
                            onSelectionChanged: (selected) =>
                                setState(() => _receiveSelection = selected),
                          ),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _homeSections() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _section(
        title: '接收文件',
        expanded: _receiveExpanded,
        toggleLabel: _receiveExpanded ? '收起接收区' : '展开接收区',
        onToggle: () => setState(() => _receiveExpanded = !_receiveExpanded),
        child: _radarPage(),
      ),
      const Divider(height: 24),
      _section(
        title: '发送文件',
        expanded: _sendExpanded,
        toggleLabel: _sendExpanded ? '收起发送区' : '展开发送区',
        onToggle: () {
          if (_sendExpanded) FocusScope.of(context).unfocus();
          setState(() => _sendExpanded = !_sendExpanded);
        },
        child: _sendPage(),
      ),
    ],
  );

  Widget _section({
    required String title,
    required bool expanded,
    required String toggleLabel,
    required VoidCallback onToggle,
    required Widget child,
  }) {
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 240);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: 8),
          title: Text(
            appText(title),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          onTap: onToggle,
          trailing: Tooltip(
            message: appText(toggleLabel),
            child: AnimatedRotation(
              turns: expanded ? 0.5 : 0,
              duration: duration,
              child: const Padding(
                padding: EdgeInsets.all(12),
                child: Icon(Icons.expand_more_rounded),
              ),
            ),
          ),
        ),
        if (duration == Duration.zero)
          if (expanded) child else const SizedBox.shrink()
        else
          TweenAnimationBuilder<double>(
            tween: Tween(end: expanded ? 1.0 : 0.0),
            duration: duration,
            curve: Curves.easeInOutCubic,
            child: child,
            builder: (context, heightFactor, content) => heightFactor == 0
                ? const SizedBox.shrink()
                : ClipRect(
                    child: Align(
                      alignment: Alignment.topCenter,
                      heightFactor: heightFactor,
                      child: IgnorePointer(ignoring: !expanded, child: content),
                    ),
                  ),
          ),
      ],
    );
  }

  Widget _sendPage() {
    final sendState = _atRadar ? _sendDraft : _state;
    switch (sendState['status']) {
      case 'reading':
        return _busy('正在读取所选文件…');
      case 'starting':
        return _busy('正在准备连接…');
      case 'sender_wifi_disabled':
        return _TransferCard(
          icon: Icons.wifi_off_rounded,
          title: appText('请开启 Wi-Fi'),
          subtitle: appText('开启 Wi-Fi 后即可尝试创建固定热点，无需连接路由器。'),
          children: [
            _actions([
              FilledButton(
                onPressed: () => _call('enableWifi'),
                child: Text(appText('开启 Wi-Fi')),
              ),
              OutlinedButton(
                onPressed: _useSystemHotspot,
                child: Text(appText('使用系统热点')),
              ),
              _cancel('取消'),
            ]),
          ],
        );
      case 'sharing':
      case 'share_finished':
        return _sharePage(active: _status == 'sharing');
      default:
        final hotspotError =
            sendState['status'] == 'error' &&
            (sendState['error'] as String? ?? '').startsWith('hotspot_');
        final canUseSystemHotspot =
            hotspotError &&
            !const {
              'hotspot_disallowed',
              'hotspot_no_channel',
              'hotspot_permission',
              'hotspot_unsupported',
            }.contains(_state['error']);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _call('pickSendAlbum'),
                    icon: const Icon(Icons.photo_library_outlined),
                    label: Text(appText('从相册选择'), textAlign: TextAlign.center),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _pickSendFiles,
                    icon: const Icon(Icons.folder_open_outlined),
                    label: Text(appText('选择文件'), textAlign: TextAlign.center),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _senderCode,
              maxLength: 32,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                prefixIcon: const Icon(Icons.lock_outline_rounded),
                labelText: appText('配对码（选填）'),
                counterText: '',
              ),
            ),
            if (sendState['status'] == 'error')
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: _error(sendState),
              ),
            if (hotspotError && _hasSendSelection)
              _actions([
                if (canUseSystemHotspot)
                  OutlinedButton(
                    onPressed: _useSystemHotspot,
                    child: Text(appText('使用系统热点')),
                  ),
                TextButton(
                  onPressed: () => _call('wifiSettings'),
                  child: Text(appText('打开 Wi-Fi 设置')),
                ),
              ]),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _hasSendSelection ? _sendTransfer : null,
              icon: const Icon(Icons.send_rounded),
              label: Text(appText('开始发送')),
            ),
          ],
        );
    }
  }

  Widget _sharePage({required bool active}) {
    final devices =
        (_state['devices'] as List?)?.whereType<Map>().toList() ??
        const <Map>[];
    final names = <Object?, int>{};
    for (final device in devices) {
      names.update(device['name'], (count) => count + 1, ifAbsent: () => 1);
    }
    final completed = devices
        .where((device) => device['status'] == 'completed')
        .length;
    final ipv4Qr = _state['qr'] as Uint8List?;
    final ipv6Qr = _state['ipv6Qr'] as Uint8List?;
    final useIpv6 = ipv6Qr != null && (_useIpv6 || ipv4Qr == null);
    final qr = useIpv6 ? ipv6Qr : ipv4Qr;
    final ticket = _state[useIpv6 ? 'ipv6Ticket' : 'ticket'] as String?;
    final showQr = _showInvitationQr;
    final hotspot = _state['hotspot'] == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TransferCard(
          icon: active ? Icons.qr_code_2_rounded : Icons.stop_circle_outlined,
          title: appText(active ? '邀请接收' : '分享已结束'),
          subtitle: _summary(),
          iconTooltip: appText(_showInvitationQr ? '隐藏二维码' : '显示二维码'),
          onIconPressed: active && qr != null
              ? () => setState(() => _showInvitationQr = !_showInvitationQr)
              : null,
          children: [
            if (active) ...[
              if (ipv4Qr != null && ipv6Qr != null)
                Center(
                  child: SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('IPv4')),
                      ButtonSegment(value: true, label: Text('IPv6')),
                    ],
                    selected: {useIpv6},
                    onSelectionChanged: (value) =>
                        setState(() => _useIpv6 = value.single),
                  ),
                ),
              _note(
                appText(switch ((hotspot, useIpv6)) {
                  (true, _) => '正在使用临时热点',
                  (_, true) => '正在使用公网 IPv6',
                  _ => '正在使用当前 Wi-Fi',
                }),
              ),
              if (useIpv6) _note(appText('接收方可扫码或粘贴 IPv6 连接信息。')),
              if (hotspot)
                _note(
                  appText(switch ((
                    _state['discoverableHotspot'] == true,
                    showQr,
                  )) {
                    (true, true) => '接收方可在「文件快传」搜索热点，或扫描下方二维码。',
                    (true, false) => '接收方可搜索热点，也可点二维码图标后扫码连接。',
                    (false, true) => '热点由系统分配，请接收方扫描下方二维码。',
                    (false, false) => '热点由系统分配，点二维码图标后请接收方扫码连接。',
                  }),
                ),
              if (showQr && qr != null)
                Center(
                  child: Image.memory(
                    qr,
                    width: 160,
                    height: 160,
                    semanticLabel: appText('配对二维码'),
                  ),
                ),
              if (!hotspot && ticket != null)
                Center(
                  child: TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: ticket));
                      if (mounted) _message(appText('已复制快传连接信息'));
                    },
                    icon: const Icon(Icons.copy_rounded),
                    label: Text(appText('复制连接信息')),
                  ),
                ),
              if (_state['code'] case final String code)
                Center(child: SelectableText(appText('配对码 {0}', [code]))),
              if (_state['ssid'] != null) _credentials(),
              _actions([
                if (!hotspot && devices.isEmpty)
                  OutlinedButton(
                    onPressed: () => _sendTransfer(hotspot: true),
                    child: Text(appText('切换到临时热点')),
                  ),
                TextButton(
                  onPressed: () => _call('stopSharing'),
                  child: Text(appText('停止发送')),
                ),
              ]),
            ] else
              FilledButton(onPressed: _goHome, child: Text(appText('完成'))),
          ],
        ),
        const SizedBox(height: 12),
        _TransferCard(
          icon: Icons.devices_outlined,
          title: appText('接收设备'),
          subtitle: devices.isEmpty
              ? appText('暂无接收设备')
              : appText('{0} 台设备 · {1} 台已完成', [devices.length, completed]),
          children: [
            for (final device in devices)
              _shareDevice(device, showAddress: names[device['name']]! > 1),
          ],
        ),
      ],
    );
  }

  Widget _shareDevice(Map device, {required bool showAddress}) {
    final name = device['name'] as String;
    final address = device['address'] as String?;
    final status = device['status'];
    final id = device['id'] as int?;
    final shareId = _state['shareId'] as String?;
    final total =
        (device.containsKey('bytes') ? device['bytes'] : _state['bytes'])
            as int?;
    final receiving = status == 'receiving';
    final fraction = receiving && total != null && total > 0
        ? ((device['transferred'] as int? ?? 0) / total)
              .clamp(0.0, 1.0)
              .toDouble()
        : null;
    final label = switch (status) {
      'choosing_location' => appText('等待选择保存位置'),
      'queued' => appText('排队中'),
      'receiving' when fraction != null => appText('正在接收 {0}%', [
        (fraction * 100).floor(),
      ]),
      'receiving' => appText('正在接收'),
      'completed' => appText('已完成'),
      'cancelled' => appText('已取消'),
      _ => appText('接收失败'),
    };
    final icon = switch (status) {
      'completed' => Icons.check_circle_outline_rounded,
      'failed' => Icons.error_outline_rounded,
      'cancelled' => Icons.cancel_outlined,
      _ => Icons.smartphone_rounded,
    };
    final removeLabel = switch (status) {
      'cancelled' => '删除已取消的设备',
      'failed' => '删除接收失败的设备',
      _ => null,
    };
    return ListTile(
      key: ValueKey(device['id']),
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(
        showAddress && address != null && address.isNotEmpty
            ? '$name · $address'
            : name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label),
          if (receiving) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(value: fraction),
            _transferStats(device, total),
          ],
        ],
      ),
      trailing: removeLabel != null && id != null && shareId != null
          ? IconButton(
              tooltip: appText(removeLabel),
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: () =>
                  _call('removeReceiver', {'shareId': shareId, 'id': id}),
            )
          : null,
    );
  }

  Future<void> _sendTransfer({
    bool hotspot = false,
    bool systemHotspotOnly = false,
  }) {
    FocusScope.of(context).unfocus();
    final code = _senderCode.text.trim();
    final options = <String, Object?>{
      if (code.isNotEmpty) 'pairingCode': code,
      if (hotspot) 'hotspot': true,
      if (systemHotspotOnly) 'systemHotspotOnly': true,
    };
    return _call('send', options.isEmpty ? null : options);
  }

  Future<void> _useSystemHotspot() => _sendTransfer(systemHotspotOnly: true);

  Future<void> _submitPairingCode() async {
    final code = _receiverCode.text.trim();
    if (code.isEmpty) {
      _message(appText('请输入有效的配对码'));
      return;
    }
    FocusScope.of(context).unfocus();
    await _call('submitPairingCode', {'pairingCode': code});
  }

  Widget _radarPage() {
    final offers =
        (_state['offers'] as List?)
            ?.whereType<Map<Object?, Object?>>()
            .toList() ??
        const <Map<Object?, Object?>>[];
    final wifiDisabled = _status == 'wifi_disabled';
    final joining = _status == 'finding_hotspot';
    final failed = _status == 'error';
    final theme = Theme.of(context);
    final hotspots = offers.where((offer) => offer['kind'] == 'hotspot').length;
    final scanAction = switch (_state['hotspotScan']) {
      'permission' => '授予定位权限',
      'location' => '开启系统定位',
      _ => null,
    };
    final headline = switch (_status) {
      'wifi_disabled' => appText('请开启 Wi-Fi'),
      'finding_hotspot' => appText('正在连接快传热点…'),
      'error' when _state['error'] != 'wifi_permission' => _errorLabel(
        _state['error'] as String?,
      ),
      _ when hotspots == 0 && offers.isNotEmpty => appText('发现 {0} 台发送设备', [
        offers.length,
      ]),
      _ when hotspots == offers.length && hotspots > 0 => appText(
        '发现 {0} 个快传热点',
        [hotspots],
      ),
      _ when hotspots > 0 => appText('{0} 台发送设备 · {1} 个快传热点', [
        offers.length - hotspots,
        hotspots,
      ]),
      _ => appText('正在搜索附近设备…'),
    };
    final description = switch (_status) {
      'wifi_disabled' => '开启后返回「轻」继续搜索。',
      'finding_hotspot' => '如果系统弹出连接确认，点击连接即可。',
      _ when offers.isNotEmpty => '点击设备头像连接',
      _ when _state['hotspotScan'] == 'permission' =>
        'Android 需要精确位置权限才能搜索附近热点。',
      _ => '设备开始发送后，会出现在雷达上。',
    };
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 15),
          child: QuickTransferRadar(
            offers: offers,
            scanning: !wifiDisabled && !failed,
            onSelected: _reviewOffer,
          ),
        ),
        Text(
          headline,
          textAlign: TextAlign.center,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          appText(description),
          textAlign: TextAlign.center,
          style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
        ),
        if ((_state['hotspotError'] ??
                (_state['error'] == 'wifi_permission'
                    ? 'wifi_permission'
                    : null))
            case final String error) ...[
          const SizedBox(height: 8),
          Text(
            _errorLabel(error),
            textAlign: TextAlign.center,
            style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.center,
          children: [
            if (wifiDisabled)
              FilledButton(
                onPressed: () => _call('enableWifi'),
                child: Text(appText('开启 Wi-Fi')),
              ),
            if (joining)
              TextButton(onPressed: _resumeRadar, child: Text(appText('取消')))
            else if (failed && _state['error'] != 'wifi_permission')
              TextButton(onPressed: _resumeRadar, child: Text(appText('重新搜索')))
            else if (!wifiDisabled && scanAction != null)
              TextButton(
                onPressed: () => _call('enableHotspotScan'),
                child: Text(appText(scanAction)),
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _receiveSelected(String action) =>
      _call(action, {'indices': _receiveSelection.toList()..sort()});

  Widget _receivePage() {
    switch (_status) {
      case 'hotspot_connected':
        return _busy(
          '已连接热点，正在查找发送方…',
          subtitle: _state['ssid'] as String?,
          canCancel: true,
        );
      case 'hotspot_sender_choice':
        final offers =
            (_state['offers'] as List?)?.whereType<Map<Object?, Object?>>() ??
            const [];
        return _TransferCard(
          icon: Icons.devices_outlined,
          title: appText('选择发送设备'),
          children: [
            for (final offer in offers)
              ListTile(
                leading: const Icon(Icons.smartphone_rounded),
                title: Text(offer['name'] as String),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _reviewOffer(offer),
              ),
            _cancel('取消'),
          ],
        );
      case 'hotspot_receive_error':
        final error = _state['error'] as String?;
        return _TransferCard(
          icon: Icons.wifi_off_rounded,
          amber: true,
          title: _errorLabel(error),
          subtitle: error == 'hotspot_sender_not_found'
              ? appText('热点可能来自已结束的快传。请让发送方重新开始，或扫描新的二维码。')
              : null,
          children: [
            _actions([
              FilledButton(
                onPressed: _resumeRadar,
                child: Text(appText('返回雷达')),
              ),
              OutlinedButton.icon(
                onPressed: _scan,
                icon: const Icon(Icons.qr_code_scanner_rounded),
                label: Text(appText('扫码连接')),
              ),
            ]),
          ],
        );
      case 'joining_hotspot':
        return _busy(
          '正在加入发送方热点…',
          subtitle: appText('如果系统弹出连接确认，点击连接即可。'),
          canCancel: true,
        );
      case 'connecting':
        return _busy('正在连接发送设备…', canCancel: true);
      case 'pairing_code':
        return _TransferCard(
          icon: Icons.lock_outline_rounded,
          title: appText('输入配对码'),
          subtitle: _state['name'] as String?,
          children: [
            TextField(
              controller: _receiverCode,
              maxLength: 32,
              obscureText: true,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submitPairingCode(),
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                labelText: appText('配对码'),
                counterText: '',
                errorText: _state['invalid'] == true
                    ? appText('配对码错误，请重试')
                    : null,
              ),
            ),
            _actions([
              FilledButton(
                onPressed: _submitPairingCode,
                child: Text(appText('配对连接')),
              ),
              _cancel('取消'),
            ]),
          ],
        );
      case 'confirm':
        final manifest = _incoming!;
        final hasSelection = _receiveSelection.isNotEmpty;
        final selectedFiles = _receiveSelection
            .map((index) => manifest.entries[index])
            .where((entry) => entry['folder'] != true);
        final albumAvailable =
            selectedFiles.isNotEmpty &&
            selectedFiles.every((entry) => entry['albumSupported'] == true);
        final folder = _state['receiveFolder'] as String?;
        final checkingFolder = _state['receiveFolderBusy'] == true;
        final location = folder == null
            ? appText('未选择文件夹')
            : appText('保存到 {0}', [folder]);
        return _TransferCard(
          icon: Icons.folder_open_outlined,
          title: appText('接收来自 {0} 的文件', [_state['name']]),
          subtitle: _summary(),
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: 12, end: 4),
                child: Row(
                  children: [
                    const Icon(Icons.folder_outlined, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Tooltip(
                        message: location,
                        excludeFromSemantics: true,
                        child: Text(
                          location,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: checkingFolder
                          ? null
                          : () => _call('chooseDestination'),
                      child: Text(appText(folder == null ? '选择文件夹' : '更改')),
                    ),
                  ],
                ),
              ),
            ),
            if (_state['receiveFolderUnavailable'] == true)
              _note(appText('文件夹不可写，请重新选择保存位置。')),
            if (_state['receivePickerUnavailable'] == true)
              _note(appText('无法打开文件夹选择器，请重试。')),
            _actions([
              FilledButton.icon(
                onPressed: hasSelection && folder != null && !checkingFolder
                    ? () => _receiveSelected('receiveToFolder')
                    : null,
                icon: const Icon(Icons.download_outlined),
                label: Text(appText('接收')),
              ),
              OutlinedButton.icon(
                onPressed: albumAvailable && !checkingFolder
                    ? () => _receiveSelected('receiveToAlbum')
                    : null,
                icon: const Icon(Icons.photo_library_outlined),
                label: Text(appText('放入相册')),
              ),
            ]),
            if (!hasSelection)
              _note(appText('请选择要接收的文件'))
            else if (!albumAvailable)
              _note(appText('相册仅支持图片和视频')),
            if (_state['selectFiles'] == false &&
                hasSelection &&
                _receiveSelection.length < manifest.all.length)
              _note(appText('此发送端会传输整批文件，手机只保存已选文件。')),
          ],
        );
      case 'checking_conflicts':
        return _busy('正在检查同名文件…', canCancel: true);
      case 'receive_conflicts':
        final id = _state['conflictId'] as String;
        return _ReceiveConflictCard(
          key: ValueKey(id),
          conflicts: (_state['conflicts'] as List).cast<Map>(),
          onContinue: (overwrite) => _call('resolveReceiveConflicts', {
            'id': id,
            'overwrite': overwrite.toList(),
          }),
        );
      case 'receiving':
        return _progress('正在接收');
      case 'receive_error':
        return _TransferCard(
          icon: Icons.error_outline_rounded,
          title: _errorLabel(_state['error'] as String?),
          subtitle: _state['name'] as String?,
          amber: true,
          children: [
            FilledButton(onPressed: _goHome, child: Text(appText('重新搜索'))),
          ],
        );
      case 'queued':
        return _busy(
          '排队中…',
          subtitle: appText('有空位后会自动开始接收。'),
          canCancel: true,
        );
      case 'received':
        return _done(_state['allSkipped'] == true ? '已跳过本次选择' : '接收完成');
      case 'manual_wifi':
        final canRetry = _state['canRetry'] == true;
        final failure = _state['error'] as String?;
        return _TransferCard(
          icon: Icons.wifi_rounded,
          title: failure == 'hotspot_connect_failed'
              ? _errorLabel(failure)
              : appText('手动连接临时热点'),
          amber: true,
          subtitle: appText('在系统 Wi-Fi 设置连接下方热点，再返回继续。'),
          children: [
            if (canRetry)
              FilledButton(
                onPressed: () => _call('retryHotspot'),
                child: Text(appText('重试自动连接')),
              ),
            _credentials(copyPassword: true),
            _actions([
              OutlinedButton(
                onPressed: () => _call('wifiSettings'),
                child: Text(appText('打开 Wi-Fi 设置')),
              ),
              OutlinedButton(
                onPressed: () => _call('connectManually'),
                child: Text(appText('我已连接')),
              ),
              _cancel('取消'),
            ]),
          ],
        );
      default:
        return _radarPage();
    }
  }

  Widget _credentials({bool copyPassword = false}) => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(appText('热点名称 {0}', [_state['ssid']])),
          SelectableText(appText('热点密码 {0}', [_state['password']])),
          if (copyPassword)
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: _state['password'] as String),
                );
                if (mounted) _message(appText('已复制热点密码'));
              },
              icon: const Icon(Icons.copy_rounded),
              label: Text(appText('复制热点密码')),
            ),
        ],
      ),
    ),
  );

  Widget _busy(String title, {String? subtitle, bool canCancel = false}) =>
      _TransferCard(
        icon: Icons.sync_rounded,
        title: appText(title),
        subtitle: subtitle,
        children: [
          const LinearProgressIndicator(),
          if (canCancel) _cancel('取消'),
        ],
      );

  Widget _transferStats(Map data, int? total) {
    final sent = formatTransferBytes(data['transferred'] as int? ?? 0);
    final speed = formatTransferBytes(data['speed'] as int? ?? 0);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 12,
        runSpacing: 4,
        children: [
          Text(
            total == null ? sent : '$sent / ${formatTransferBytes(total)}',
            style: theme.textTheme.bodyMedium,
          ),
          Text(
            '$speed/s',
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _progress(String title) {
    final bytes = _state['transferred'] as int? ?? 0;
    final total = _state['bytes'] as int?;
    final fraction = total != null && total > 0
        ? (bytes / total).clamp(0.0, 1.0).toDouble()
        : null;
    return _TransferCard(
      icon: Icons.swap_vert_rounded,
      title: appText(title),
      subtitle: _state['file'] as String?,
      children: [
        LinearProgressIndicator(value: fraction),
        _transferStats(_state, total),
        _note(
          [
            appText('{0}/{1} 个文件', [
              _state['completed'] ?? 0,
              _state['files'] ?? 0,
            ]),
            if (fraction != null) '${(fraction * 100).floor()}%',
          ].join(' · '),
        ),
        _cancel('取消传输'),
      ],
    );
  }

  Widget _done(String title) => _TransferCard(
    icon: Icons.check_circle_outline_rounded,
    title: appText(title),
    subtitle: _summary(),
    children: [
      if (_state['folder'] case final String folder) ...[
        SelectableText(
          _state['album'] == true
              ? appText('已保存到相册')
              : appText('已保存到 {0}', [folder]),
        ),
        if (_state['receiptId'] case final int id)
          OutlinedButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => QuickTransferReceiptPage(
                  methods: _methods,
                  id: id,
                  title: _state['name'] as String? ?? appText('接收文件'),
                  location: folder,
                ),
              ),
            ),
            child: Text(appText(_state['album'] == true ? '查看接收记录' : '打开文件夹')),
          )
        else if (Directory(folder).isAbsolute)
          OutlinedButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => DownloadDirectoryPage(
                  directory: Directory(folder),
                  selectFolder: false,
                ),
              ),
            ),
            child: Text(appText('打开文件夹')),
          ),
      ],
      if (_state['historySaved'] == false) _note(appText('文件已保存，未能写入接收历史')),
      if (_state['skipped'] case final int skipped when skipped > 0)
        _note(appText('已跳过 {0} 项', [skipped])),
      if (_state['overwritesClean'] == false)
        _note(appText('接收完成，部分旧文件的备份仍保存在目标文件夹。')),
      FilledButton(onPressed: _goHome, child: Text(appText('完成'))),
    ],
  );

  Widget _error([Map<String, Object?>? details]) => Text(
    _errorLabel((details ?? _state)['error'] as String?),
    style: TextStyle(color: Theme.of(context).colorScheme.error),
  );

  Widget _cancel(String label) =>
      TextButton(onPressed: _goHome, child: Text(appText(label)));

  Widget _actions(List<Widget> actions) =>
      Wrap(spacing: 8, runSpacing: 6, children: actions);

  Widget _note(String text) => Text(
    text,
    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
  );
}

class _ReceiveConflictCard extends StatefulWidget {
  const _ReceiveConflictCard({
    super.key,
    required this.conflicts,
    required this.onContinue,
  });

  final List<Map> conflicts;
  final Future<void> Function(Set<int>) onContinue;

  @override
  State<_ReceiveConflictCard> createState() => _ReceiveConflictCardState();
}

class _ReceiveConflictCardState extends State<_ReceiveConflictCard> {
  final _overwrite = <int>{};
  bool _submitting = false;

  Future<void> _continue(Set<int> overwrite) async {
    setState(() => _submitting = true);
    await widget.onContinue(overwrite);
    if (mounted) setState(() => _submitting = false);
  }

  @override
  Widget build(BuildContext context) {
    final eligible = widget.conflicts
        .where((item) => item['canOverwrite'] == true)
        .map((item) => item['index'] as int)
        .toSet();
    final all = eligible.isNotEmpty && _overwrite.length == eligible.length;
    return _TransferCard(
      icon: Icons.file_copy_outlined,
      amber: true,
      title: appText('发现同名项目'),
      subtitle: appText('勾选要覆盖的文件，其余项目会跳过。'),
      children: [
        if (eligible.isNotEmpty)
          CheckboxListTile(
            title: Text(appText('覆盖全部同名文件')),
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            value: all,
            onChanged: _submitting
                ? null
                : (value) => setState(() {
                    _overwrite.clear();
                    if (value == true) _overwrite.addAll(eligible);
                  }),
          ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 250),
          child: ListView.builder(
            primary: false,
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemCount: widget.conflicts.length,
            itemBuilder: (context, position) {
              final conflict = widget.conflicts[position];
              final index = conflict['index'] as int;
              final allowed = eligible.contains(index);
              return CheckboxListTile(
                dense: true,
                title: Text(conflict['path'] as String, softWrap: true),
                subtitle: allowed ? null : Text(appText('此项目无法覆盖，将跳过')),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                value: _overwrite.contains(index),
                onChanged: !allowed || _submitting
                    ? null
                    : (value) => setState(() {
                        if (value == true) {
                          _overwrite.add(index);
                        } else {
                          _overwrite.remove(index);
                        }
                      }),
              );
            },
          ),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton(
              onPressed: _submitting ? null : () => _continue(const {}),
              child: Text(appText('全部跳过')),
            ),
            FilledButton(
              onPressed: _submitting || _overwrite.isEmpty
                  ? null
                  : () => _continue(Set.of(_overwrite)),
              child: Text(appText('覆盖所选并继续')),
            ),
          ],
        ),
      ],
    );
  }
}

class _TransferCard extends StatelessWidget {
  const _TransferCard({
    required this.icon,
    required this.title,
    this.subtitle,
    this.onTap,
    this.onIconPressed,
    this.iconTooltip,
    this.amber = false,
    this.children = const [],
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback? onTap;
  final VoidCallback? onIconPressed;
  final String? iconTooltip;
  final bool amber;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final headerIcon = Icon(
      icon,
      size: 25,
      color: amber ? colors.onSecondaryContainer : colors.onPrimaryContainer,
    );
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: amber
                          ? colors.secondaryContainer
                          : colors.primaryContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: SizedBox.square(
                      dimension: 48,
                      child: onIconPressed == null
                          ? headerIcon
                          : IconButton(
                              onPressed: onIconPressed,
                              tooltip: iconTooltip,
                              icon: headerIcon,
                            ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (subtitle case final text? when text.isNotEmpty)
                          Text(
                            text,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (onTap != null)
                    Icon(
                      Icons.chevron_right_rounded,
                      color: colors.onSurfaceVariant,
                    ),
                ],
              ),
              for (final child in children) ...[
                const SizedBox(height: 12),
                child,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
