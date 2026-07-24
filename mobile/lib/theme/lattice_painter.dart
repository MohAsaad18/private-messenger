import 'package:flutter/material.dart';

import 'app_colors.dart';

/// Mashrabiya-style crosshatch: two diagonal line sets (45°/135°) at low
/// opacity, matching the CSS double-linear-gradient in
/// design/amaan-design-system.html (22px grid, 5-8% gold opacity).
class LatticePainter extends CustomPainter {
  const LatticePainter({
    required this.color,
    this.opacity = 0.06,
    this.spacing = 22,
  });

  final Color color;
  final double opacity;
  final double spacing;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color.withValues(alpha: opacity)
      ..strokeWidth = 1;

    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height));

    final span = size.width + size.height;
    for (double x = -span; x < span; x += spacing) {
      canvas.drawLine(Offset(x, 0), Offset(x + size.height, size.height), paint);
      canvas.drawLine(Offset(x, size.height), Offset(x + size.height, 0), paint);
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant LatticePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.opacity != opacity ||
      oldDelegate.spacing != spacing;
}

/// Wraps [child] with the lattice texture painted behind it, full-bleed.
/// Intended for screen headers — visible but not distracting.
class LatticeBackground extends StatelessWidget {
  const LatticeBackground({super.key, this.opacity, required this.child});

  final double? opacity;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      children: [
        Positioned.fill(
          child: CustomPaint(
            painter: LatticePainter(
              color: c.gold,
              opacity: opacity ?? (isDark ? 0.08 : 0.06),
            ),
          ),
        ),
        child,
      ],
    );
  }
}
