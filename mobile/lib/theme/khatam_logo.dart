import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_colors.dart';

/// The Amaan mark: an 8-point star (khatam) built from two overlapping
/// squares — one axis-aligned, one rotated 45° — in primary teal and gold,
/// with a keyhole silhouette "cut" from the center. Matches the SVG
/// construction in design/amaan-design-system.html (`starPoints` +
/// `buildLogo`): the keyhole isn't a true cutout, it's a circle + rounded
/// rect painted in whatever sits behind the mark.
class KhatamLogoPainter extends CustomPainter {
  const KhatamLogoPainter({
    required this.primary,
    required this.gold,
    required this.keyholeColor,
  });

  final Color primary;
  final Color gold;
  final Color keyholeColor;

  static List<Offset> _squarePoints(Offset center, double r, double rotationDeg) {
    return List.generate(4, (i) {
      final angle = (rotationDeg + i * 90 - 90) * math.pi / 180;
      return Offset(
        center.dx + r * math.cos(angle),
        center.dy + r * math.sin(angle),
      );
    });
  }

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = size.shortestSide * 0.42;

    final squareA = Path()..addPolygon(_squarePoints(center, r, 0), true);
    final squareB = Path()..addPolygon(_squarePoints(center, r, 45), true);

    canvas.drawPath(squareA, Paint()..color = primary.withValues(alpha: 0.92));
    canvas.drawPath(squareB, Paint()..color = gold.withValues(alpha: 0.85));

    final keyholePaint = Paint()..color = keyholeColor;
    final circleCenter = Offset(center.dx, center.dy - size.shortestSide * 0.06);
    canvas.drawCircle(circleCenter, size.shortestSide * 0.07, keyholePaint);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          center.dx - size.shortestSide * 0.04,
          center.dy - size.shortestSide * 0.02,
          size.shortestSide * 0.08,
          size.shortestSide * 0.13,
        ),
        Radius.circular(size.shortestSide * 0.03),
      ),
      keyholePaint,
    );
  }

  @override
  bool shouldRepaint(covariant KhatamLogoPainter oldDelegate) =>
      oldDelegate.primary != primary ||
      oldDelegate.gold != gold ||
      oldDelegate.keyholeColor != keyholeColor;
}

/// Static mark. [keyholeColor] should match whatever surface it sits on
/// (defaults to the theme background) since the keyhole is faked with an
/// opaque overpaint, not a real clip.
class KhatamLogo extends StatelessWidget {
  const KhatamLogo({
    super.key,
    this.size = 96,
    this.primaryColor,
    this.goldColor,
    this.keyholeColor,
  });

  final double size;
  final Color? primaryColor;
  final Color? goldColor;
  final Color? keyholeColor;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return CustomPaint(
      size: Size.square(size),
      painter: KhatamLogoPainter(
        primary: primaryColor ?? c.primary,
        gold: goldColor ?? c.gold,
        keyholeColor: keyholeColor ?? c.background,
      ),
    );
  }
}

/// Slow pulsing variant for the incoming-call screen. Skips the animation
/// entirely when the platform requests reduced motion.
class PulsingKhatamLogo extends StatefulWidget {
  const PulsingKhatamLogo({
    super.key,
    this.size = 120,
    this.primaryColor,
    this.goldColor,
    required this.keyholeColor,
  });

  final double size;
  final Color? primaryColor;
  final Color? goldColor;
  final Color keyholeColor;

  @override
  State<PulsingKhatamLogo> createState() => _PulsingKhatamLogoState();
}

class _PulsingKhatamLogoState extends State<PulsingKhatamLogo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final logo = KhatamLogo(
      size: widget.size,
      primaryColor: widget.primaryColor,
      goldColor: widget.goldColor,
      keyholeColor: widget.keyholeColor,
    );

    if (MediaQuery.of(context).disableAnimations) return logo;

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final scale = 1.0 + (_controller.value * 0.08);
        return Transform.scale(scale: scale, child: child);
      },
      child: logo,
    );
  }
}
