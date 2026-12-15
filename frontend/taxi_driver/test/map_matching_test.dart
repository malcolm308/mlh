import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/services/map_matching_service.dart';
import 'package:taxi_driver/services/trace_matcher.dart';

/// Contrato del matcher nuevo (Viterbi por ventana):
///
///  * el marcador se dibuja sobre la ruta con avance MONOTONO;
///  * un fix lejano suelta el encaje y devuelve la posición real;
///  * la decisión lógica llega con retardo y nunca hace retroceder el avance;
///  * en el cruce no se compromete un cambio, pero tampoco se clava el
///    marcador en el vértice;
///  * con grafo local se decide por nodo/adyacencia y `oneway`, no por cercanía;
///  * sin grafo se degrada al encaje de una sola calle.
void main() {
  /// Calle este-oeste en La Habana. ~1024 m de largo.
  const calle = <LatLng>[LatLng(23.1400, -82.3600), LatLng(23.1400, -82.3500)];

  /// Longitud de 10 m a esta latitud, en grados.
  const paso10m = 0.0000977;

  /// Punto [metros] al este de [base].
  LatLng este(LatLng base, double metros) => LatLng(
        base.latitude,
        base.longitude + metros / (111320.0 * 0.9195),
      );

  group('map matching de ruta', () {
    test('proyecta el GPS sobre la calle y el avance solo crece', () {
      final svc = MapMatchingService()..actualizarRuta(calle);

      final r1 = svc.ajustar(
        const LatLng(23.14008, -82.3580),
        rumbo: 90,
        velocidadKmh: 36,
        ahoraMs: 0,
      );

      expect(r1.enRuta, isTrue);
      expect(r1.confiable, isTrue);
      expect(r1.posicion.latitude, closeTo(23.1400, 1e-6));
      expect(r1.posicion.longitude, closeTo(-82.3580, 1e-4));
      expect(r1.posicionCruda.latitude, closeTo(23.14008, 1e-9));
      expect(r1.distanciaMetros, closeTo(8.9, 1.0));

      final s1 = svc.proyectarAvance(r1.posicion)!.$1;
      final r2 = svc.ajustar(
        LatLng(23.14008, -82.3580 + paso10m * 2),
        rumbo: 90,
        velocidadKmh: 36,
        ahoraMs: 1000,
      );
      final s2 = svc.proyectarAvance(r2.posicion)!.$1;

      expect(s2, greaterThan(s1));
      expect(r2.posicion.latitude, closeTo(23.1400, 1e-6));
    });

    test('un fix lejano suelta el encaje y dibuja la posicion real', () {
      final svc = MapMatchingService()..actualizarRuta(calle);
      const crudo = LatLng(23.1430, -82.3550); // ~333 m al norte

      final r = svc.ajustar(crudo, velocidadKmh: 30, ahoraMs: 0);

      expect(r.enRuta, isFalse);
      expect(r.confiable, isFalse);
      expect(r.posicion, crudo);
      expect(r.posicionCruda, crudo);
    });

    test('un fix atrasado no hace retroceder el marcador', () {
      final svc = MapMatchingService()..actualizarRuta(calle);
      var atrasado = const LatLng(23.1400, -82.3580);
      for (var i = 0; i < 6; i++) {
        atrasado = este(atrasado, 10);
        svc.ajustar(atrasado, rumbo: 90, velocidadKmh: 36, ahoraMs: i * 1000);
      }
      final sAntes = svc.proyectarAvance(svc.ultimoAjuste!)!.$1;

      // El GPS entrega un fix 40 m por detras (buffer/reloj viejo).
      final r = svc.ajustar(
        este(atrasado, -40),
        rumbo: 90,
        velocidadKmh: 36,
        ahoraMs: 6000,
      );

      final sDespues = svc.proyectarAvance(r.posicion)!.$1;
      expect(sDespues, greaterThanOrEqualTo(sAntes - 0.5));
      expect(r.distanciaMetros, greaterThan(20.0));
    });

    test('en el vertice no se clava: cruza el nodo sin saltar atras', () {
      // L: este hasta -82.3570 y luego al norte.
      final svc = MapMatchingService()
        ..actualizarRuta(const <LatLng>[
          LatLng(23.1400, -82.3600),
          LatLng(23.1400, -82.3570),
          LatLng(23.14045, -82.3570),
        ]);

      // Cinco metros antes del vertice.
      final antes = svc.ajustar(
        const LatLng(23.1400, -82.35705),
        rumbo: 90,
        velocidadKmh: 36,
        ahoraMs: 0,
      );
      expect(antes.enRuta, isTrue);
      // No esta en el vertice: sigue al oeste de -82.3570.
      expect(antes.posicion.longitude, lessThan(-82.3570));
      expect(antes.posicion.latitude, closeTo(23.1400, 1e-6));

      // Cinco metros despues del vertice, ya girado al norte.
      final despues = svc.ajustar(
        const LatLng(23.14005, -82.35701),
        rumbo: 0,
        velocidadKmh: 36,
        ahoraMs: 1000,
      );
      expect(despues.enRuta, isTrue);
      expect(despues.posicion.latitude, greaterThan(23.1400));
      expect(despues.posicion.longitude, closeTo(-82.3570, 1e-5));
      // El avance no rebobina.
      expect(
        svc.proyectarAvance(despues.posicion)!.$1,
        greaterThanOrEqualTo(svc.proyectarAvance(antes.posicion)!.$1),
      );
    });

    test('una ruta recalculada recoloca el avance cerca del coche', () {
      final svc = MapMatchingService()..actualizarRuta(calle);
      final actual = LatLng(23.14003, -82.3580 + paso10m * 50);
      svc.ajustar(actual, rumbo: 90, velocidadKmh: 30, ahoraMs: 0);

      // Ruta nueva con los mismos extremos pero recortada por delante.
      svc.actualizarRuta(const <LatLng>[
        LatLng(23.1400, -82.3590),
        LatLng(23.1400, -82.3500),
      ]);
      final r = svc.ajustar(actual, rumbo: 90, velocidadKmh: 30, ahoraMs: 1000);

      expect(r.enRuta, isTrue);
      expect(r.posicion.longitude, closeTo(actual.longitude, 1e-4));
    });

    test('el diagnostico publica [MATCH] con candidatas y posterior', () {
      final svc = MapMatchingService()..actualizarRuta(calle);
      svc.ajustar(
        const LatLng(23.14004, -82.3580),
        rumbo: 90,
        velocidadKmh: 36,
        ahoraMs: 0,
      );

      final diag = svc.ultimoDiagnosticoMatch;
      expect(diag, isNotNull);
      final linea = diag!.linea;
      expect(linea, contains('[MATCH]'));
      expect(linea, contains('matcher=ruta'));
      expect(linea, contains('sigma='));
      expect(linea, contains('posterior='));
      expect(linea, contains('edge='));
      expect(diag.candidatas, isNotEmpty);
    });
  });

  group('grafo local (chofer sin viaje)', () {
    test('se decide por nodo/adyacencia y respeta el sentido', () {
      final red = RedTraza.desdeJson(grafo())!;
      final e0 = red.aristas.firstWhere((a) => a.id == 0);
      final e4 = red.aristas.firstWhere((a) => a.id == 4);
      final e3 = red.aristas.firstWhere((a) => a.id == 3);

      // e0 termina en el nodo 1; e4 sale de ese mismo nodo.
      expect(red.conecta(e0, e4), isTrue);
      // e3 termina en el nodo 1 pero sale del 2: no es adyacente.
      expect(red.conecta(e0, e3), isFalse);
    });

    test('gira a la calle nueva tras salir del cruce, sin calle equivocada', () {
      final svc = MapMatchingService();
      expect(svc.actualizarGrafo(grafo()), isTrue);
      expect(svc.modo, ModoMatching.grafo);

      // Cuatro fixes por la calle este y ocho subiendo por la norte: el
      // decisor trabaja con 3 fixes de retardo, así que el cambio se confirma
      // unos fixes después de cruzar el nodo.
      final fixes = <LatLng>[
        const LatLng(23.1400, -82.3569),
        const LatLng(23.1400, -82.3568),
        const LatLng(23.1400, -82.35672),
        const LatLng(23.1400, -82.35665),
        const LatLng(23.14006, -82.3567),
        const LatLng(23.14012, -82.3567),
        const LatLng(23.14018, -82.3567),
        const LatLng(23.14024, -82.3567),
        const LatLng(23.14030, -82.3567),
        const LatLng(23.14036, -82.3567),
        const LatLng(23.14042, -82.3567),
        const LatLng(23.14048, -82.3567),
      ];
      PuntoRuta? ultimo;
      for (var i = 0; i < fixes.length; i++) {
        ultimo = svc.ajustar(
          fixes[i],
          rumbo: i < 4 ? 90 : 0,
          velocidadKmh: 36,
          ahoraMs: i * 1000,
        );
      }

      final diag = svc.ultimoDiagnosticoMatch!;
      expect(diag.matcher, 'grafo');
      // La arista elegida es la norte (id 4), no la continuación este.
      expect(diag.edgeId, 4);
      expect(diag.nombreCalle, 'Calle Norte');
      expect(ultimo!.enRuta, isTrue);
    });

    test('sin grafo se degrada al encaje de una sola calle', () {
      final svc = MapMatchingService();
      expect(svc.actualizarGrafo(null), isFalse);
      expect(svc.modo, ModoMatching.ninguno);

      svc.usarCalle(calle);
      expect(svc.modo, ModoMatching.calle);
      final r = svc.ajustar(
        const LatLng(23.14006, -82.3550),
        rumbo: 90,
        velocidadKmh: 30,
        ahoraMs: 0,
      );
      expect(r.enRuta, isTrue);
      expect(r.posicion.latitude, closeTo(23.1400, 1e-6));
    });
  });
}

/// Grafo de una T: calle este-oeste (A) y calle norte (B).
///
/// Nodos: 0 y 2 a ambos lados de la calle A; 1 el cruce; 3 el extremo norte.
/// Aristas pares = dirección este/norte; impares = el sentido contrario.
Map<String, dynamic> grafo() {
  const nodos = <Map<String, double>>[
    {'id': 0, 'lat': 23.1400, 'lon': -82.3570},
    {'id': 1, 'lat': 23.1400, 'lon': -82.3567},
    {'id': 2, 'lat': 23.1400, 'lon': -82.3547},
    {'id': 3, 'lat': 23.1403, 'lon': -82.3567},
  ];

  Map<String, dynamic> arista(
    int id,
    String calle,
    String nombre,
    int desde,
    int hasta,
  ) {
    final a = nodos.firstWhere((n) => n['id'] == desde.toDouble());
    final b = nodos.firstWhere((n) => n['id'] == hasta.toDouble());
    return <String, dynamic>{
      'id': id,
      'calle_id': calle,
      'nombre': nombre,
      'oneway': false,
      'nodo_inicio': desde,
      'nodo_fin': hasta,
      'geometria': <List<double>>[
        <double>[a['lat']!, a['lon']!],
        <double>[b['lat']!, b['lon']!],
      ],
    };
  }

  return <String, dynamic>{
    'version': 1,
    'nodos': nodos,
    'aristas': <Map<String, dynamic>>[
      arista(0, 'A', 'Calle A', 0, 1),
      arista(1, 'A', 'Calle A', 1, 0),
      arista(2, 'A', 'Calle A', 1, 2),
      arista(3, 'A', 'Calle A', 2, 1),
      arista(4, 'B', 'Calle Norte', 1, 3),
      arista(5, 'B', 'Calle Norte', 3, 1),
    ],
  };
}
