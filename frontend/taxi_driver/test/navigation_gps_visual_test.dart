import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/models/geo_fix.dart';
import 'package:taxi_driver/services/location_service.dart';
import 'package:taxi_driver/services/navigation_mode_service.dart';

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

double _dLon(double metros, double lat) =>
    metros / (111320.0 * math.cos(lat * math.pi / 180.0));

GeoFix _fix(LatLng pos, {double velocidadMps = 10}) => GeoFix(
      position: pos,
      speedMps: velocidadMps,
      provider: 'gps',
    );

void main() {
  setUp(() {
    NavigationModeService.correccionesPrueba = true;
    NavigationModeService.pedirAnclajeAutomatico = false;
  });

  tearDown(() {
    NavigationModeService.correccionesPrueba = false;
    NavigationModeService.pedirAnclajeAutomatico = true;
    NavigationModeService.relojPruebaMs = null;
  });

  testWidgets(
      'modo prueba: el marcador sigue el GPS filtrado, no la ruta, y no se adelanta',
      (tester) async {
    final nav = await _servicio(tester);
    const lat = 23.14;
    const lng = -82.36;
    NavigationModeService.relojPruebaMs = 1000;

    nav.activar('in_progress', posicionConocida: const LatLng(lat, lng));
    // Ruta recta al NORTE, pero el coche se mueve al ESTE: si el marcador
    // siguiera el encaje de la ruta se quedaria pegado a la linea vertical.
    nav.informarRuta([
      const LatLng(lat, lng),
      LatLng(lat + 300 / 111320.0, lng),
    ]);
    nav.informarFix(_fix(const LatLng(lat, lng)));
    expect(
      LocationService.distanceBetween(
          nav.posicionVisual, nav.posicionFiltrada),
      lessThan(0.05),
    );

    NavigationModeService.relojPruebaMs = 2000;
    final este = LatLng(lat, lng + _dLon(30, lat));
    nav.informarFix(_fix(este));
    final objetivo = nav.posicionFiltrada;
    expect(objetivo.longitude, greaterThan(lng + _dLon(5, lat)));

    for (var i = 1; i <= 30; i++) {
      nav.avanzarFrame(Duration(milliseconds: 50 * i));
    }
    expect(
      LocationService.distanceBetween(nav.posicionVisual, objetivo),
      lessThan(0.1),
    );
    // No se pego a la ruta norte: la latitud sigue en la del GPS real.
    expect(nav.posicionVisual.latitude, lessThan(lat + 0.0002));

    // Sin nuevos fixes el marcador queda quieto: nunca extrapola hacia
    // adelante ni se mueve mientras el coche esta parado.
    final quieto = nav.posicionVisual;
    for (var i = 1; i <= 30; i++) {
      nav.avanzarFrame(Duration(milliseconds: 2000 + 50 * i));
    }
    expect(
      LocationService.distanceBetween(nav.posicionVisual, quieto),
      lessThan(1e-9),
    );

    // Al llegar un fix parado (misma posicion), se congela ahi.
    NavigationModeService.relojPruebaMs = 4000;
    nav.informarFix(_fix(este, velocidadMps: 0));
    for (var i = 1; i <= 30; i++) {
      nav.avanzarFrame(Duration(milliseconds: 4000 + 50 * i));
    }
    expect(
      LocationService.distanceBetween(
          nav.posicionVisual, nav.posicionFiltrada),
      lessThan(0.1),
    );
    nav.dispose();
  });
}
