import 'package:flutter/material.dart';

import 'picker_palette.dart';

/// Caja de busqueda blanca con borde amarillo del top bar.
///
/// Solo pinta el input y sus iconos: el estado de las sugerencias vive en la
/// pantalla, que es la que conoce el geocodificador y el mapa.
class PickerSearchBar extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClear;
  final bool searching;

  const PickerSearchBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    this.onChanged,
    this.onSubmitted,
    this.onClear,
    this.searching = false,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      textField: true,
      label: placeholder,
      child: Container(
        height: 42,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: PickerPalette.blanco,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: PickerPalette.bordeAmarillo, width: 1),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.search_rounded,
              size: 16,
              color: PickerPalette.negro,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Center(
                child: TextField(
                  controller: controller,
                  focusNode: focusNode,
                  onChanged: onChanged,
                  onSubmitted: onSubmitted,
                  onTapOutside: (_) => focusNode.unfocus(),
                  textInputAction: TextInputAction.search,
                  textAlignVertical: TextAlignVertical.center,
                  style: const TextStyle(
                    fontSize: 13,
                    color: PickerPalette.texto,
                    fontWeight: FontWeight.w500,
                  ),
                  decoration: InputDecoration.collapsed(
                    hintText: placeholder,
                    hintStyle: const TextStyle(
                      fontSize: 13,
                      color: PickerPalette.secundario,
                      fontWeight: FontWeight.w400,
                    ),
                    border: InputBorder.none,
                  ),
                ),
              ),
            ),
            if (searching)
              const Padding(
                padding: EdgeInsets.only(left: 6),
                child: SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: PickerPalette.negro,
                  ),
                ),
              )
            else
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: controller,
                builder: (context, value, _) {
                  if (value.text.isEmpty) return const SizedBox.shrink();
                  return Semantics(
                    button: true,
                    label: 'Borrar búsqueda',
                    child: Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Material(
                        color: PickerPalette.negro,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: onClear,
                          child: const SizedBox(
                            width: 20,
                            height: 20,
                            child: Icon(
                              Icons.close_rounded,
                              size: 14,
                              color: PickerPalette.amarillo,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
