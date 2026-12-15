import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/services/filtro_gps.dart';

/// El filtro es un Kalman 1D por eje con modelo de posicion constante: la
/// posicion se mueve UNICAMENTE con el GPS, sin prediccion por velocidad, y los
/// fixes con precision inservible o saltos imposibles se descartan sin
/// recuperacion. Estas pruebas fijan ese contrato.
void main() {
  final t0 = DateTime(2026, 11, 23, 10, 0, 0);

  /// Punto [metros] al este de [base], a la latitud de La Habana.
  LatLng este(LatLng base, double metros) {
    const gradosPorMetro = 1 / 111320.0;
    final cosLat = 0.9195; // cos(23.14 grados)
    return LatLng(
      base.latitude,
      base.longitude + metros * gradosPorMetro / cosLat,
    );
  }

  /// Distancia aproximada en metros, con el mismo coseno que [este].
  double dist(LatLng a, LatLng b) {
    const m = 111320.0;
    final dLat = (a.latitude - b.latitude) * m;
    final dLng = (a.longitude - b.longitude) * m * 0.9195;
    return math.sqrt(dLat * dLat + dLng * dLng);
  }

  group('FiltroGps', () {
    test('el primer fix se devuelve tal cual', () {
      final f = FiltroGps();
      const p = LatLng(23.1400, -82.3600);

      expect(f.filtrar(p, ahora: t0), p);
    });

    test('rechaza un salto imposible y conserva la ultima posicion buena', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 30);

      final b = este(a, 500);
      final r = f.filtrar(
        b,
        ahora: t0.add(const Duration(seconds: 1)),
        accuracyMetros: 5,
        velocidadKmh: 30,
      );

      expect(r, a);
      expect(f.ultimoDiagnostico?.descartado, isTrue);
      expect(f.ultimoDiagnostico?.motivo, 'salto');
    });

    test('un fix con precision pesima no mueve el marcador', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 30);

      final b = este(a, 10);
      final r = f.filtrar(
        b,
        ahora: t0.add(const Duration(seconds: 1)),
        accuracyMetros: 200,
        velocidadKmh: 30,
      );

      expect(r, a);
      // La precision REAL del fix rechazado se propaga (no se hereda la buena
      // de hace un segundo) y el filtro queda marcado como no confiable: el
      // matcher necesita ver que el GPS viene mal.
      expect(f.precisionMetros, 200);
      expect(f.confiable, isFalse);
      expect(f.sigmaMetros, greaterThanOrEqualTo(200));
    });

    test('el descarte por precision es estricto: no se recupera solo', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 30);

      LatLng? ultimo;
      for (var i = 1; i <= 4; i++) {
        ultimo = f.filtrar(
          este(a, 10.0 * i),
          ahora: t0.add(Duration(seconds: i)),
          accuracyMetros: 200,
          velocidadKmh: 30,
        );
      }

      // Todos los fixes con `accuracy > 20 m` se descartan. El marcador NO
      // avanza con basura: se queda en la ultima posicion buena.
      expect(ultimo, a);
      expect(f.ultimoDiagnostico?.motivo, 'precision');
    });

    test('un salto descartado no bloquea los fixes siguientes', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 30);

      final salto = f.filtrar(
        este(a, 500),
        ahora: t0.add(const Duration(seconds: 1)),
        accuracyMetros: 5,
        velocidadKmh: 30,
      );
      expect(salto, a);

      // Un fix descartado NO mueve el ancla temporal: el siguiente fix bueno se
      // mide contra la ultima posicion valida, no contra el salto.
      f.filtrar(
        este(a, 8),
        ahora: t0.add(const Duration(seconds: 2)),
        accuracyMetros: 5,
        velocidadKmh: 30,
      );
      final r = f.filtrar(
        este(a, 16),
        ahora: t0.add(const Duration(seconds: 3)),
        accuracyMetros: 5,
        velocidadKmh: 30,
      );

      expect(dist(a, r), greaterThan(5.0));
    });

    test('en marcha sigue al GPS con un retraso acotado y estable', () {
      final f = FiltroGps();
      var p = const LatLng(23.1400, -82.3600);
      f.filtrar(p, ahora: t0, accuracyMetros: 5, velocidadKmh: 36);

      var anterior = p;
      for (var i = 1; i <= 8; i++) {
        p = este(p, 10); // 10 m/s = 36 km/h, un fix por segundo
        final r = f.filtrar(
          p,
          ahora: t0.add(Duration(seconds: i)),
          accuracyMetros: 5,
          velocidadKmh: 36,
        );

        // El Kalman de posicion constante va por detras del fix crudo, pero no
        // se queda congelado ni acumula retraso sin limite: con Q=4 y R=25 el
        // regimen estable ronda los 20 m a 10 m/s.
        final atraso = dist(p, r);
        expect(atraso, lessThan(25.0), reason: 'fix $i atrasado $atraso m');
        expect(dist(anterior, r), greaterThan(0.0), reason: 'fix $i no avanzo');
        anterior = r;
      }
      expect(f.velocidadKmh, closeTo(36, 1));
    });

    test('parado suaviza el baile del GPS sin copiar el fix', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 0);

      final b = este(a, 6);
      final r = f.filtrar(
        b,
        ahora: t0.add(const Duration(seconds: 1)),
        accuracyMetros: 5,
        velocidadKmh: 0,
      );

      // Se mueve hacia el fix, pero menos que el salto completo: eso es el
      // suavizado del Kalman, no una copia del ruido.
      expect(dist(a, r), greaterThan(0.0));
      expect(dist(a, r), lessThan(dist(a, b)));
    });

    test('el diagnostico publica la ganancia del Kalman', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 30);
      f.filtrar(
        este(a, 10),
        ahora: t0.add(const Duration(seconds: 1)),
        accuracyMetros: 5,
        velocidadKmh: 30,
      );

      final d = f.ultimoDiagnostico;
      expect(d, isNotNull);
      expect(d!.descartado, isFalse);
      expect(d.ganancia, greaterThan(0.0));
      expect(d.ganancia, lessThan(1.0));
      expect(d.accuracyMetros, 5);
      expect(d.dtSegundos, closeTo(1.0, 0.001));
      expect(d.distanciaMetros, closeTo(10.0, 0.5));
    });

    test('reiniciar olvida la posicion y la velocidad', () {
      final f = FiltroGps();
      const a = LatLng(23.1400, -82.3600);
      f.filtrar(a, ahora: t0, accuracyMetros: 5, velocidadKmh: 36);
      f.reiniciar();

      expect(f.velocidadKmh, isNull);
      expect(f.ultimoDiagnostico, isNull);
      final b = este(a, 100);
      expect(f.filtrar(b, ahora: t0, accuracyMetros: 5), b);
    });
  });
}
