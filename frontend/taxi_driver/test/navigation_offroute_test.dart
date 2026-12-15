import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/models/geo_fix.dart';
import 'package:taxi_driver/services/navigation_mode_service.dart';

/// Servicio con ticker real. Ver `navigation_position_test.dart`.
///
/// [NavigationModeService.iniciar] es obligatorio en esta prueba: el callback
/// estático del [Ticker] solo llega a la instancia viva que registra ese método.
/// Sin él el reloj de pruebas avanza pero no se recalcula ningún frame.
Future<NavigationModeService> _servicio(WidgetTester tester) async {
  late NavigationModeService nav;
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: _HostTicker(
        onListo: (TickerProvider vsync) =>
            nav = NavigationModeService(vsync: vsync),
      ),
    ),
  );
  nav.iniciar();
  return nav;
}

class _HostTicker extends StatefulWidget {
  final void Function(TickerProvider vsync) onListo;

  const _HostTicker({required this.onListo});

  @override
  State<_HostTicker> createState() => _EstadoHostTicker();
}

class _EstadoHostTicker extends State<_HostTicker>
    with SingleTickerProviderStateMixin {
  @override
  void initState() {
    super.initState();
    widget.onListo(this);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

double _dLon(double metros, double lat) =>
    metros / (111320.0 * math.cos(lat * math.pi / 180.0));

/// Apaga el modo antes de soltar el [Ticker]: `dispose` no lo detiene y el
/// framework falla si el árbol se desmonta con un ticker todavía activo.
void _limpiar(NavigationModeService nav) {
  nav.apagar();
  nav.dispose();
}

double _distancia(LatLng a, LatLng b) {
  final dLat = (a.latitude - b.latitude) * 111320.0;
  final dLng = (a.longitude - b.longitude) *
      111320.0 *
      math.cos(a.latitude * math.pi / 180.0);
  return math.sqrt(dLat * dLat + dLng * dLng);
}

GeoFix _fix(
  LatLng pos,
  double velocidadKmh, {
  double accuracy = 5,
}) =>
    GeoFix(
      position: pos,
      speedMps: velocidadKmh / 3.6,
      accuracy: accuracy,
      provider: 'gps',
    );

/// Deja el coche fuera de ruta, avanzando al ESTE, con dos fixes separados 3 s.
///
/// La ruta va al NORTE, así que 120 m al este son un desvío claro: el Kalman,
/// con precisión de 5 m y `dt = 3 s`, deja la posición filtrada a ~72 m de la
/// polilínea, por encima del umbral de salida (30 m). El desplazamiento es de
/// 40 m/s, por debajo del tope de salto imposible (55 m/s).
Future<NavigationModeService> _fueraDeRuta(
  WidgetTester tester, {
  double velocidadKmh = 30,
}) async {
  const lat = 23.14;
  const lng = -82.36;
  const inicio = LatLng(lat, lng);

  NavigationModeService.relojPruebaMs = 1000;
  final nav = await _servicio(tester);
  nav.activar('in_progress', posicionConocida: inicio);
  nav.informarRuta([
    inicio,
    LatLng(lat + 0.003, lng),
  ]);
  nav.informarFix(_fix(inicio, velocidadKmh));

  NavigationModeService.relojPruebaMs = 4000;
  await tester.pump(const Duration(seconds: 1));
  nav.informarFix(_fix(
    LatLng(lat, lng + _dLon(120, lat)),
    velocidadKmh,
  ));
  await tester.pump(const Duration(milliseconds: 16));
  return nav;
}

void main() {
  tearDown(() => NavigationModeService.relojPruebaMs = null);

  /// Monta el escenario fuera de ruta, ejecuta [cuerpo] y limpia SIEMPRE.
  ///
  /// El apagado va en `finally` y no en `addTearDown`: si una aserción falla,
  /// el ticker seguiría activo y el framework reportaría un error de animación
  /// encima del fallo real, ocultándolo.
  Future<void> conServicio(
    WidgetTester tester,
    Future<void> Function(NavigationModeService nav) cuerpo, {
    double velocidadKmh = 30,
  }) async {
    final nav = await _fueraDeRuta(tester, velocidadKmh: velocidadKmh);
    try {
      await cuerpo(nav);
    } finally {
      _limpiar(nav);
    }
  }

  group('la posición publicada no se extrapola entre fixes', () {
    testWidgets('entre fixes la posición lógica no avanza', (tester) async {
      await conServicio(tester, (nav) async {
        expect(nav.enRuta, isFalse, reason: 'el coche se desvió al este');
        final antes = nav.posicion;
        final visualAntes = nav.posicionVisual;

        // Pasa un segundo sin fix nuevo. La posición publicada sigue siendo la
        // última medida; la que avanza por frame es la visual del filtro
        // cinemático.
        NavigationModeService.relojPruebaMs = 5000;
        await tester.pump(const Duration(milliseconds: 16));

        expect(_distancia(antes, nav.posicion), lessThan(0.01));
        expect(_distancia(visualAntes, nav.posicionVisual), greaterThan(0.0));
        // Un segundo sin GPS todavía no es señal débil (el umbral son 1,5 s).
        expect(nav.gpsDebil, isFalse);
      });
    });

    testWidgets('gpsDebil se enciende a los 1,5 s sin fix', (tester) async {
      await conServicio(tester, (nav) async {
        final antes = nav.posicion;
        NavigationModeService.relojPruebaMs = 5700; // 1,7 s desde el último fix
        await tester.pump(const Duration(milliseconds: 16));

        expect(nav.gpsDebil, isTrue);
        // El aviso no extrapola la posición publicada: sigue en el último fix.
        expect(_distancia(antes, nav.posicion), lessThan(0.01));
      }, velocidadKmh: 60);
    });

    testWidgets('mucho tiempo sin fix tampoco extrapola la posición publicada',
        (tester) async {
      await conServicio(tester, (nav) async {
        final antes = nav.posicion;
        NavigationModeService.relojPruebaMs = 7000;
        await tester.pump(const Duration(milliseconds: 16));

        expect(nav.gpsDebil, isTrue);
        expect(_distancia(antes, nav.posicion), lessThan(0.01));

        NavigationModeService.relojPruebaMs = 9000;
        await tester.pump(const Duration(milliseconds: 16));
        expect(_distancia(antes, nav.posicion), lessThan(0.01));
      }, velocidadKmh: 60);
    });

    testWidgets('un fix nuevo mueve el marcador y quita el aviso',
        (tester) async {
      await conServicio(tester, (nav) async {
        NavigationModeService.relojPruebaMs = 6000;
        await tester.pump(const Duration(milliseconds: 16));
        expect(nav.gpsDebil, isTrue);

        final real = nav.posicionFiltrada;
        final antes = nav.posicion;
        // El coche sigue al norte por la misma calle, 20 m más adelante: un fix
        // real y aceptable que sí debe mover el marcador con el GPS.
        final nuevo = LatLng(
          real.latitude + 20.0 / 111320.0,
          real.longitude,
        );
        NavigationModeService.relojPruebaMs = 7000;
        nav.informarFix(_fix(nuevo, 30));
        await tester.pump(const Duration(milliseconds: 16));

        expect(nav.gpsDebil, isFalse);
        // El GPS (filtrado) sí mueve el marcador; ya no se queda en la posición
        // estimada de antes.
        expect(_distancia(antes, nav.posicion), greaterThan(1.0));
      });
    });
  });
}
