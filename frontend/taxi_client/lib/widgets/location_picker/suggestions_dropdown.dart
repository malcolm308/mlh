import 'dart:ui';

import 'package:flutter/material.dart';

import '../../services/geocode_service.dart';
import 'agency_bolt.dart';
import 'picker_palette.dart';

/// Desplegable translucido de sugerencias de direccion.
///
/// La primera fila es siempre "Usar mi ubicacion actual"; debajo van las
/// coincidencias del buscador con el rayo y la linea de recorrido amarillos.
class SuggestionsDropdown extends StatelessWidget {
  final List<GeoPlace> suggestions;
  final VoidCallback onUseMyLocation;
  final ValueChanged<GeoPlace> onSelect;

  /// Texto de estado bajo la primera fila ("Buscando...", error, ayuda).
  final String? status;

  const SuggestionsDropdown({
    super.key,
    required this.suggestions,
    required this.onUseMyLocation,
    required this.onSelect,
    this.status,
  });

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, -8 * (1 - t)),
            child: child,
          ),
        );
      },
      child: Semantics(
        container: true,
        label: 'Sugerencias de direcciones',
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0x521A1A1A),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: const Color(0x2EFFD600),
                  width: 1,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _UseMyLocationRow(onTap: onUseMyLocation),
                  Container(
                    height: 1,
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    color: const Color(0x2EFFD600),
                  ),
                  if (status != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                      child: Text(
                        status!,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Colors.white70,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  if (suggestions.isNotEmpty)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 260),
                      child: ListView.builder(
                        shrinkWrap: true,
                        padding: EdgeInsets.zero,
                        itemCount: suggestions.length,
                        itemBuilder: (context, i) {
                          final place = suggestions[i];
                          return _SuggestionRow(
                            place: place,
                            onTap: () => onSelect(place),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UseMyLocationRow extends StatelessWidget {
  final VoidCallback onTap;

  const _UseMyLocationRow({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Usar mi ubicación actual',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
            child: Row(
              children: [
                Container(
                  width: 24,
                  height: 24,
                  decoration: const BoxDecoration(
                    color: PickerPalette.amarillo,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.my_location_rounded,
                    size: 13,
                    color: PickerPalette.negro,
                  ),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Usar mi ubicación actual',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: PickerPalette.amarillo,
                        ),
                      ),
                      Text(
                        'Detectar automáticamente',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SuggestionRow extends StatelessWidget {
  final GeoPlace place;
  final VoidCallback onTap;

  const _SuggestionRow({required this.place, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final principal = (place.shortLabel ?? place.displayName).trim();
    final zona = (place.displayName).trim();
    final mostrarZona = zona.isNotEmpty && zona != principal;

    return Semantics(
      button: true,
      label: '$principal, $zona',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          highlightColor: Colors.white10,
          splashColor: Colors.white12,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                const _RouteGlyph(),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        principal,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                      if (mostrarZona)
                        Text(
                          zona,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.white70,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Rayo + linea vertical con punto, el icono de recorrido del dropdown.
class _RouteGlyph extends StatelessWidget {
  const _RouteGlyph();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 16,
      height: 38,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const AgencyBolt(
            size: 13,
            color: Color(0xD9FFD600),
          ),
          const SizedBox(height: 2),
          Container(
            width: 2,
            height: 12,
            color: const Color(0x99FFD600),
          ),
          Container(
            width: 6,
            height: 6,
            decoration: const BoxDecoration(
              color: Color(0x99FFD600),
              shape: BoxShape.circle,
            ),
          ),
        ],
      ),
    );
  }
}
