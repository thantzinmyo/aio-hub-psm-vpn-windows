// Animated "network" background — a faithful Flutter port of the
// Kotlin app's NetworkCanvas (ui/theme/NetworkBackground.kt).
//
// Gold particles drifting slowly across the screen, joined by thin
// lines when they are close — the constellation / network effect,
// in the app's own accent colour. It sits behind the content /
// gradient, very subtle (low alpha), so text stays crisp.
//
// Performance: 42 particles, ~30 fps, and only this canvas
// repaints each frame — the screen content above it never does.
// The animation pauses when the window is minimized / not focused
// (windowActive), so it costs nothing while the user is elsewhere.

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// True while the window is focused and not minimized — the BG
/// animation runs only then. Set by main.dart's WindowListener.
final ValueNotifier<bool> windowActive = ValueNotifier<bool>(true);

class _Particle {
  double x, y; // normalised 0..1 across the screen
  double vx, vy; // drift per frame (normalised)
  final double r; // radius in logical px
  _Particle(this.x, this.y, this.vx, this.vy, this.r);
}

/// Screen background: radial accent glow at the top fading to the
/// theme background, with the animated network canvas behind the
/// content — the Kotlin GradientBackground (Theme.kt).
class ScreenBackground extends StatelessWidget {
  final Widget child;
  final Color accent;
  final bool dark;
  const ScreenBackground({
    super.key,
    required this.child,
    required this.accent,
    required this.dark,
  });

  @override
  Widget build(BuildContext context) {
    // Kotlin's AccentGlow(): a very dark tint of the accent. Dark
    // theme fades glow -> #121216 -> background; light theme is
    // pure white at every stop (Android v1.4.7 rule).
    final glow = Color.lerp(const Color(0xFF000000), accent, 0.16)!;
    final bg = dark ? const Color(0xFF0B0B0D) : const Color(0xFFFFFFFF);
    final mid = dark ? const Color(0xFF121216) : const Color(0xFFFFFFFF);
    // Dots use the accent in dark theme; in light theme the darker
    // text variant (Kotlin's AccentText light) so they stay visible.
    final dotColor = dark
        ? accent
        : HSLColor.fromColor(accent)
            .withLightness(
                (HSLColor.fromColor(accent).lightness * 0.55)
                    .clamp(0.0, 1.0))
            .toColor();
    return Stack(
      children: [
        Positioned.fill(
          child: Container(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(0.0, -1.16),
                radius: 1.15,
                colors: dark ? [glow, mid, bg] : [bg, bg, bg],
              ),
            ),
          ),
        ),
        Positioned.fill(child: NetworkCanvas(color: dotColor)),
        child,
      ],
    );
  }
}

class NetworkCanvas extends StatefulWidget {
  final Color color;
  const NetworkCanvas({super.key, required this.color});

  @override
  State<NetworkCanvas> createState() => _NetworkCanvasState();
}

class _NetworkCanvasState extends State<NetworkCanvas> {
  late final List<_Particle> _particles;
  int _tick = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    final rnd = math.Random();
    _particles = List.generate(
      42,
      (_) => _Particle(
        rnd.nextDouble(),
        rnd.nextDouble(),
        (rnd.nextDouble() - 0.5) * 0.0009,
        (rnd.nextDouble() - 0.5) * 0.0009,
        2.4 * (0.7 + rnd.nextDouble() * 0.7),
      ),
    );
    windowActive.addListener(_onActiveChanged);
    if (windowActive.value) _start();
  }

  void _onActiveChanged() {
    if (windowActive.value) {
      _start();
    } else {
      _stop();
    }
  }

  void _start() {
    _timer ??= Timer.periodic(const Duration(milliseconds: 33), (_) {
      for (final p in _particles) {
        p.x += p.vx;
        p.y += p.vy;
        if (p.x < 0) {
          p.x = 0;
          p.vx = -p.vx;
        }
        if (p.x > 1) {
          p.x = 1;
          p.vx = -p.vx;
        }
        if (p.y < 0) {
          p.y = 0;
          p.vy = -p.vy;
        }
        if (p.y > 1) {
          p.y = 1;
          p.vy = -p.vy;
        }
      }
      if (mounted) setState(() => _tick++);
    });
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _stop();
    windowActive.removeListener(_onActiveChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _NetworkPainter(_particles, _tick, widget.color),
      size: Size.infinite,
    );
  }
}

class _NetworkPainter extends CustomPainter {
  final List<_Particle> particles;
  final int tick;
  final Color color;
  const _NetworkPainter(this.particles, this.tick, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final shimmer = 0.45 + 0.07 * math.sin(tick * 0.06);
    // Lines first (behind the dots).
    final linePaint = Paint()..strokeWidth = 1;
    for (var i = 0; i < particles.length; i++) {
      for (var j = i + 1; j < particles.length; j++) {
        final a = particles[i];
        final b = particles[j];
        final dx = (a.x - b.x) * size.width;
        final dy = (a.y - b.y) * size.height;
        final d = math.sqrt(dx * dx + dy * dy);
        if (d < 110) {
          linePaint.color =
              color.withValues(alpha: (1 - d / 110) * 0.16);
          canvas.drawLine(
            Offset(a.x * size.width, a.y * size.height),
            Offset(b.x * size.width, b.y * size.height),
            linePaint,
          );
        }
      }
    }
    // Dots on top — crisp, not blurred.
    final dotPaint = Paint()..color = color.withValues(alpha: shimmer);
    for (final p in particles) {
      canvas.drawCircle(
        Offset(p.x * size.width, p.y * size.height),
        p.r,
        dotPaint,
      );
    }
  }

  @override
  bool shouldRepaint(_NetworkPainter old) =>
      old.tick != tick ||
      old.particles != particles ||
      old.color != color;
}
