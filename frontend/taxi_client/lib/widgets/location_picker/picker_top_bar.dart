import 'package:flutter/material.dart';

import 'logo_chip.dart';
import 'picker_palette.dart';
import 'picker_search_bar.dart';

/// Fila superior flotante: logo, buscador y campana.
///
/// Se coloca desde la pantalla con un `Positioned`; este widget solo mide la
/// fila (42 px de alto) y reparte el ancho con `Expanded`. El buscador se
/// envuelve en un [CompositedTransformTarget] con [searchLink] para que el
/// desplegable flotante quede anclado exactamente a su borde inferior.
class PickerTopBar extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClear;
  final bool searching;
  final VoidCallback? onLogo;
  final VoidCallback? onBell;
  final bool hasUnreadNotifications;
  final LayerLink? searchLink;

  /// Numero de pixeles que ocupa el buscador, para dimensionar el desplegable.
  final ValueChanged<double>? onSearchWidth;

  const PickerTopBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    this.onChanged,
    this.onSubmitted,
    this.onClear,
    this.searching = false,
    this.onLogo,
    this.onBell,
    this.hasUnreadNotifications = false,
    this.searchLink,
    this.onSearchWidth,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        LogoChip(onTap: onLogo),
        const SizedBox(width: 8),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              onSearchWidth?.call(constraints.maxWidth);
              final search = PickerSearchBar(
                controller: controller,
                focusNode: focusNode,
                placeholder: placeholder,
                onChanged: onChanged,
                onSubmitted: onSubmitted,
                onClear: onClear,
                searching: searching,
              );
              if (searchLink == null) return search;
              return CompositedTransformTarget(
                link: searchLink!,
                child: search,
              );
            },
          ),
        ),
        const SizedBox(width: 8),
        _BellButton(onTap: onBell, hasUnread: hasUnreadNotifications),
      ],
    );
  }
}

/// Campana blanca de 42x42 con punto rojo de notificaciones.
class _BellButton extends StatelessWidget {
  final VoidCallback? onTap;
  final bool hasUnread;

  const _BellButton({this.onTap, this.hasUnread = false});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Notificaciones',
      child: Material(
        color: PickerPalette.blanco,
        borderRadius: BorderRadius.circular(13),
        child: InkWell(
          borderRadius: BorderRadius.circular(13),
          onTap: onTap,
          child: SizedBox(
            width: 42,
            height: 42,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                const Center(
                  child: Icon(
                    Icons.notifications_none_rounded,
                    size: 21,
                    color: PickerPalette.negro,
                  ),
                ),
                if (hasUnread)
                  const Positioned(
                    top: 11,
                    right: 12,
                    child: _NotificationDot(),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NotificationDot extends StatelessWidget {
  const _NotificationDot();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 7,
      height: 7,
      decoration: const BoxDecoration(
        color: PickerPalette.puntoRojo,
        shape: BoxShape.circle,
      ),
    );
  }
}
