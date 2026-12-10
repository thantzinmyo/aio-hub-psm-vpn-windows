// Window geometry: default size/position + restore validation.
//
// Alexander's word (screenshot): the app opens at ~1280x800 on a
// 1920x1080 screen — desktop visible on all four sides, slightly
// right of center — NOT the old narrow 430px column and NOT
// maximized. The last size/position is remembered across launches
// and clamped inside the current monitor's work area, so a saved
// rect from a removed monitor can never strand the window
// off-screen.

import 'dart:ui';

/// Default window size (anchor: 1280x800 on a 1920x1080 screen).
const double kDefaultWindowWidth = 1280;
const double kDefaultWindowHeight = 800;

/// Minimum window size — the layout must never crush below this.
const double kMinWindowWidth = 900;
const double kMinWindowHeight = 600;

/// Resolve the rect to open the window with.
///
/// [workSize]/[workOffset] describe the primary display's work area
/// (visible size/position — the screen minus the taskbar).
/// Saved values of 0 mean "never saved" and fall back to the
/// default. A saved rect is clamped inside the work area.
Rect resolveWindowGeometry({
  required Size workSize,
  required Offset workOffset,
  required double savedWidth,
  required double savedHeight,
  required double savedX,
  required double savedY,
}) {
  final maxW = workSize.width;
  final maxH = workSize.height;
  double width = savedWidth > 0 ? savedWidth : kDefaultWindowWidth;
  double height = savedHeight > 0 ? savedHeight : kDefaultWindowHeight;
  width = width.clamp(
      maxW < kMinWindowWidth ? maxW : kMinWindowWidth, maxW);
  height = height.clamp(
      maxH < kMinWindowHeight ? maxH : kMinWindowHeight, maxH);

  double x;
  double y;
  if (savedWidth > 0) {
    x = savedX;
    y = savedY;
  } else {
    // Default: centered, nudged ~100px right of center (the
    // screenshot's left margin is wider than the right one),
    // small top margin so the desktop shows above the window.
    x = workOffset.dx + (maxW - width) / 2 + 100;
    y = workOffset.dy + 40;
  }
  // Keep at least 200px of width / 100px of height on-screen.
  final minX = workOffset.dx;
  final maxX = workOffset.dx + maxW - 200;
  final minY = workOffset.dy;
  final maxY = workOffset.dy + maxH - 100;
  x = x.clamp(minX, maxX > minX ? maxX : minX);
  y = y.clamp(minY, maxY > minY ? maxY : minY);
  return Rect.fromLTWH(x, y, width, height);
}
