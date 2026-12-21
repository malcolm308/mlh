import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/services/cinematica_visual.dart';
import 'package:taxi_driver/services/location_service.dart';

/// Pruebas del filtro cinemático del marcador (`CinematicaVisual`).
///
/// El contrato que se comprueba aquí es el del caso real: GPS a ~1 Hz con
/// 1-2 s de retraso. Entre fixes el marcador debe avanzar por frame (no
/// congelarse), la reconciliación con el fix atrasado debe ser acotada (sin
/// teleportarse ni dar saltos) y sobre la geometría el progreso no puede
/// retroceder por un fix viejo.
void main() {
  const lat0 = 23.1400;
  const lon0 = -82.3550;

  double metros(LatLng a, LatLng b) => LocationService.distanceBetween(a, b);

  /// Punto a [avance] metros al norte de (lat0, lon0).
  LatLng norte(double avance) =>
      LatLng(lat0 + avance / 111320.0, lon0);

  /// Recta de ~300 m hacia el norte.
  final recta = <LatLng>[norte(0), norte(300)];

  /// Sembrar el filtro sobre [recta] con velocidad [v].
  void sembrarRecta(
    CinematicaVisual c, {
    double avance = 0,
    double v = 10,
  }) {
    c.aplicarMedicion(
      medida: norte(avance),
      velocidadMps: v,
      rumbo: 0,
      avance: avance,
      dtFix: 1.0,
      geometria: recta,
    );
  }

  /// Avanza [frames] frames de 16 ms y devuelve el paso de cada uno.
  List<double> avanzar(
    CinematicaVisual c,
    int frames, {
    double velocidad = 10,
    double? rumbo,
  }) {
    final pasos = <double>[];
    var anterior = c.posicion!;
    for (var i = 0; i < frames; i++) {
      c.avanzar(0.016,
          velocidadObjetivoMps: velocidad, rumbo: rumbo);
      final actual = c.posicion!;
      pasos.add(metros(anterior, actual));
      anterior = actual;
    }
    return pasos;
  }

  group('avance continuo entre fixes', () {
    test('sobre la ruta avanza cada frame y no se congela', () {
      final c = CinematicaVisual();
      sembrarRecta(c, avance: 0, v: 10);

      final pasos = avanzar(c, 70);
      final total = pasos.fold<double>(0, (a, b) => a + b);

      // 10 m/s durante ~1,1 s. Sin fix nuevo en todo el tramo.
      expect(total, closeTo(11.0, 1.5));
      expect(pasos.reduce((a, b) => a < b ? a : b), greaterThan(0.05),
          reason: 'ningún frame se queda parado con el coche en marcha');
      expect(pasos.reduce((a, b) => a > b ? a : b), lessThan(0.3));
      expect(c.congelado, isFalse);
      expect(c.pasoMedioFrameM, greaterThan(0.1));
      expect(c.avanceM, closeTo(11.0, 1.5));
    });

    test('sin calle avanza con velocidad y rumbo (vectorial)', () {
      final c = CinematicaVisual();
      c.aplicarMedicion(
        medida: norte(0),
        velocidadMps: 10,
        rumbo: 90, // este
        dtFix: 1.0,
      );

      final pasos = avanzar(c, 62, velocidad: 10, rumbo: 90);
      final total = pasos.fold<double>(0, (a, b) => a + b);
      final p = c.posicion!;

      expect(total, closeTo(10.0, 1.5));
      expect(p.longitude, greaterThan(lon0),
          reason: 'debe avanzar hacia el este');
      expect((p.latitude - lat0).abs() * 111320.0, lessThan(0.5));
      expect(c.congelado, isFalse);
    });
  });

  group('reconciliación acotada', () {
    test('una innovación positiva se reparte con tope de velocidad visual', () {
      final c = CinematicaVisual();
      sembrarRecta(c, avance: 0, v: 10);
      avanzar(c, 30); // ~0,5 s avanzados

      // El fix nuevo llega 8 m por delante de la predicción.
      final sAntes = c.avanceM;
      final innovacion = sAntes + 8.0;
      final diag = c.aplicarMedicion(
        medida: norte(innovacion),
        velocidadMps: 10,
        rumbo: 0,
        avance: innovacion,
        dtFix: 1.0,
        geometria: recta,
      );
      expect(diag!.innovacionLongitudinalM, closeTo(8.0, 0.2));

      final pasos = avanzar(c, 120);
      const tope = 1.6 * 10.0 * 0.016;
      expect(pasos.reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(tope + 1e-6),
          reason: 'la corrección no puede superar 1,6x la velocidad del coche');
      // El primer frame ya se mueve, pero acotado (no salta 8 m).
      expect(pasos.first, greaterThan(0.1));
      expect(pasos.first, lessThan(0.3));
      // La corrección se consume: sigue avanzando y no se queda atrás del fix.
      expect(c.avanceM, greaterThan(innovacion));
    });

    test('un fix atrasado no hace retroceder el progreso en la ruta', () {
      final c = CinematicaVisual();
      sembrarRecta(c, avance: 0, v: 10);
      avanzar(c, 62); // el marcador ya va ~10 m por delante del último fix
      final sAntes = c.avanceM;
      expect(sAntes, greaterThan(8.0));

      // Llega el fix viejo (el del origen), 1 s atrasado.
      final diag = c.aplicarMedicion(
        medida: norte(0),
        velocidadMps: 10,
        rumbo: 0,
        avance: 0,
        dtFix: 1.0,
        geometria: recta,
      );
      expect(diag!.innovacionLongitudinalM, lessThan(-5.0));
      expect(c.avanceM, closeTo(sAntes, 0.01),
          reason: 'el fix atrasado no recoloca el avance hacia atrás');

      final pasos = avanzar(c, 30);
      expect(c.avanceM, greaterThan(sAntes));
      expect(pasos.every((p) => p > 0), isTrue);
    });

    test('sin geometría un fix viejo tampoco arrastra hacia atrás', () {
      final c = CinematicaVisual();
      c.aplicarMedicion(
        medida: norte(0),
        velocidadMps: 10,
        rumbo: 0,
        dtFix: 1.0,
      );
      avanzar(c, 62, velocidad: 10, rumbo: 0);
      final pAntes = c.posicion!;

      c.aplicarMedicion(
        medida: norte(0),
        velocidadMps: 10,
        rumbo: 0,
        dtFix: 1.0,
      );
      avanzar(c, 10, velocidad: 10, rumbo: 0);
      expect(c.posicion!.latitude, greaterThanOrEqualTo(pAntes.latitude));
    });
  });

  group('longitudinal y lateral separados', () {
    test('el desvío lateral se corrige más lento que el avance', () {
      final c = CinematicaVisual();
      sembrarRecta(c, avance: 0, v: 10);

      c.aplicarMedicion(
        medida: norte(0),
        velocidadMps: 10,
        rumbo: 0,
        avance: 0,
        lateral: 2.5,
        dtFix: 1.0,
        geometria: recta,
      );

      // Un solo frame: el lateral apenas se mueve.
      avanzar(c, 1);
      expect(c.lateralM, greaterThan(0.0));
      expect(c.lateralM, lessThan(0.15));

      // ~2 s después ya convergió al valor filtrado (tau 0.7 s).
      avanzar(c, 124);
      expect(c.lateralM, closeTo(2.5, 0.4));
    });

    test('en una esquina el marcador no se detiene ni salta', () {
      final c = CinematicaVisual();
      // L de 30 m al este y 30 m al norte.
      const lonEsquina = lon0 + 30.0 / 102400.0;
      final esL = <LatLng>[
        const LatLng(lat0, lon0),
        const LatLng(lat0, lonEsquina),
        LatLng(lat0 + 30.0 / 111320.0, lonEsquina),
      ];
      // Arranca 20 m antes de la esquina. Se simulan fixes cada 0,5 s (el GPS
      // real llega a ~1 Hz): solo la reconciliación de esos fixes mantiene viva
      // la velocidad, como en la app.
      c.aplicarMedicion(
        medida: const LatLng(lat0, lon0 + 10.0 / 102400.0),
        velocidadMps: 10,
        rumbo: 90,
        avance: 10,
        dtFix: 1.0,
        geometria: esL,
      );

      // ~5 s: cruza la esquina (a 30 m de arco) y entra en la calle nueva.
      final pasos = <double>[];
      for (var k = 0; k < 10; k++) {
        c.aplicarMedicion(
          medida: c.posicion!,
          velocidadMps: 10,
          avance: c.avanceM,
          dtFix: 0.5,
          geometria: esL,
        );
        pasos.addAll(avanzar(c, 31));
      }

      final minPaso = pasos.reduce((a, b) => a < b ? a : b);
      final maxPaso = pasos.reduce((a, b) => a > b ? a : b);
      expect(minPaso, greaterThan(0.05),
          reason: 'la flecha no debe detenerse en el vértice');
      expect(maxPaso, lessThan(1.6 * 10.0 * 0.016 + 0.02),
          reason: 'el cambio de calle no puede superar la velocidad visual');
      expect(c.posicion!.latitude, greaterThan(lat0 + 5.0 / 111320.0),
          reason: 'ya debe estar en la calle nueva (hacia el norte)');
      expect(c.congelado, isFalse);
    });

    test('al final de la geometria cruza el nodo con velocidad y rumbo sin clavarse',
        () {
      final c = CinematicaVisual();
      final lonVertice = lon0 + 20.0 / 102400.0;
      final tramo = <LatLng>[
        const LatLng(lat0, lon0),
        LatLng(lat0, lonVertice),
      ];
      // Arranca 5 m antes del final del tramo, a 10 m/s hacia el este.
      c.aplicarMedicion(
        medida: LatLng(lat0, lon0 + 15.0 / 102400.0),
        velocidadMps: 10,
        rumbo: 90,
        avance: 15,
        dtFix: 1.0,
        geometria: tramo,
      );

      final pasos = <double>[];
      var anterior = c.posicion!;
      for (var i = 0; i < 120; i++) {
        c.avanzar(0.016, velocidadObjetivoMps: 10, rumbo: 90);
        final actual = c.posicion!;
        pasos.add(metros(anterior, actual));
        anterior = actual;
      }

      expect(c.cruzandoNodo, isTrue);
      expect(pasos.reduce((a, b) => a < b ? a : b), greaterThan(0.05),
          reason: 'ningun frame se detiene al pasar el vertice');
      expect(c.posicion!.longitude, greaterThan(lonVertice + 5.0 / 102400.0),
          reason: 'la pose sigue de largo al agotarse la geometria vieja');
      expect(c.congelado, isFalse);

      // Llega la arista nueva (giro al norte desde el vertice): reconcilia y
      // sigue avanzando sin teletransportarse ni quedarse frenada.
      final nueva = <LatLng>[
        LatLng(lat0, lonVertice),
        LatLng(lat0 + 40.0 / 111320.0, lonVertice),
      ];
      c.aplicarMedicion(
        medida: LatLng(lat0 + 5.0 / 111320.0, lonVertice),
        velocidadMps: 10,
        rumbo: 0,
        avance: 5,
        dtFix: 1.0,
        geometria: nueva,
      );
      expect(c.cruzandoNodo, isFalse);
      expect(c.modoPose, 'geometria');
      final pasosNuevos = <double>[];
      anterior = c.posicion!;
      for (var i = 0; i < 60; i++) {
        c.avanzar(0.016, velocidadObjetivoMps: 10, rumbo: 0);
        final actual = c.posicion!;
        pasosNuevos.add(metros(anterior, actual));
        anterior = actual;
      }
      expect(pasosNuevos.reduce((a, b) => a < b ? a : b), greaterThan(0.05));
      expect(c.posicion!.latitude, greaterThan(lat0 + 2.0 / 111320.0));
    });
  });

  group('diagnóstico de congelamiento', () {
    test('marca congelado si con velocidad el marcador no se mueve', () {
      final c = CinematicaVisual();
      final p = norte(0);
      // Geometría degenerada (dos vértices iguales): el avance no puede
      // moverse aunque el coche declare 10 m/s.
      c.aplicarMedicion(
        medida: p,
        velocidadMps: 10,
        rumbo: 0,
        avance: 0,
        dtFix: 1.0,
        geometria: <LatLng>[p, p],
      );
      avanzar(c, 70);
      expect(c.congelado, isTrue);
      expect(c.pasoMedioFrameM, lessThan(0.005));
    });
  });
}
