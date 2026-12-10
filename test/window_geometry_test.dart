import 'dart:ui';

import 'package:aio_hub_psm_vpn/window_geometry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('resolveWindowGeometry', () {
    test('default on 1920x1080: 1280x800, right of center, top margin', () {
      final r = resolveWindowGeometry(
        workSize: const Size(1920, 1040),
        workOffset: Offset.zero,
        savedWidth: 0,
        savedHeight: 0,
        savedX: 0,
        savedY: 0,
      );
      expect(r.width, 1280);
      expect(r.height, 800);
      expect(r.left, 420); // (1920-1280)/2 + 100
      expect(r.top, 40);
    });

    test('saved geometry is restored when on-screen', () {
      final r = resolveWindowGeometry(
        workSize: const Size(1920, 1040),
        workOffset: Offset.zero,
        savedWidth: 1100,
        savedHeight: 700,
        savedX: 300,
        savedY: 100,
      );
      expect(r, const Rect.fromLTWH(300, 100, 1100, 700));
    });

    test('off-screen save is clamped back inside the work area', () {
      final r = resolveWindowGeometry(
        workSize: const Size(1920, 1040),
        workOffset: Offset.zero,
        savedWidth: 1280,
        savedHeight: 800,
        savedX: 5000,
        savedY: 3000,
      );
      expect(r.left, lessThanOrEqualTo(1920 - 200));
      expect(r.top, lessThanOrEqualTo(1040 - 100));
      expect(r.left, greaterThanOrEqualTo(0));
      expect(r.top, greaterThanOrEqualTo(0));
    });

    test('oversized save is clamped to the work area', () {
      final r = resolveWindowGeometry(
        workSize: const Size(1366, 728),
        workOffset: Offset.zero,
        savedWidth: 3000,
        savedHeight: 2000,
        savedX: 0,
        savedY: 0,
      );
      expect(r.width, 1366);
      expect(r.height, 728);
    });

    test('never smaller than the minimum on a small screen', () {
      final r = resolveWindowGeometry(
        workSize: const Size(1024, 700),
        workOffset: Offset.zero,
        savedWidth: 0,
        savedHeight: 0,
        savedX: 0,
        savedY: 0,
      );
      expect(r.width, 1024);
      expect(r.height, 700);
    });
  });
}
