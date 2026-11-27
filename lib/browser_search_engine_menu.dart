import 'package:flutter/material.dart';

import 'browser_chrome.dart';
import 'browser_navigation.dart';
import 'app_language.dart';

class BrowserSearchEngineMenu extends StatefulWidget {
  const BrowserSearchEngineMenu({
    super.key,
    required this.engine,
    required this.onSelected,
  });

  final BrowserSearchEngine engine;
  final ValueChanged<BrowserSearchEngine> onSelected;

  @override
  State<BrowserSearchEngineMenu> createState() =>
      _BrowserSearchEngineMenuState();
}

class _BrowserSearchEngineMenuState extends State<BrowserSearchEngineMenu> {
  bool _expanded = false;

  Widget _engineIcon(BrowserSearchEngine engine, double size) => Image.asset(
    'assets/search-engines/${engine.name}.png',
    width: size,
    height: size,
    excludeFromSemantics: true,
  );

  PopupMenuItem<BrowserSearchEngine> _item(
    BrowserSearchEngine engine,
    ColorScheme colors,
  ) {
    final selected = engine == widget.engine;
    return PopupMenuItem(
      value: engine,
      padding: EdgeInsets.zero,
      child: Semantics(
        selected: selected,
        child: Ink(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            color: selected ? colors.primaryContainer : null,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Row(
            children: [
              _engineIcon(engine, 22),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  engine.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected
                        ? colors.onPrimaryContainer
                        : colors.onSurface,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              if (selected)
                Icon(Icons.check_rounded, size: 18, color: colors.primary),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final chipDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    return PopupMenuButton<BrowserSearchEngine>(
      tooltip: appText('选择搜索引擎'),
      position: PopupMenuPosition.under,
      offset: const Offset(0, 3),
      constraints: const BoxConstraints(minWidth: 184, maxWidth: 232),
      menuPadding: const EdgeInsets.all(6),
      color: colors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: BrowserChrome.ink.withValues(alpha: .22),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: BrowserChrome.outline),
      ),
      popUpAnimationStyle: reduceMotion
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInOutCubic,
            ),
      onOpened: () => setState(() => _expanded = true),
      onCanceled: () => setState(() => _expanded = false),
      onSelected: (engine) {
        setState(() => _expanded = false);
        widget.onSelected(engine);
      },
      itemBuilder: (_) => [
        for (final engine in BrowserSearchEngine.values) _item(engine, colors),
      ],
      child: Semantics(
        label: appText('搜索引擎\n{0}', [widget.engine.label]),
        button: true,
        excludeSemantics: true,
        child: SizedBox(
          height: 48,
          child: Center(
            widthFactor: 1,
            child: Ink(
              padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
              decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedSwitcher(
                    duration: chipDuration,
                    switchInCurve: Curves.easeOut,
                    switchOutCurve: Curves.easeIn,
                    layoutBuilder: (current, previous) => Stack(
                      alignment: Alignment.centerLeft,
                      children: [...previous, ?current],
                    ),
                    child: Row(
                      key: ValueKey(widget.engine),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _engineIcon(widget.engine, 17),
                        const SizedBox(width: 7),
                        Text(
                          widget.engine.label,
                          style: TextStyle(color: colors.onPrimaryContainer),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 3),
                  AnimatedRotation(
                    turns: _expanded ? .5 : 0,
                    duration: chipDuration,
                    curve: Curves.easeOutCubic,
                    child: Icon(
                      Icons.expand_more_rounded,
                      size: 17,
                      color: colors.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
