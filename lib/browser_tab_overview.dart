import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'browser_navigation.dart';
import 'app_language.dart';

class BrowserTabCardData {
  const BrowserTabCardData({
    required this.id,
    required this.title,
    this.host,
    this.icon,
    this.preview,
    this.selected = false,
  });

  final int id;
  final String title;
  final String? host;
  final Uint8List? icon;
  final Uint8List? preview;
  final bool selected;
}

typedef _TabTransition = ({
  BrowserTabCardData card,
  Rect origin,
  Size viewport,
});

class BrowserTabOverview extends StatefulWidget {
  const BrowserTabOverview({
    super.key,
    required this.cards,
    required this.animation,
    required this.onSelect,
    required this.onClose,
    required this.onNewTab,
    required this.onCloseAll,
  });

  final ValueListenable<List<BrowserTabCardData>> cards;
  final Animation<double> animation;
  final ValueChanged<int> onSelect;

  /// Returns true when the close should take the user back to the browser.
  final bool Function(int) onClose;
  final VoidCallback onNewTab;
  final VoidCallback onCloseAll;

  @override
  State<BrowserTabOverview> createState() => _BrowserTabOverviewState();
}

class _BrowserTabOverviewState extends State<BrowserTabOverview> {
  final _scroll = ScrollController();
  final _viewport = GlobalKey();
  final _initialCard = GlobalKey();
  int? _initialTabId;
  _TabTransition? _entering;
  _TabTransition? _opening;
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    widget.animation.addStatusListener(_finishEntrance);
  }

  void _finishEntrance(AnimationStatus status) {
    if (status == AnimationStatus.completed && _entering != null) {
      setState(() => _entering = null);
    }
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_finishEntrance);
    _scroll.dispose();
    super.dispose();
  }

  _TabTransition? _measureCard(BrowserTabCardData card, BuildContext context) {
    final viewport = _viewport.currentContext?.findRenderObject();
    final box = context.findRenderObject();
    if (viewport is! RenderBox || box is! RenderBox || !box.hasSize) {
      return null;
    }
    return (
      card: card,
      origin: MatrixUtils.transformRect(
        box.getTransformTo(viewport),
        Offset.zero & box.size,
      ),
      viewport: viewport.size,
    );
  }

  void _open(BrowserTabCardData card, BuildContext cardContext) {
    if (_leaving) return;
    setState(() {
      _leaving = true;
      _entering = null;
      if (!MediaQuery.disableAnimationsOf(context)) {
        _opening = _measureCard(card, cardContext);
      }
    });
    widget.onSelect(card.id);
    Navigator.pop(context);
  }

  void _close(BrowserTabCardData card) {
    if (_leaving) return;
    if (widget.onClose(card.id)) _returnToBrowser();
  }

  void _returnToBrowser() {
    setState(() {
      _leaving = true;
      _entering = null;
    });
    Navigator.pop(context);
  }

  Future<void> _closeAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(appText('关闭全部标签页？')),
        content: Text(appText('下载任务会继续运行。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(appText('关闭全部')),
          ),
        ],
      ),
    );
    if (!mounted || _leaving || confirmed != true) return;
    widget.onCloseAll();
    _returnToBrowser();
  }

  Widget _stackCard(
    BrowserTabCardData card, {
    required double top,
    required double step,
    required double focusTop,
    required bool reduceMotion,
  }) {
    final swipeable = Dismissible(
      key: ValueKey(card.id),
      direction: DismissDirection.horizontal,
      dismissThresholds: const {
        DismissDirection.startToEnd: .28,
        DismissDirection.endToStart: .28,
      },
      movementDuration: reduceMotion ? Duration.zero : _cardMotion,
      resizeDuration: null,
      confirmDismiss: (_) async =>
          !_leaving && ModalRoute.of(context)?.isCurrent == true,
      onDismissed: (_) => _close(card),
      child: Builder(
        builder: (cardContext) => _TabCard(
          key: card.id == _initialTabId ? _initialCard : null,
          data: card,
          onOpen: () => _open(card, cardContext),
          onClose: () => _close(card),
        ),
      ),
    );
    if (reduceMotion) return swipeable;
    return ListenableBuilder(
      listenable: _scroll,
      child: swipeable,
      builder: (_, child) {
        final offset = _scroll.hasClients ? _scroll.offset : 0.0;
        final depth = ((top + 10 - offset - focusTop).abs() / (step * 2)).clamp(
          0.0,
          1.0,
        );
        return Transform.scale(
          scale: 1 - .085 * depth,
          alignment: Alignment.topCenter,
          child: child,
        );
      },
    );
  }

  static const _cardMotion = Duration(milliseconds: 210);

  Widget _stack(
    List<BrowserTabCardData> cards,
    bool reduceMotion,
  ) => LayoutBuilder(
    builder: (context, limits) {
      final height = (limits.maxHeight * .72).clamp(190.0, 650.0);
      final step = (limits.maxHeight * .27).clamp(88.0, 245.0);
      final selected = cards.indexWhere((card) => card.selected);
      final focusTop = math.max(10.0, limits.maxHeight - height - 16);
      if (_initialTabId == null && selected >= 0) {
        final initial = cards[selected];
        _initialTabId = initial.id;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_scroll.hasClients) return;
          final bottom = selected * step + height + 16;
          final offset = math.max(0.0, bottom - limits.maxHeight);
          _scroll.jumpTo(math.min(offset, _scroll.position.maxScrollExtent));
          if (reduceMotion) return;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final cardContext = _initialCard.currentContext;
            if (!mounted ||
                _leaving ||
                cardContext == null ||
                widget.animation.status != AnimationStatus.forward) {
              return;
            }
            final card = widget.cards.value.firstWhere(
              (card) => card.id == initial.id,
              orElse: () => initial,
            );
            setState(() => _entering = _measureCard(card, cardContext));
          });
        });
      }
      return ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(overscroll: false),
        child: SingleChildScrollView(
          controller: _scroll,
          physics: reduceMotion
              ? const ClampingScrollPhysics()
              : const BouncingScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 16),
          child: AnimatedContainer(
            duration: reduceMotion ? Duration.zero : _cardMotion,
            curve: Curves.easeOutCubic,
            height: height + (cards.length - 1) * step,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                for (var index = 0; index < cards.length; index++)
                  AnimatedPositioned(
                    key: ValueKey(cards[index].id),
                    duration: reduceMotion ? Duration.zero : _cardMotion,
                    curve: Curves.easeOutCubic,
                    top: index * step,
                    left: 0,
                    right: 0,
                    height: height,
                    child: _stackCard(
                      cards[index],
                      top: index * step,
                      step: step,
                      focusTop: focusTop,
                      reduceMotion: reduceMotion,
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return Scaffold(
      body: Stack(
        key: _viewport,
        fit: StackFit.expand,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [colors.surface, colors.surfaceContainerHighest],
              ),
            ),
            child: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 610),
                  child: ValueListenableBuilder(
                    valueListenable: widget.cards,
                    builder: (context, cards, _) => Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                          child: Text(
                            appText('标签页'),
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        Expanded(
                          child: _leaving && _opening == null
                              ? const SizedBox.shrink()
                              : _stack(cards, reduceMotion),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              IconButton(
                                tooltip: appText('返回网页'),
                                onPressed: () => Navigator.pop(context),
                                icon: const Icon(Icons.arrow_back_rounded),
                              ),
                              IconButton.filledTonal(
                                tooltip: appText('新建标签页'),
                                onPressed: cards.length >= browserTabLimit
                                    ? null
                                    : () {
                                        widget.onNewTab();
                                        Navigator.pop(context);
                                      },
                                icon: const Icon(Icons.add_rounded),
                              ),
                              IconButton(
                                tooltip: appText('关闭全部标签页'),
                                onPressed: _closeAll,
                                icon: const Icon(Icons.delete_outline_rounded),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if ((_opening ?? _entering) case final transition? when !reduceMotion)
            AnimatedBuilder(
              animation: widget.animation,
              child: ExcludeSemantics(
                child: _TabPreview(data: transition.card),
              ),
              builder: (context, child) {
                final opening = _opening != null;
                final remaining = 1 - widget.animation.value;
                final progress = Curves.easeOutCubic.transform(remaining);
                return Positioned.fromRect(
                  rect: Rect.lerp(
                    transition.origin,
                    Offset.zero & transition.viewport,
                    progress,
                  )!,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: opening ? 1 : (remaining * 5).clamp(0.0, 1.0),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(
                          lerpDouble(24, 0, progress)!,
                        ),
                        child: child,
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _TabCard extends StatelessWidget {
  const _TabCard({
    super.key,
    required this.data,
    required this.onOpen,
    required this.onClose,
  });

  final BrowserTabCardData data;
  final VoidCallback onOpen;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final icon = data.icon;
    return Semantics(
      selected: data.selected,
      child: Material(
        elevation: data.selected ? 4 : 2,
        color: colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(
            color: data.selected ? colors.primary : colors.outlineVariant,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpen,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 16, right: 6),
                child: Row(
                  children: [
                    if (icon != null)
                      Image.memory(
                        icon,
                        width: 22,
                        height: 22,
                        errorBuilder: (_, _, _) =>
                            const Icon(Icons.language_rounded, size: 22),
                      )
                    else
                      Icon(
                        data.host == null
                            ? Icons.home_outlined
                            : Icons.language_rounded,
                        color: colors.primary,
                        size: 22,
                      ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        data.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: appText('关闭标签页'),
                      onPressed: onClose,
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(17),
                    child: _TabPreview(data: data),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TabPreview extends StatelessWidget {
  const _TabPreview({required this.data});

  final BrowserTabCardData data;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final preview = data.preview;
    final placeholder = ColoredBox(
      color: colors.surfaceContainerLow,
      child: Center(
        child: data.host == null
            ? Image.asset('assets/red-pony-swallow.png', width: 50, height: 50)
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.language_rounded, color: colors.primary, size: 32),
                  if (data.host case final host?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: Text(
                        host,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
      ),
    );
    if (preview == null) return placeholder;
    return SizedBox.expand(
      child: Image.memory(
        preview,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => placeholder,
      ),
    );
  }
}
