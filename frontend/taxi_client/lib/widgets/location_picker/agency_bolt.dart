import 'package:flutter/material.dart';

import 'picker_palette.dart';

/// Rayo de la agencia dibujado con el mismo path del SVG de marca.
///
/// Se usa en el chip del logo, en el CTA y en el recap de recogida. NO es el
/// marcador de posicion del mapa: ese es [PositionMarker] y conserva su imagen
/// y animacion originales.
class AgencyBolt extends StatelessWidget {
  /// Ancho del rayo. La altura se deriva del viewBox 24x26.
  final double size;
  final Color color;

  const AgencyBolt({
    super.key,
    this.size = 16,
    this.color = PickerPalette.amarillo,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size * 26 / 24,
      child: CustomPaint(
        painter: _BoltPainter(color),
      ),
    );
  }
}

class _BoltPainter extends CustomPainter {
  final Color color;

  const _BoltPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    // Path del SVG: M13.5 0 L2 14 h7.5 L8 26 l11.5 -15 H12 l1.5 -11 z
    final path = Path()
      ..moveTo(13.5, 0)
      ..lineTo(2, 14)
      ..lineTo(9.5, 14)
      ..lineTo(8, 26)
      ..lineTo(19.5, 11)
      ..lineTo(12, 11)
      ..close();

    canvas.save();
    canvas.scale(size.width / 24, size.height / 26);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BoltPainter oldDelegate) => oldDelegate.color != color;
}
