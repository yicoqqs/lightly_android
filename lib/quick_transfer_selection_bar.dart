import 'package:flutter/material.dart';

import 'app_language.dart';

class QuickTransferSelectionBar extends StatelessWidget {
  const QuickTransferSelectionBar({
    super.key,
    required this.child,
    required this.visible,
    required this.allSelected,
    required this.onSelectAll,
    required this.onDelete,
  });

  final Widget child;
  final bool visible;
  final bool allSelected;
  final VoidCallback? onSelectAll;
  final VoidCallback? onDelete;

  static double heightOf(BuildContext context) =>
      40 + MediaQuery.textScalerOf(context).scale(24);

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ClipRect(
      child: Stack(
        children: [
          child,
          PositionedDirectional(
            start: 0,
            end: 0,
            bottom: 0,
            child: IgnorePointer(
              ignoring: !visible,
              child: ExcludeFocus(
                excluding: !visible,
                child: ExcludeSemantics(
                  excluding: !visible,
                  child: AnimatedSlide(
                    offset: visible ? Offset.zero : const Offset(0, 1),
                    curve: Curves.easeInOutCubic,
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 220),
                    child: Material(
                      color: colors.surface,
                      elevation: 3,
                      shadowColor: colors.shadow.withValues(alpha: 0.18),
                      child: SizedBox(
                        height: heightOf(context),
                        child: Row(
                          children: [
                            Expanded(
                              child: TextButton.icon(
                                onPressed: visible ? onSelectAll : null,
                                icon: Icon(
                                  allSelected
                                      ? Icons.deselect_rounded
                                      : Icons.select_all_rounded,
                                ),
                                label: Text(
                                  appText(allSelected ? '取消全选' : '全选'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                            Expanded(
                              child: TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: colors.error,
                                ),
                                onPressed: visible ? onDelete : null,
                                icon: const Icon(Icons.delete_outline_rounded),
                                label: Text(
                                  appText('删除'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
