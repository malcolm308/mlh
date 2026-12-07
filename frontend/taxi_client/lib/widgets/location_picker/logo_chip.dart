import 'package:flutter/material.dart';

import 'agency_bolt.dart';
import 'picker_palette.dart';

/// Chip negro con el rayo amarillo de la agencia (top bar).
///
/// Sustituye al boton de menu de la fase de seleccion: al tocarlo abre el menu
/// lateral de siempre, asi que conserva el acceso a perfil, historial, etc.
class LogoChip extends StatelessWidget {
  final VoidCallback? onTap;

  const LogoChip({super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: onTap != null,
      label: 'Menú de RapiTaxi',
      child: Material(
        color: PickerPalette.negro,
        borderRadius: BorderRadius.circular(13),
        child: InkWell(
          borderRadius: BorderRadius.circular(13),
          onTap: onTap,
          child: const SizedBox(
            width: 42,
            height: 42,
            child: Center(
              child: AgencyBolt(size: 18),
            ),
          ),
        ),
      ),
    );
  }
}
