import 'package:flutter/material.dart';

import 'lightly_palette.dart';
import 'app_language.dart';

enum BrowserCommand {
  home('主页', Icons.home_outlined),
  newTab('新建标签页', Icons.add),
  downloads('打开下载', Icons.download_outlined),
  menu('网页菜单', Icons.menu_rounded);

  const BrowserCommand(this.label, this.icon);
  final String label;
  final IconData icon;
}

class BrowserChrome {
  static const surface = LightlyPalette.surfaceLow;
  static const ink = LightlyPalette.ink;
  static const accent = LightlyPalette.primary;
  static const outline = LightlyPalette.outline;
}

class BrowserActionButton extends StatelessWidget {
  const BrowserActionButton({
    super.key,
    required this.command,
    required this.onPressed,
    this.compact = false,
    this.selected,
    this.badgeCount = 0,
  });

  final BrowserCommand command;
  final VoidCallback? onPressed;
  final bool compact;
  final bool? selected;
  final int badgeCount;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final icon = Icon(command.icon, size: compact ? 18 : 24);
    return IconButton(
      tooltip: appText(command.label),
      visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
      color: BrowserChrome.ink,
      isSelected: selected,
      style: selected == true
          ? IconButton.styleFrom(
              backgroundColor: LightlyPalette.primaryContainer,
            )
          : null,
      icon: badgeCount > 0
          ? Semantics(
              label: appText('{0} 项未完成下载', [badgeCount]),
              excludeSemantics: true,
              child: Badge.count(
                count: badgeCount,
                maxCount: 99,
                backgroundColor: BrowserChrome.accent,
                textColor: LightlyPalette.colors.onPrimary,
                child: icon,
              ),
            )
          : icon,
      onPressed: onPressed,
    );
  }
}

class BrowserAddressField extends StatelessWidget {
  const BrowserAddressField({
    super.key,
    required this.controller,
    this.focusNode,
    required this.onSubmitted,
    this.compact = false,
    this.inSearchCard = false,
    this.autofocus = false,
    this.onActivate,
    this.inputAction = TextInputAction.go,
    this.leading,
    this.trailing,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final ValueChanged<String> onSubmitted;
  final bool compact;
  final bool inSearchCard;
  final bool autofocus;
  final VoidCallback? onActivate;
  final TextInputAction inputAction;
  final Widget? leading;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final border = inSearchCard
        ? InputBorder.none
        : OutlineInputBorder(
            borderRadius: BorderRadius.circular(24),
            borderSide: const BorderSide(color: BrowserChrome.outline),
          );
    return TextField(
      controller: controller,
      focusNode: focusNode,
      onSubmitted: onSubmitted,
      autofocus: autofocus,
      onTap: onActivate,
      readOnly: onActivate != null,
      canRequestFocus: onActivate == null,
      enableInteractiveSelection: onActivate == null,
      autocorrect: false,
      keyboardType: TextInputType.text,
      textInputAction: inputAction,
      textAlignVertical: TextAlignVertical.center,
      cursorColor: BrowserChrome.accent,
      style: TextStyle(fontSize: compact ? 13 : 15),
      decoration: InputDecoration(
        hintText: appText('搜索或输入网址'),
        hintStyle: TextStyle(
          fontSize: compact ? 13 : 14,
          color: LightlyPalette.mutedInk,
        ),
        prefixIcon:
            leading ??
            (inSearchCard
                ? null
                : const Icon(Icons.search, size: 20, color: BrowserChrome.ink)),
        prefixIconConstraints: compact
            ? const BoxConstraints.tightFor(width: 41)
            : null,
        suffixIcon: trailing,
        suffixIconConstraints: compact
            ? const BoxConstraints.tightFor(width: 34, height: 30)
            : null,
        filled: !inSearchCard,
        fillColor: LightlyPalette.surface,
        isDense: true,
        contentPadding: inSearchCard
            ? const EdgeInsets.fromLTRB(8, 14, 8, 14)
            : compact
            ? const EdgeInsets.only(right: 12)
            : const EdgeInsets.symmetric(vertical: 10),
        enabledBorder: border,
        disabledBorder: border.copyWith(
          borderSide: const BorderSide(color: BrowserChrome.outline),
        ),
        focusedBorder: border.copyWith(
          borderSide: const BorderSide(color: BrowserChrome.accent, width: 2),
        ),
      ),
    );
  }
}
