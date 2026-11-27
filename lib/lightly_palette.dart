import 'package:flutter/material.dart';

// Match the Windows download theme across the Android browser and downloads.
abstract final class LightlyPalette {
  static const primary = Color(0xffb92330);
  static const primaryContainer = Color(0xffffe6e7);
  static const surface = Color(0xfffffcf9);
  static const surfaceLow = Color(0xfffff8f2);
  static const ink = Color(0xff322724);
  static const mutedInk = Color(0xff6b5751);
  static const outline = Color(0xffeadbd3);

  static final colors = ColorScheme.fromSeed(seedColor: primary).copyWith(
    primary: primary,
    onPrimary: Colors.white,
    primaryContainer: primaryContainer,
    onPrimaryContainer: const Color(0xff8f1825),
    secondary: const Color(0xffe8ac27),
    onSecondary: const Color(0xff392700),
    secondaryContainer: const Color(0xffffe8ac),
    onSecondaryContainer: const Color(0xff654300),
    surface: surface,
    surfaceContainerLow: surfaceLow,
    surfaceContainerHigh: const Color(0xfff5ebe5),
    onSurface: ink,
    onSurfaceVariant: mutedInk,
    outlineVariant: outline,
  );
}
