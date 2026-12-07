import 'package:flutter/material.dart';

/// Marcador de posicion del centro del mapa (el rayo amarillo de la agencia).
///
/// **NO MODIFICAR**: es el componente que ya existia en la app, con su mismo
/// PNG, tamano, sombra y animacion. Se mantiene centrado en pantalla mientras
/// el usuario arrastra el mapa y solo hace un pulso cuando la camara se detiene.
///
///  * **Flotar**: sube y baja +/-5 px en bucle (1 s por tramo) para que el rayo
///    respire sobre el mapa en vez de quedarse clavado.
///  * **Pulso**: al soltar el mapa (`onCameraIdle`) escala 1.0 -> 1.2 -> 1.0 en
///    medio segundo, como confirmacion de que la vista se detuvo.
///
/// La escala se ancla en `bottomCenter` para que la punta siga marcando el
/// centro exacto del mapa mientras el rayo crece.
class PositionMarker extends StatefulWidget {
  const PositionMarker({super.key});

  @override
  State<PositionMarker> createState() => PositionMarkerState();
}

class PositionMarkerState extends State<PositionMarker>
    with SingleTickerProviderStateMixin {
  static const double _tamano = 32.5;
  static const double _anclaje = -16.25; // mitad del tamaño: punta al centro

  late final AnimationController _flotar;
  late final AnimationController _pulso;
  late final Animation<double> _escala;

  @override
  void initState() {
    super.initState();
    _flotar = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    )..repeat(reverse: true);
    _pulso = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    _escala = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween(begin: 1.0, end: 1.2)
            .chain(CurveTween(curve: Curves.easeOut)),
        weight: 50,
      ),
      TweenSequenceItem(
        tween: Tween(begin: 1.2, end: 1.0)
            .chain(CurveTween(curve: Curves.easeIn)),
        weight: 50,
      ),
    ]).animate(_pulso);
  }

  /// Rebote de confirmacion al detenerse la camara.
  void pulso() {
    if (mounted) _pulso.forward(from: 0);
  }

  @override
  void dispose() {
    _flotar.dispose();
    _pulso.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Align(
        alignment: Alignment.center,
        child: AnimatedBuilder(
          animation: Listenable.merge([_flotar, _pulso]),
          builder: (context, child) {
            return Transform.translate(
              // -5 a +5 px alrededor del anclaje original.
              offset: Offset(0, _anclaje + (_flotar.value * 10 - 5)),
              child: Transform.scale(
                scale: _escala.value,
                alignment: Alignment.bottomCenter,
                child: child,
              ),
            );
          },
          child: Image.asset(
            'assets/icons/rayo_3d.png',
            width: _tamano,
            height: _tamano,
            cacheWidth: 150,
          ),
        ),
      ),
    );
  }
}
