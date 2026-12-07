import 'package:flutter/material.dart';

import 'agency_bolt.dart';
import 'picker_palette.dart';

/// Hoja inferior blanca y compacta de las fases de recogida y destino.
///
/// En la fase de destino se le pasa [recapAddress] para mostrar la recogida ya
/// confirmada con su boton "Editar".
class ConfirmSheet extends StatelessWidget {
  final String title;
  final String? address;

  /// Texto cuando aun no hay direccion resuelta.
  final String emptyLabel;

  /// La geocodificacion inversa del centro esta en vuelo.
  final bool loading;

  final String ctaLabel;
  final VoidCallback? onConfirm;

  /// El CTA esta trabajando (trazando ruta o cotizando).
  final bool ctaLoading;

  /// Recogida confirmada que se muestra en la fase de destino.
  final String? recapAddress;
  final VoidCallback? onEdit;

  /// Alto de la barra de gestos del sistema. Se suma al margen inferior para
  /// que el CTA nunca quede debajo del area de navegacion.
  final double bottomInset;

  const ConfirmSheet({
    super.key,
    required this.title,
    required this.address,
    required this.emptyLabel,
    required this.ctaLabel,
    this.loading = false,
    this.onConfirm,
    this.ctaLoading = false,
    this.recapAddress,
    this.onEdit,
    this.bottomInset = 0,
  });

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, 32 * (1 - t)),
            child: child,
          ),
        );
      },
      child: DecoratedBox(
        decoration: const BoxDecoration(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          boxShadow: [
            BoxShadow(
              color: Color(0x1F000000),
              blurRadius: 28,
              offset: Offset(0, -8),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          child: ColoredBox(
            color: PickerPalette.blanco,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: const Color(0xFFD2D6DB),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(18, 10, 18, 24 + bottomInset),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: PickerPalette.secundario,
                          letterSpacing: 0.5,
                        ),
                      ),
                      const SizedBox(height: 5),
                      _CambioDireccion(
                        loading: loading,
                        texto: (address ?? '').trim(),
                        vacio: emptyLabel,
                      ),
                      if ((recapAddress ?? '').trim().isNotEmpty &&
                          onEdit != null) ...[
                        const SizedBox(height: 12),
                        _RecapRecogida(
                          direccion: recapAddress!.trim(),
                          onEdit: onEdit!,
                        ),
                      ],
                      const SizedBox(height: 16),
                      _Cta(
                        label: ctaLabel,
                        loading: ctaLoading,
                        onPressed: onConfirm,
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

/// Direccion del centro del mapa con crossfade corto al cambiar.
class _CambioDireccion extends StatelessWidget {
  final bool loading;
  final String texto;
  final String vacio;

  const _CambioDireccion({
    required this.loading,
    required this.texto,
    required this.vacio,
  });

  @override
  Widget build(BuildContext context) {
    final mostrado = loading
        ? 'Buscando dirección...'
        : (texto.isNotEmpty ? texto : vacio);

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 120),
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.centerLeft,
        children: [
          ...previousChildren,
          ?currentChild,
        ],
      ),
      child: Row(
        key: ValueKey<String>(mostrado),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (loading) ...[
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: PickerPalette.negro,
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(
              mostrado,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: loading ? PickerPalette.secundario : PickerPalette.texto,
                height: 1.3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Recap de la recogida confirmada con el boton "Editar".
class _RecapRecogida extends StatelessWidget {
  final String direccion;
  final VoidCallback onEdit;

  const _RecapRecogida({required this.direccion, required this.onEdit});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      label: 'Recogida confirmada: $direccion, botón Editar',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: PickerPalette.chipFondo,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            const AgencyBolt(size: 12),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'RECOGIDA CONFIRMADA',
                    style: TextStyle(
                      fontSize: 8,
                      fontWeight: FontWeight.w600,
                      color: PickerPalette.secundario,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    direccion,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: PickerPalette.texto,
                      height: 1.25,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Semantics(
              button: true,
              label: 'Editar recogida',
              child: Material(
                color: PickerPalette.negro,
                borderRadius: BorderRadius.circular(9),
                child: InkWell(
                  borderRadius: BorderRadius.circular(9),
                  onTap: onEdit,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Text(
                      'Editar',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: PickerPalette.amarillo,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// CTA negro con rayo amarillo, sombra y estado de carga.
class _Cta extends StatelessWidget {
  final String label;
  final bool loading;
  final VoidCallback? onPressed;

  const _Cta({
    required this.label,
    required this.loading,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final activo = onPressed != null && !loading;

    return Semantics(
      button: true,
      enabled: activo,
      label: loading ? '$label, en curso' : label,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        decoration: BoxDecoration(
          color: activo
              ? PickerPalette.negro
              : PickerPalette.negro.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(16),
          boxShadow: const [
            BoxShadow(
              color: Color(0x40000000),
              blurRadius: 20,
              offset: Offset(0, 8),
            ),
          ],
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: activo ? onPressed : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 15),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (loading)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: PickerPalette.amarillo,
                      ),
                    )
                  else
                    const AgencyBolt(size: 16),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: PickerPalette.amarillo,
                      ),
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
