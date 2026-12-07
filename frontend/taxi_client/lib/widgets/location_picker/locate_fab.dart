import 'package:flutter/material.dart';

import 'picker_palette.dart';

/// Boton flotante de localizacion (44x44, blanco, radius 14).
class LocateFab extends StatelessWidget {
  final VoidCallback? onTap;

  const LocateFab({super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Centrar el mapa en mi ubicación',
      child: Material(
        color: PickerPalette.blanco,
        borderRadius: BorderRadius.circular(14),
        elevation: 6,
        shadowColor: const Color(0x40000000),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: const SizedBox(
            width: 44,
            height: 44,
            child: Icon(
              Icons.my_location_rounded,
              size: 21,
              color: PickerPalette.crosshair,
            ),
          ),
        ),
      ),
    );
  }
}
