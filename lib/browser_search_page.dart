import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'browser_chrome.dart';
import 'browser_navigation.dart';
import 'browser_search_engine_menu.dart';
import 'app_language.dart';

typedef _KeyboardFrame = ({double bottom, double target, double progress});

class BrowserHomeSearchRoute extends MaterialPageRoute<String> {
  BrowserHomeSearchRoute({required super.builder});

  @override
  Duration get transitionDuration => const Duration(milliseconds: 360);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 260);

  @override
  DelegatedTransitionBuilder? get delegatedTransition => null;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

class BrowserSearchPage extends StatefulWidget {
  const BrowserSearchPage({
    super.key,
    required this.initialInput,
    required this.engine,
    required this.recent,
    required this.onEngineSelected,
    required this.onClearRecent,
    this.entryBottom,
  });

  final String initialInput;
  final BrowserSearchEngine engine;
  final List<String> recent;
  final ValueChanged<BrowserSearchEngine> onEngineSelected;
  final VoidCallback onClearRecent;
  final double? entryBottom;

  @override
  State<BrowserSearchPage> createState() => _BrowserSearchPageState();
}

class _BrowserSearchPageState extends State<BrowserSearchPage>
    with SingleTickerProviderStateMixin {
  late final _controller = TextEditingController.fromValue(
    TextEditingValue(
      text: widget.initialInput,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: widget.initialInput.length,
      ),
    ),
  );
  final _focus = FocusNode();
  late final _fallbackTravel =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 240),
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed) _enteringDock = false;
      });
  StreamSubscription<Object?>? _keyboardMotion;
  _KeyboardFrame? _keyboardFrame;
  Timer? _waitForKeyboard;
  Animation<double>? _routeMotion;
  bool _enteringDock = true;
  double? _laidOutBottom;
  double? _returnBottom;
  double _returnProgress = 1;
  late var _engine = widget.engine;
  late var _recent = widget.recent;

  @override
  void initState() {
    super.initState();
    if (widget.entryBottom == null) return;
    if (Platform.isAndroid) {
      _keyboardMotion = const EventChannel(
        'lightly/search_keyboard_motion',
      ).receiveBroadcastStream().listen(_onKeyboardFrame);
    }
    // Hardware keyboards may focus the field without changing the window insets.
    _waitForKeyboard = Timer(
      const Duration(milliseconds: 420),
      _animateFallbackDock,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.entryBottom == null) return;
    final routeMotion = ModalRoute.of(context)?.animation;
    if (routeMotion != _routeMotion) {
      _routeMotion?.removeStatusListener(_onRouteMotion);
      _routeMotion = routeMotion;
      _routeMotion?.addStatusListener(_onRouteMotion);
    }
    if (MediaQuery.viewInsetsOf(context).bottom > 0) _animateFallbackDock();
  }

  void _onKeyboardFrame(Object? data) {
    if (_returnBottom != null || data is! Map) return;
    final bottom = data['bottom'] as num?;
    final target = data['target'] as num?;
    final fraction = data['progress'] as num?;
    if (bottom == null || target == null || fraction == null) return;
    final progress = fraction.toDouble().clamp(0.0, 1.0);
    setState(() {
      _keyboardFrame = progress < 1
          ? (
              bottom: bottom.toDouble(),
              target: target.toDouble(),
              progress: progress,
            )
          : null;
      if (target > 0 && _enteringDock) {
        _waitForKeyboard?.cancel();
        _fallbackTravel.stop();
        if (progress == 1) _enteringDock = false;
      }
    });
  }

  void _animateFallbackDock() {
    if (!_enteringDock ||
        _returnBottom != null ||
        _keyboardFrame != null ||
        _fallbackTravel.isAnimating)
      return;
    _waitForKeyboard?.cancel();
    _fallbackTravel.forward();
  }

  void _onRouteMotion(AnimationStatus status) {
    if (status != AnimationStatus.reverse || _returnBottom != null) return;
    // Keep the return anchored at the last drawn position as the IME dismisses.
    _returnBottom = _laidOutBottom ?? widget.entryBottom;
    _returnProgress = _routeMotion!.value;
    _waitForKeyboard?.cancel();
    _fallbackTravel.stop();
    _focus.unfocus();
  }

  double _cardBottom(MediaQueryData media, double entry, double padding) {
    final returningFrom = _returnBottom;
    if (returningFrom != null) {
      if (_returnProgress == 0) return entry;
      final progress = (_routeMotion!.value / _returnProgress).clamp(0.0, 1.0);
      return lerpDouble(
        entry,
        returningFrom,
        Curves.easeInOutCubic.transform(progress),
      )!;
    }

    final frame = _keyboardFrame;
    final keyboardInset = frame == null
        ? media.viewInsets.bottom
        : frame.bottom / media.devicePixelRatio;
    final liveBottom =
        media.size.height -
        math.max(media.viewPadding.bottom, keyboardInset) -
        padding;
    if (!_enteringDock) return liveBottom;
    if (frame != null && frame.target > 0) {
      final targetInset = math.max(
        media.viewPadding.bottom,
        frame.target / media.devicePixelRatio,
      );
      final targetBottom = media.size.height - targetInset - padding;
      return math.min(
        liveBottom,
        lerpDouble(entry, targetBottom, frame.progress)!,
      );
    }
    final progress = Curves.easeInOutCubic.transform(_fallbackTravel.value);
    return lerpDouble(math.min(entry, liveBottom), liveBottom, progress)!;
  }

  @override
  void dispose() {
    _waitForKeyboard?.cancel();
    unawaited(_keyboardMotion?.cancel());
    _routeMotion?.removeStatusListener(_onRouteMotion);
    if (widget.entryBottom != null) _fallbackTravel.dispose();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit(String value) {
    final input = value.trim();
    if (input.isNotEmpty) {
      _focus.unfocus();
      Navigator.pop(context, input);
    }
  }

  Future<void> _clearRecent() async {
    final clear = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(appText('清空搜索记录？')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(appText('清空')),
          ),
        ],
      ),
    );
    if (clear == true && mounted) {
      setState(() => _recent = const []);
      widget.onClearRecent();
    }
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final entryBottom = widget.entryBottom;
    final fromHome = entryBottom != null;
    final animation = _routeMotion;
    final fade = animation?.drive(CurveTween(curve: Curves.easeOutCubic));
    final media = MediaQuery.of(context);
    const verticalGap = 8.0;
    final appBar = AppBar(
      title: Text(appText('搜索')),
      centerTitle: true,
      backgroundColor: BrowserChrome.surface,
      surfaceTintColor: Colors.transparent,
      actions: [
        if (_recent.isNotEmpty)
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded),
            tooltip: appText('清空搜索记录'),
            onPressed: _clearRecent,
          ),
      ],
    );
    final composer = _composer(fromHome: fromHome);
    final history = _history(colors);
    final page = Scaffold(
      backgroundColor: fade == null
          ? BrowserChrome.surface
          : Colors.transparent,
      resizeToAvoidBottomInset: !fromHome,
      appBar: fade == null
          ? appBar
          : PreferredSize(
              preferredSize: appBar.preferredSize,
              child: FadeTransition(opacity: fade, child: appBar),
            ),
      body: SafeArea(
        top: false,
        bottom: !fromHome,
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: fromHome ? 520 : 560),
            child: AnimatedBuilder(
              animation: Listenable.merge([
                animation,
                if (fromHome) _fallbackTravel,
              ]),
              builder: (context, _) {
                final horizontalGap = fromHome ? 20.0 : 16.0;
                var bottomGap = verticalGap;
                if (entryBottom != null) {
                  final bottom = _cardBottom(media, entryBottom, verticalGap);
                  _laidOutBottom = bottom;
                  bottomGap = media.size.height - bottom;
                }
                return Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalGap,
                    verticalGap,
                    horizontalGap,
                    bottomGap,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: fade == null
                            ? history
                            : FadeTransition(opacity: fade, child: history),
                      ),
                      const SizedBox(height: 8),
                      composer,
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    if (fade == null) return page;
    return Stack(
      fit: StackFit.expand,
      children: [
        FadeTransition(
          opacity: fade,
          child: const ColoredBox(color: BrowserChrome.surface),
        ),
        page,
      ],
    );
  }

  Widget _composer({required bool fromHome}) => Card(
    child: Padding(
      padding: fromHome
          ? const EdgeInsets.fromLTRB(12, 8, 8, 4)
          : const EdgeInsets.fromLTRB(10, 4, 8, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BrowserAddressField(
            controller: _controller,
            focusNode: _focus,
            autofocus: true,
            inputAction: TextInputAction.search,
            onSubmitted: _submit,
            inSearchCard: true,
            trailing: ValueListenableBuilder<TextEditingValue>(
              valueListenable: _controller,
              builder: (_, value, _) => value.text.isEmpty
                  ? (fromHome
                        ? const SizedBox.square(dimension: 48)
                        : const SizedBox.shrink())
                  : IconButton(
                      tooltip: appText('清除输入'),
                      icon: const Icon(Icons.close_rounded),
                      onPressed: _controller.clear,
                    ),
            ),
          ),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                BrowserSearchEngineMenu(
                  engine: _engine,
                  onSelected: (engine) {
                    setState(() => _engine = engine);
                    widget.onEngineSelected(engine);
                  },
                ),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _controller,
                  builder: (_, value, _) => IconButton.filled(
                    tooltip: appText('搜索或打开'),
                    icon: const Icon(Icons.arrow_forward_rounded),
                    onPressed: value.text.trim().isEmpty
                        ? null
                        : () => _submit(value.text),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget _history(ColorScheme colors) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = constraints.maxWidth >= 300 ? 2 : 1;
      const gap = 8.0;
      final itemWidth = (constraints.maxWidth - (columns - 1) * gap) / columns;
      return ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
            child: Text(
              appText('搜索记录'),
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ),
          if (_recent.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                appText('暂无搜索记录'),
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
            )
          else
            Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final entry in _recent)
                  SizedBox(
                    width: itemWidth,
                    child: Material(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => _submit(entry),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 12,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.history_rounded,
                                size: 17,
                                color: colors.onSurfaceVariant,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  entry,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
        ],
      );
    },
  );
}
