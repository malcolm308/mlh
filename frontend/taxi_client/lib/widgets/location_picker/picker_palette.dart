import 'package:flutter/material.dart';

/// Paleta de las pantallas de recogida y destino del pasajero.
///
/// Vive aparte del tema global a proposito: estos dos layouts usan el diseno
/// oscuro/amarillo del mapa (tarjetas flotantes, dropdown translucido y hoja
/// blanca compacta) y no deben arrastrar los colores del resto de la app.
abstract final class PickerPalette {
  /// Amarillo de marca (rayo, textos del dropdown y CTA).
  static const Color amarillo = Color(0xFFFFD600);

  /// Negro de los chips del logo y de los botones principales.
  static const Color negro = Color(0xFF1A1A1A);

  /// Borde amarillo suave del buscador y de las filas del dropdown.
  static const Color bordeAmarillo = Color(0xFFFFE082);

  /// Fondo crema del mapa mientras carga.
  static const Color crema = Color(0xFFFFFBEA);

  /// Segundo tono del degradado crema.
  static const Color cremaOscura = Color(0xFFFFF7D6);

  /// Blanco de las tarjetas y de la hoja inferior.
  static const Color blanco = Colors.white;

  /// Fondo secundario del recap de recogida.
  static const Color chipFondo = Color(0xFFF7F8FA);

  /// Texto primario.
  static const Color texto = Color(0xFF1A1A1A);

  /// Texto secundario.
  static const Color secundario = Color(0xFF999999);

  /// Crosshair del FAB de localizacion.
  static const Color crosshair = Color(0xFFB8860B);

  /// Rojo del punto de notificaciones.
  static const Color puntoRojo = Color(0xFFE53935);
}
