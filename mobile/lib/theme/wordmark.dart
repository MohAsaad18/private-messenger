import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import 'app_colors.dart';

/// "am" + gold "aan", Cairo 800, with the Arabic tagline underneath —
/// matches `.wordmark`/`.tagline` in design/amaan-design-system.html.
class AmaanWordmark extends StatelessWidget {
  const AmaanWordmark({
    super.key,
    this.fontSize = 32,
    this.showTagline = true,
    this.textColor,
  });

  final double fontSize;
  final bool showTagline;
  final Color? textColor;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final color = textColor ?? c.text;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        RichText(
          // Pinned LTR regardless of app locale: "Amaan" is a fixed brand
          // mark (like a logo), not translated content — it must always
          // read "am" then "aan" in that order.
          textDirection: TextDirection.ltr,
          text: TextSpan(
            style: GoogleFonts.cairo(
              fontSize: fontSize,
              fontWeight: FontWeight.w800,
              color: color,
            ),
            children: [
              const TextSpan(text: 'am'),
              TextSpan(text: 'aan', style: TextStyle(color: c.gold)),
            ],
          ),
        ),
        if (showTagline) ...[
          const SizedBox(height: 4),
          Text(
            'أمان · private by design',
            style: GoogleFonts.cairo(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: c.textMuted,
            ),
          ),
        ],
      ],
    );
  }
}
