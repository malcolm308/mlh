import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/models/geo_fix.dart';
import 'package:taxi_driver/services/heading_filter.dart';
import 'package:taxi_driver/services/navigation_mode_service.dart';

/// Monta el servicio con un [TickerProvider] real. Ver `navigation_position_test`.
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

/// Grados de longitud que son [metros] a esta latitud.
double _dLon(double metros, double lat) =>
    metros / (111320.0 * math.cos(lat * math.pi / 180.0));

/// Grados de latitud que son [metros].
double _dLat(double metros) => metros / 111320.0;

/// Fix sintético. El rumbo `bearing` se deja a null a proposito: si el motor
/// lo leyera, la prueba no demostraria que la fuente es el movimiento.
GeoFix _fix(LatLng pos, {double velocidadKmh = 30}) => GeoFix(
      position: pos,
      speedMps: velocidadKmh / 3.6,
      provider: 'gps',
    );

void main() {
  group('rumbo de navegacion (cascada ruta -> calle -> IMU -> GPS)', () {
    testWidgets('sin viaje no hay rumbo aunque se alimente el GPS',
        (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      nav.informarRuta(const [
        LatLng(lat, -82.36),
        LatLng(lat + 0.002, -82.36),
      ]);
      nav.informarFix(_fix(const LatLng(lat, -82.36)));
      nav.informarFix(_fix(LatLng(lat, -82.36 + _dLon(50, lat))));

      expect(nav.hayViajeActivo, isFalse);
      expect(nav.rumbo, isNull);
      expect(nav.rotacionActual, isNull);
      nav.dispose();
    });

    testWidgets('dos fixes al este orientan el mapa al este', (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      nav.activar('in_progress', posicionConocida: const LatLng(lat, -82.36));

      nav.informarFix(_fix(const LatLng(lat, -82.36)));
      nav.informarFix(_fix(LatLng(lat, -82.36 + _dLon(50, lat))));

      expect(nav.rumboGps, closeTo(90, 2));
      expect(nav.rumbo, closeTo(90, 2));
      expect(nav.rumboRetenido, closeTo(90, 2));
      nav.dispose();
    });

    testWidgets('dos fixes al norte orientan el mapa al norte', (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      nav.activar('in_progress', posicionConocida: const LatLng(lat, -82.36));

      nav.informarFix(_fix(const LatLng(lat, -82.36)));
      nav.informarFix(_fix(LatLng(lat + _dLat(50), -82.36)));

      expect(nav.rumboGps, closeTo(0, 2));
      expect(nav.rumbo, closeTo(0, 2));
      nav.dispose();
    });

    testWidgets('fuera de la ruta manda el movimiento del coche', (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      // Ruta recta al NORTE, pero el coche se mueve al ESTE a 50 m del trazado:
      // `enRuta` es falso y la cascada no puede usar la tangente; manda el GPS.
      nav.activar('in_progress', posicionConocida: const LatLng(lat, -82.36));
      nav.informarRuta([
        const LatLng(lat, -82.36),
        LatLng(lat + _dLat(300), -82.36),
      ]);

      nav.informarFix(_fix(const LatLng(lat, -82.36)));
      nav.informarFix(_fix(LatLng(lat, -82.36 + _dLon(50, lat))));

      expect(nav.rumbo, closeTo(90, 2),
          reason: 'la ruta apunta al norte, el coche va al este');
      nav.dispose();
    });

    testWidgets('parado se conserva el ultimo rumbo valido', (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      nav.activar('in_progress', posicionConocida: const LatLng(lat, -82.36));

      nav.informarFix(_fix(const LatLng(lat, -82.36)));
      nav.informarFix(_fix(LatLng(lat, -82.36 + _dLon(50, lat))));
      expect(nav.rumbo, closeTo(90, 2));

      // Fix al norte pero a 0 km/h: por debajo de 0,8 m/s el GPS no tiene
      // direccion fiable y la cascada conserva el ultimo rumbo valido.
      nav.informarFix(_fix(
        LatLng(lat + _dLat(50), -82.36 + _dLon(50, lat)),
        velocidadKmh: 0,
      ));

      expect(nav.rumbo, closeTo(90, 2));
      nav.dispose();
    });

    testWidgets('un giro de 90 grados se reparte en varias muestras, no salta',
        (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      const lng = -82.36;
      const metros = 8.0;
      const velocidad = 20.0;
      addTearDown(() => NavigationModeService.relojPruebaMs = null);

      nav.activar('in_progress', posicionConocida: const LatLng(lat, lng));

      NavigationModeService.relojPruebaMs = 1000;
      nav.informarFix(_fix(const LatLng(lat, lng), velocidadKmh: velocidad));

      // Tres fixes hacia el este, 8 m por segundo: el rumbo se estabiliza.
      for (var i = 1; i <= 3; i++) {
        NavigationModeService.relojPruebaMs = 1000 + i * 1000;
        nav.informarFix(
          _fix(
            LatLng(lat, lng + _dLon(metros * i, lat)),
            velocidadKmh: velocidad,
          ),
        );
      }
      expect(nav.rumbo, closeTo(90, 12));

      // La esquina: el coche pasa al norte. El primer fix tras el giro NO debe
      // saltar al norte: la ventana adaptativa mezcla la calle vieja y la nueva.
      NavigationModeService.relojPruebaMs = 5000;
      nav.informarFix(
        _fix(
          LatLng(lat + _dLat(metros), lng + _dLon(metros * 3, lat)),
          velocidadKmh: velocidad,
        ),
      );
      final primerGiro = nav.rumbo!;
      expect(primerGiro, lessThan(90),
          reason: 'no puede quedar clavado en el rumbo anterior');
      expect(primerGiro, greaterThan(0),
          reason: 'tampoco puede saltar al norte en la primera muestra');

      NavigationModeService.relojPruebaMs = 6000;
      nav.informarFix(
        _fix(
          LatLng(lat + _dLat(metros * 2), lng + _dLon(metros * 3, lat)),
          velocidadKmh: velocidad,
        ),
      );
      expect(nav.rumbo!, lessThan(primerGiro));

      NavigationModeService.relojPruebaMs = 7000;
      nav.informarFix(
        _fix(
          LatLng(lat + _dLat(metros * 4), lng + _dLon(metros * 3, lat)),
          velocidadKmh: velocidad,
        ),
      );
      expect(nav.rumbo!, closeTo(0, 15));
      nav.dispose();
    });

    testWidgets('la camara no gira 90 grados en un frame', (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      const lng = -82.36;
      const inicio = LatLng(lat, lng);

      nav.activar('in_progress', posicionConocida: inicio);
      nav.informarFix(_fix(inicio));
      nav.avanzarFrame(Duration.zero);
      expect(nav.rotacionActual, closeTo(0, 5));

      // Segundo fix 50 m al este: el objetivo del rumbo pasa a 90 grados de un
      // fix al siguiente, justo el escalon que antes se veia como salto.
      nav.informarFix(_fix(LatLng(lat, lng + _dLon(50, lat))));
      expect(nav.rumbo, closeTo(90, 5));

      // Dos frames de 16 ms: a 110 grados/s el giro aplicado es ~3,5 grados.
      nav.avanzarFrame(const Duration(milliseconds: 16));
      nav.avanzarFrame(const Duration(milliseconds: 32));
      final falta = deltaCorto(nav.rotacionActual!, nav.rumbo!).abs();
      expect(falta, greaterThan(10),
          reason: 'un escalon de 90 grados no puede completarse en 2 frames');

      // Pero converge: el limitador frena el giro, no lo bloquea.
      for (var i = 1; i <= 90; i++) {
        nav.avanzarFrame(Duration(milliseconds: 32 + i * 16));
      }
      expect(nav.rotacionActual, closeTo(nav.rumbo!, 2));
      nav.dispose();
    });

    testWidgets('rumboInicial siembra el filtro al aceptar el viaje',
        (tester) async {
      final nav = await _servicio(tester);
      nav.activar('accepted', rumboInicial: 270);

      expect(nav.rumbo, closeTo(270, 1));
      expect(nav.rumboGps, closeTo(270, 1));
      nav.dispose();
    });

    testWidgets('apagar el viaje quita el rumbo del mapa', (tester) async {
      final nav = await _servicio(tester);
      const lat = 23.14;
      nav.activar('in_progress', posicionConocida: const LatLng(lat, -82.36));
      nav.informarFix(_fix(const LatLng(lat, -82.36)));
      nav.informarFix(_fix(LatLng(lat, -82.36 + _dLon(50, lat))));
      expect(nav.rumbo, closeTo(90, 2));

      nav.apagar();

      expect(nav.hayViajeActivo, isFalse);
      expect(nav.rumbo, isNull);
      nav.dispose();
    });
  });
}
