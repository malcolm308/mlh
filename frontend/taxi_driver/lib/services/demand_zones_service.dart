import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import '../api_config.dart';
import 'api_client.dart';

/// Zona de demanda: un municipio de La Habana con su multiplicador vigente.
///
/// Los datos vienen del backend (`GET /demand/zones`) y se refrescan por
/// sondeo: son lo que pinta la capa de calor y las etiquetas `x0.75` del
/// mapa en el build de prueba (`CHOFER_PRUEBA=true`).
class ZonaDemanda {
  final String id;
  final String nombre;
  final double multiplicador;
  final double nivelDemanda;
  final bool activa;
  final String modo;

  /// Anillos del poligono del municipio ([LatLng]).
  final List<List<LatLng>> anillos;

  /// Centro del poligono, para la etiqueta del multiplicador.
  final LatLng centro;

  const ZonaDemanda({
    required this.id,
    required this.nombre,
    required this.multiplicador,
    required this.nivelDemanda,
    required this.activa,
    required this.modo,
    required this.anillos,
    required this.centro,
  });

  /// Opacidad de la capa de calor, por BANDA de multiplicador.
  ///
  /// Banda azul: el multiplicador 0.50 es el azul MAS OSCURO/INTENSO y se
  /// aclara hasta tenue en 1.10. Banda roja: tenue en 1.10 y sube hasta muy
  /// intensa en 1.50.
  static const double limiteAzulRojo = 1.10;

  double get opacidadCalor {
    final m = multiplicador.clamp(0.5, 1.5);
    if (m <= limiteAzulRojo) {
      final t = (limiteAzulRojo - m) / (limiteAzulRojo - 0.5);
      return 0.16 + 0.34 * t; // 0.16 en 1.10 -> 0.50 en 0.50
    }
    final t = (m - limiteAzulRojo) / (1.5 - limiteAzulRojo);
    return 0.50 + 0.35 * t; // 0.50 en 1.10 -> 0.85 en 1.50
  }

  /// Color de la capa de calor por BANDA de multiplicador.
  ///
  /// 0.50-1.10 = azul (INTENSO en 0.50, aclarandose hasta 1.10);
  /// 1.10-1.50 = rojo (tenue en 1.10, intenso en 1.50).
  String get colorCalor {
    final m = multiplicador.clamp(0.5, 1.5);
    if (m <= limiteAzulRojo) {
      final t = (limiteAzulRojo - m) / (limiteAzulRojo - 0.5);
      final r = (150 - 140 * t).round(); // 150 -> 10
      final g = (190 - 120 * t).round(); // 190 -> 70
      return 'rgba($r, $g, 255, 1.0)';
    }
    final t = (m - limiteAzulRojo) / (1.5 - limiteAzulRojo);
    final r = (255 - 75 * t).round(); // 255 -> 180
    final g = (110 - 110 * t).round(); // 110 -> 0
    final b = (90 - 90 * t).round(); // 90 -> 0
    return 'rgba($r, $g, $b, 1.0)';
  }

  /// `×0.75`, `×1.25`... como se pinta en la etiqueta y en las tarjetas.
  String get etiqueta => '×${multiplicador.toStringAsFixed(2)}';
}

/// Sondeo de demanda por municipio.
///
/// No depende del mapa: el widget le pregunta por `zonas` y por `visible`.
/// Si el backend falla o tarda, `zonas` queda como estaba (o vacio) y el
/// mapa se muestra intacto: la capa es opt-in y nunca tumba la app.
class DemandaZonasService extends ChangeNotifier {
  DemandaZonasService._();

  static final DemandaZonasService instancia = DemandaZonasService._();

  /// Intervalo del sondeo. Es un dato que no necesita segunda exactitud:
  /// el precio real lo congela el backend al pedirse el viaje.
  static const Duration intervalo = Duration(seconds: 30);

  static const List<ZonaDemanda> _vacias = <ZonaDemanda>[];

  List<ZonaDemanda> _zonas = _vacias;

  /// Ultimas zonas conocidas. Vacia si el backend fallo: no se pinta nada.
  List<ZonaDemanda> get zonas => _zonas;

  /// Nombre del municipio por id, para las tarjetas de oferta/viaje
  /// (`x1.25 - Playa`) aunque la capa de calor este oculta.
  String nombreDe(String? zoneId) {
    if (zoneId == null) return '';
    for (final z in _zonas) {
      if (z.id == zoneId) return z.nombre;
    }
    return zoneId;
  }

  /// `true` cuando hay datos y el viaje activo no los apaga.
  bool _enViaje = false;
  Timer? _timer;
  bool _cargando = false;

  /// Marca que el chofer ento en un viaje: la capa se apaga (regla de
  /// viaje activo) y el sondeo se pausa.
  void setEnViaje(bool enViaje) {
    if (_enViaje == enViaje) return;
    _enViaje = enViaje;
    if (enViaje) {
      _timer?.cancel();
      _timer = null;
    } else {
      _arrancarSondeoSiToca();
    }
    notifyListeners();
  }

  /// Arranca (o reinicia) el sondeo y pide un primer refresco.
  void _arrancarSondeoSiToca() {
    _timer?.cancel();
    _timer = Timer.periodic(intervalo, (_) {
      unawaited(refrescar());
    });
    unawaited(refrescar());
  }

  /// Pide las zonas al backend. Nunca lanza: un fallo deja `zonas` vacio.
  Future<void> refrescar() async {
    if (_cargando) return;
    _cargando = true;
    try {
      final datos = await ApiClient.get(ApiConfig.demandZones());
      final lista = (datos is Map ? datos['zones'] : null) as List?;
      _zonas = _parsear(lista ?? const []);
    } catch (_) {
      // Sin datos: la capa no se muestra y el mapa queda intacto.
      _zonas = _vacias;
    } finally {
      _cargando = false;
      notifyListeners();
    }
  }

  /// Arranca el servicio si no esta corriendo (pantalla visible + capa ON).
  void activar() {
    if (_timer != null) return;
    _arrancarSondeoSiToca();
  }

  /// Detiene el sondeo (app en fondo, capa OFF, viaje activo...).
  void desactivar() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    desactivar();
    super.dispose();
  }

  /// GeoJSON -> [ZonaDemanda].
  List<ZonaDemanda> _parsear(List<dynamic> features) {
    final salida = <ZonaDemanda>[];
    for (final f in features) {
      if (f is! Map) continue;
      final id = (f['zone_id'] ?? '').toString();
      if (id.isEmpty) continue;
      final geo = f['geometry'];
      final anillos = <List<LatLng>>[];
      if (geo is Map) {
        final coords = geo['coordinates'];
        if (coords is List) {
          for (final poligono in coords) {
            if (poligono is! List || poligono.isEmpty) continue;
            final anillo = <LatLng>[];
            for (final punto in (poligono.first as List? ?? const [])) {
              if (punto is! List || punto.length < 2) continue;
              try {
                final lng = (punto[0] as num).toDouble();
                final lat = (punto[1] as num).toDouble();
                anillo.add(LatLng(lat, lng));
              } catch (_) {}
            }
            if (anillo.length >= 3) anillos.add(anillo);
          }
        }
      }
      if (anillos.isEmpty) continue;

      LatLng centro;
      final centroJson = f['center'];
      if (centroJson is List && centroJson.length >= 2) {
        try {
          centro = LatLng((centroJson[0] as num).toDouble(),
              (centroJson[1] as num).toDouble());
        } catch (_) {
          centro = _centroPromedio(anillos);
        }
      } else {
        centro = _centroPromedio(anillos);
      }

      double mult = 1.0;
      double nivel = 0.0;
      try {
        mult = (f['multiplier'] as num).toDouble();
      } catch (_) {}
      try {
        nivel = (f['demand_level'] as num).toDouble();
      } catch (_) {}

      salida.add(ZonaDemanda(
        id: id,
        nombre: (f['name'] ?? id).toString(),
        multiplicador: mult.clamp(0.5, 1.5),
        nivelDemanda: nivel.clamp(0.0, 1.0),
        activa: f['active'] != false,
        modo: (f['mode'] ?? 'manual').toString(),
        anillos: anillos,
        centro: centro,
      ));
    }
    return salida;
  }

  LatLng _centroPromedio(List<List<LatLng>> anillos) {
    double lat = 0, lng = 0;
    int n = 0;
    for (final anillo in anillos) {
      for (final p in anillo) {
        lat += p.latitude;
        lng += p.longitude;
        n++;
      }
    }
    if (n == 0) return ApiConfig.defaultDriverLocation;
    return LatLng(lat / n, lng / n);
  }
}

// (La escala de color vive ahora en [ZonaDemanda.colorCalor]: azul para
// multiplicadores 0.50-1.10 y rojo para 1.10-1.50, con la intensidad
// subiendo dentro de cada banda.)
