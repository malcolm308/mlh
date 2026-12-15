import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/models/geo_fix.dart';
import 'package:taxi_driver/services/calle_cercana_service.dart';
import 'package:taxi_driver/services/location_service.dart';
import 'package:taxi_driver/services/navigation_mode_service.dart';

/// El marcador del chofer no debe congelarse entre fixes ni dar saltos cuando
/// llega el GPS o una respuesta nueva de `/geo/calle-cercana`.
///
/// El punto que se publica al backend es la posición real; aquí solo se mira la
/// posición DIBUJADA, que debe avanzar por frame con el filtro cinemático.
void main() {
  const inicio = LatLng(23.1400, -82.3550);
  const masAdelante = LatLng(23.14009, -82.3550); // ~10 m al norte
  const dLonMetro = 1 / 102400.0; // longitud de 1 m a esta latitud
  const dLatMetro = 1 / 111320.0;

  AnclajeCalle anclaje(LatLng punto) => AnclajeCalle(
        punto: punto,
        geom: [
          LatLng(punto.latitude, -82.3600),
          LatLng(punto.latitude, -82.3500),
        ],
        distanciaMetros: 9.0,
        nombre: 'Calle 23',
      );

  Future<NavigationModeService> servicio(WidgetTester tester) async {
    late NavigationModeService nav;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: _HostTicker(
          onListo: (vsync) => nav = NavigationModeService(vsync: vsync),
        ),
      ),
    );
    // Sin `iniciar()` el ticker estático no conoce la instancia y no hay frames
    // del filtro cinemático.
    nav.iniciar();
    return nav;
  }

  /// Pinta [cantidad] frames de 16 ms y devuelve el mayor paso entre frames
  /// consecutivos, para comprobar que no hay teletransporte.
  Future<double> frames(
    WidgetTester tester,
    NavigationModeService nav, [
    int cantidad = 60,
  ]) async {
    var anterior = nav.posicionVisual;
    var mayor = 0.0;
    for (var i = 0; i < cantidad; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final actual = nav.posicionVisual;
      final paso = LocationService.distanceBetween(anterior, actual);
      if (paso > mayor) mayor = paso;
      anterior = actual;
    }
    return mayor;
  }

  setUp(() {
    NavigationModeService.pedirAnclajeAutomatico = false;
    NavigationModeService.relojPruebaMs = 1000;
  });
  tearDown(() {
    NavigationModeService.pedirAnclajeAutomatico = true;
    NavigationModeService.relojPruebaMs = null;
  });

  group('marcador cinemático', () {
    testWidgets('un fix nuevo no teletransporta y el marcador sigue avanzando',
        (tester) async {
      final nav = await servicio(tester);

      nav.informarFix(const GeoFix(
        position: inicio,
        accuracy: 5,
        speedMps: 0,
      ));
      await frames(tester, nav);
      expect(
        LocationService.distanceBetween(inicio, nav.posicionVisual),
        lessThan(0.05),
        reason: 'parado no hay avance inventado',
      );

      // Fix nuevo 10 m al norte, 1 s después.
      NavigationModeService.relojPruebaMs = 2000;
      nav.informarFix(const GeoFix(
        position: masAdelante,
        accuracy: 5,
        speedMps: 5,
      ));
      await tester.pump(const Duration(milliseconds: 16));
      final primerFrame =
          LocationService.distanceBetween(inicio, nav.posicionVisual);
      expect(primerFrame, lessThan(2.0),
          reason: '10 m de GPS no pueden llegar en un frame');

      // Entre fixes sigue avanzando: no se congela esperando el siguiente GPS.
      final antes = nav.posicionVisual;
      await frames(tester, nav, 50);
      expect(
        LocationService.distanceBetween(antes, nav.posicionVisual),
        greaterThan(1.5),
        reason: 'el marcador avanza por frame, no a saltos de 1 Hz',
      );

      nav.apagar();
      nav.dispose();
    });

    testWidgets('cambiar el anclaje de la calle no teletransporta',
        (tester) async {
      final nav = await servicio(tester);
      nav.informarFix(const GeoFix(
        position: inicio,
        accuracy: 5,
        speedMps: 0,
      ));
      nav.informarAnclajeCalle(anclaje(inicio));
      await frames(tester, nav);

      final antes = nav.posicionVisual;
      // La respuesta nueva coloca la calle 12 m más al norte.
      final nuevaCalle = LatLng(
        inicio.latitude + 12 * dLatMetro,
        inicio.longitude,
      );
      nav.informarAnclajeCalle(anclaje(nuevaCalle));

      // El offset lateral se corrige con el filtro lento: ningún frame salta.
      final mayorPaso = await frames(tester, nav);
      expect(
        LocationService.distanceBetween(antes, nav.posicionVisual),
        lessThan(8.0),
      );
      expect(mayorPaso, lessThan(0.5),
          reason: 'el cambio de anclaje no puede ser un salto');

      // Converge hacia la calle nueva, limitado por el offset lateral máximo.
      expect(
        LocationService.distanceBetween(
          nav.posicionVisual,
          nav.posicionAnclada,
        ),
        lessThan(6.5),
      );

      nav.apagar();
      nav.dispose();
    });

    testWidgets('el filtro no cambia la posición que se publica',
        (tester) async {
      final nav = await servicio(tester);
      nav.informarFix(const GeoFix(
        position: inicio,
        accuracy: 5,
        speedMps: 0,
      ));
      await frames(tester, nav);

      NavigationModeService.relojPruebaMs = 2000;
      nav.informarFix(const GeoFix(
        position: masAdelante,
        accuracy: 5,
        speedMps: 5,
      ));
      await tester.pump(const Duration(milliseconds: 16));

      // El backend sigue recibiendo la posición real aunque el marcador vaya
      // por detrás durante la reconciliación.
      expect(nav.posicionReal, masAdelante);
      expect(
        LocationService.distanceBetween(nav.posicionVisual, masAdelante),
        greaterThan(0.0),
      );

      nav.apagar();
      nav.dispose();
    });
  });

  group('con viaje y ruta', () {
    testWidgets('entre fixes avanza por la ruta aunque el GPS no llegue',
        (tester) async {
      final nav = await servicio(tester);
      const ruta = <LatLng>[
        LatLng(23.1400, -82.3600),
        LatLng(23.1400, -82.3500),
      ];
      const coche = LatLng(23.1400, -82.3560);
      nav.activar('in_progress', posicionConocida: coche);
      nav.informarRuta(ruta);
      nav.informarFix(const GeoFix(
        position: coche,
        accuracy: 5,
        speedMps: 10, // 36 km/h
      ));

      await frames(tester, nav, 10);
      final antes = nav.posicionVisual;
      final posicionLogica = nav.posicion;

      // ~0,9 s sin fix nuevo.
      final pasos = <double>[];
      var previo = antes;
      for (var i = 0; i < 55; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        pasos.add(LocationService.distanceBetween(previo, nav.posicionVisual));
        previo = nav.posicionVisual;
      }

      final recorrido = LocationService.distanceBetween(antes, nav.posicionVisual);
      expect(recorrido, closeTo(9.0, 2.5),
          reason: '10 m/s durante ~0,9 s siguiendo la ruta');
      expect(pasos.every((p) => p < 0.35), isTrue,
          reason: 'nada de saltos entre fixes');
      // La posición lógica (la que se publica y usan los tests de desvío) sigue
      // clavada en el último fix; la que avanza es solo la visual.
      expect(nav.posicion, posicionLogica);
      expect(
        LocationService.distanceBetween(nav.posicion, nav.posicionVisual),
        greaterThan(4.0),
      );

      nav.apagar();
      nav.dispose();
    });

    testWidgets('en la esquina el marcador no se detiene ni salta',
        (tester) async {
      const ruta = <LatLng>[
        LatLng(23.1400, -82.3600),
        LatLng(23.1400, -82.3550),
        LatLng(23.14045, -82.3550),
      ];
      NavigationModeService.relojPruebaMs = 1000;
      final nav = await servicio(tester);
      // Arranca 16 m al oeste del vértice y avanza 8 m/s hacia el este.
      var lon = -82.3550 - 16 * dLonMetro;
      final arranque = LatLng(23.1400, lon);
      nav.activar('in_progress', posicionConocida: arranque);
      nav.informarRuta(ruta);
      nav.informarFix(GeoFix(
        position: arranque,
        accuracy: 4,
        speedMps: 8,
      ));
      // Primer frame de cebado del ticker (dt = 0): no cuenta como parada.
      await tester.pump(const Duration(milliseconds: 16));

      final pasos = <double>[];
      var anterior = nav.posicionVisual;
      var ms = 1000;
      // Cinco fixes de 1 s: -8 y 0 m (eje este-oeste), +8, +16 y +24 m
      // (eje norte-sur después del vértice).
      for (var i = 0; i < 5; i++) {
        ms += 1000;
        NavigationModeService.relojPruebaMs = ms;
        final LatLng posicion;
        if (i < 2) {
          lon += 8 * dLonMetro;
          posicion = LatLng(23.1400, lon);
        } else {
          posicion = LatLng(23.1400 + (i - 1) * 8 * dLatMetro, lon);
        }
        nav.informarFix(GeoFix(
          position: posicion,
          accuracy: 4,
          speedMps: 8,
        ));
        for (var f = 0; f < 60; f++) {
          await tester.pump(const Duration(milliseconds: 16));
          pasos.add(
            LocationService.distanceBetween(anterior, nav.posicionVisual),
          );
          anterior = nav.posicionVisual;
        }
      }

      final maxPaso = pasos.reduce((a, b) => a > b ? a : b);
      final minPaso = pasos.reduce((a, b) => a < b ? a : b);
      expect(minPaso, greaterThan(0.02),
          reason: 'la flecha no debe pararse al cambiar de calle');
      expect(maxPaso, lessThan(0.6),
          reason: 'el cambio de calle no puede superar la velocidad visual');
      expect(nav.enRuta, isTrue);
      expect(nav.posicionVisual.latitude, greaterThan(23.1401),
          reason: 'ya circula por la calle nueva');
      expect(nav.posicionVisual.longitude, closeTo(-82.3550, 5e-5));

      nav.apagar();
      nav.dispose();
    });
  });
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
