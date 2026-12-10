import 'package:flutter/material.dart';

/// Texto de direccion en una sola linea que se puede deslizar en horizontal.
///
/// Las tarjetas del chofer tienen poco ancho y una direccion completa (calle,
/// entre calles, barrio y provincia) no cabe: antes se recortaba con puntos
/// suspensivos. Con este widget el chofer desliza el dedo sobre la linea y lee
/// la direccion entera sin cambiar la altura de la tarjeta.
class ScrollableAddress extends StatelessWidget {
  const ScrollableAddress(
    this.text, {
    super.key,
    this.style,
    this.textAlign = TextAlign.start,
    this.semanticsLabel,
  });

  final String text;
  final TextStyle? style;
  final TextAlign textAlign;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticsLabel ?? text,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        physics: const ClampingScrollPhysics(),
        child: Text(
          text,
          maxLines: 1,
          softWrap: false,
          textAlign: textAlign,
          style: style,
        ),
      ),
    );
  }
}
