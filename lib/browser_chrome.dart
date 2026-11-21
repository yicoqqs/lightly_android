import 'package:flutter/material.dart';

enum BrowserCommand {
  back('后退', Icons.arrow_back),
  reload('刷新', Icons.refresh),
  home('主页', Icons.home_outlined),
  newTab('新建标签页', Icons.add),
  downloads('打开下载标签页', Icons.download_outlined),
  menu('浏览器菜单', Icons.more_vert);

  const BrowserCommand(this.label, this.icon);
  final String label;
  final IconData icon;
}

class BrowserChrome {
  static const surface = Color(0xfff0f7f3);
  static const ink = Color(0xff173b33);
  static const accent = Color(0xff00745c);
  static const outline = Color(0xffd5e6dd);
}

class BrowserActionButton extends StatelessWidget {
  const BrowserActionButton({
    super.key,
    required this.command,
    required this.onPressed,
    this.compact = false,
    this.selected,
  });

  final BrowserCommand command;
  final VoidCallback? onPressed;
  final bool compact;
  final bool? selected;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: command.label,
    visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
    color: BrowserChrome.ink,
    isSelected: selected,
    style: selected == true
        ? IconButton.styleFrom(backgroundColor: const Color(0xffc8eee0))
        : null,
    icon: Icon(command.icon, size: compact ? 18 : 24),
    onPressed: onPressed,
  );
}

class BrowserAddressField extends StatelessWidget {
  const BrowserAddressField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.onSubmitted,
    this.compact = false,
    this.leading,
    this.trailing,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onSubmitted;
  final bool compact;
  final Widget? leading;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(24),
      borderSide: const BorderSide(color: BrowserChrome.outline),
    );
    return TextField(
      controller: controller,
      focusNode: focusNode,
      onSubmitted: onSubmitted,
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: TextInputType.url,
      textInputAction: TextInputAction.go,
      textAlignVertical: TextAlignVertical.center,
      cursorColor: BrowserChrome.accent,
      style: TextStyle(fontSize: compact ? 13 : 15),
      decoration: InputDecoration(
        hintText: '搜索或输入网址',
        hintStyle: TextStyle(
          fontSize: compact ? 13 : 14,
          color: const Color(0xff486158),
        ),
        prefixIcon:
            leading ??
            const Icon(Icons.search, size: 20, color: BrowserChrome.ink),
        prefixIconConstraints: compact
            ? const BoxConstraints.tightFor(width: 41)
            : null,
        suffixIcon: trailing,
        suffixIconConstraints: compact
            ? const BoxConstraints.tightFor(width: 34, height: 30)
            : null,
        filled: true,
        fillColor: const Color(0xfff9fdfb),
        isDense: true,
        contentPadding: compact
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
