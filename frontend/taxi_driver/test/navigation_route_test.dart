import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/widgets/navigation_map_view.dart';

/// La ruta de recogida y la del destino pueden tener la misma cantidad de
/// puntos. Si el widget solo miraba `length`, no reenviaba el GeoJSON y el mapa
/// se quedaba dibujando la geometria anterior.
void main() {
  const recogida = <LatLng>[
    LatLng(23.1400, -82.3800),
    LatLng(23.1410, -82.3790),
    LatLng(23.1420, -82.3780),
  ];

  test('detecta cambio de ruta aunque el numero de puntos sea igual', () {
    const destino = <LatLng>[
      LatLng(23.1400, -82.3800),
      LatLng(23.1420, -82.3770),
      LatLng(23.1440, -82.3760),
    ];

    expect(
      NavigationMapView.rutaCambioParaPrueba(recogida, destino),
      isTrue,
    );
  });

  test('no reenvia la misma ruta solo porque sea otra lista', () {
    final copia = List<LatLng>.from(recogida);

    expect(
      NavigationMapView.rutaCambioParaPrueba(recogida, copia),
      isFalse,
    );
  });

  test('detecta cambio cuando cambia la longitud', () {
    expect(
      NavigationMapView.rutaCambioParaPrueba(
        recogida,
        recogida.sublist(0, 2),
      ),
      isTrue,
    );
  });

  group('recorte progresivo de la ruta', () {
    // Calle recta este-oeste: 1 grado de longitud ~ 1.000 m a esta latitud.
    const recta = <LatLng>[
      LatLng(23.1400, -82.3600),
      LatLng(23.1400, -82.3500),
    ];

    test('la linea arranca en el marcador, sin cola por detras', () {
      const coche = LatLng(23.1400, -82.3550);
      final dibujo =
          NavigationMapView.rutaRecortadaParaPrueba(recta, coche);

      // El primer punto es EXACTAMENTE el marcador: ya no queda el excedente
      // de ~12 m que se conservaba por detras.
      expect(dibujo.first, coche);
      expect(dibujo.last, recta.last);
      // Nada de la polilinea queda al oeste del coche.
      for (final p in dibujo.skip(1)) {
        expect(p.longitude, greaterThanOrEqualTo(coche.longitude - 1e-9));
      }
    });

    test('conserva los vertices por delante del marcador', () {
      const ruta = <LatLng>[
        LatLng(23.1400, -82.3600),
        LatLng(23.1400, -82.3550),
        LatLng(23.1402, -82.3500),
      ];
      const coche = LatLng(23.1400, -82.3570); // antes del primer vertice
      final dibujo = NavigationMapView.rutaRecortadaParaPrueba(ruta, coche);

      expect(dibujo.first, coche);
      expect(dibujo.last, ruta.last);
      // El vertice intermedio sigue ahí, pero el origen ya quedo atras.
      expect(dibujo.contains(ruta[1]), isTrue);
      expect(dibujo.contains(ruta.first), isFalse);
      for (final p in dibujo.skip(1)) {
        expect(p.longitude, greaterThanOrEqualTo(coche.longitude - 1e-9));
      }
    });
  });
}
