import 'package:flutter/material.dart';

import 'picker_palette.dart';

/// Fondo crema detras del mapa real.
///
/// El mapa de MapLibre se dibuja encima; el crema solo se ve en el primer frame
/// y en los bordes mientras el estilo carga, para que la pantalla no parpadee en
/// blanco. No tine el mapa ni cambia sus colores.
class MapBackground extends StatelessWidget {
  final Widget child;

  const MapBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [PickerPalette.crema, PickerPalette.cremaOscura],
        ),
      ),
      child: child,
    );
  }
}
