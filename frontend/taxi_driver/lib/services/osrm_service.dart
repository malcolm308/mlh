import 'package:flutter/foundation.dart' show debugPrint;
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import '../api_config.dart';
import 'api_client.dart';

/// Ruta calculada por OSRM entre dos puntos.
class OsrmRoute {
  final List<LatLng> points;
  final double distanceMeters;
  final double durationSeconds;

  /// Pasos de OSRM (`steps=true`): nombre de calle, maniobra, distancia,
  /// geometría y nodos. Son ADITIVOS: si el backend viejo no los manda, la
  /// lista queda vacía y nada más cambia.
  final List<Map<String, dynamic>> steps;

  /// Nodos OSM de unión de la ruta completa, alineados con los steps.
  final List<int> nodes;

  OsrmRoute({
    required this.points,
    required this.distanceMeters,
    required this.durationSeconds,
    this.steps = const [],
    this.nodes = const [],
  });

  double get distanceKm => distanceMeters / 1000;
  double get durationMinutes => durationSeconds / 60;
}

/// Cliente de ruteo del conductor.
///
/// La ruta NO se pide directo al servidor publico de OSRM: desde Cuba ese host
/// es inestable (a veces responde en 1 s, a veces se cuelga 30 s+ y OSRM
/// descarta las peticiones por su rate-limit cuando el telefono dispara varias
/// a la vez). Por eso esta app habla con el backend propio
/// ([ApiConfig.recalculate]), que ya es fiable desde aqui, y es el backend quien
/// consulta a OSRM desde su red (mismo canal que usa el recalculo de desvios).
class OsrmService {
  OsrmService._();

  /// Ultima ruta calculada con exito, con su instante y sus extremos.
  ///
  /// Sin esto, un fallo puntual (el backend lento, un pico de la red) borra la
  /// ruta buena que ya se tenia y el mapa cae a la linea recta durante los
  /// segundos que tarda la siguiente consulta. Con la cache, un fallo se
  /// limita a عمرar la geometria anterior, que es lo que el chofer quiere ver.
  static _RutaCache? _ultima;

  static const Duration _vigeExacta = Duration(minutes: 5);
  static const Duration _vigeAproximada = Duration(minutes: 2);

  /// Distancia maxima (en grados) para considerar que dos destinos son "el
  /// mismo" y poder reutilizar una ruta que se calculo para otro punto de
  /// partida. 0.0015 grados son unos 150 m: el vehiculo se ha movido, la ruta
  /// sigue siendo valida.
  static const double _tolanciaDestino = 0.0015;

  /// Calcula la ruta por carretera entre [from] y [to].
  ///
  /// Devuelve `null` si el proxy no encuentra ruta o si el backend/OSRM no
  /// responde a tiempo. En ese caso la pantalla no dibuja una recta: una linea
  /// sin calles puede cruzar edificios. Lleva su propio timeout
  /// ([ApiConfig.osrmTimeout]) y no el generico de 15 s del [ApiClient].
  ///
  /// Antes de rendirse, se intenta la cache: ver [_cacheada].
  ///
  /// [vehicleType] (`moto`, `triciclo`, ...) viaja al backend para que la
  /// ruta evite las vias prohibidas a ese vehiculo (5ta Avenida, tunel...).
  static Future<OsrmRoute?> route(LatLng from, LatLng to,
      {String? vehicleType}) async {
    final cronometro = Stopwatch()..start();
    final tipo = (vehicleType ?? '').trim();

    // Ya se tiene esta ruta exacta y es reciente: no se vuelve a preguntar.
    // Ademas asi no se golpea el proxy en cada tic del GPS, que es lo que
    // hacia que el calculo se degradara con el tiempo.
    final exacta = _cacheada(from, to, exacta: true, vehicleType: tipo);
    if (exacta != null) {
      debugPrint('[OSRM] CACHE ${cronometro.elapsedMilliseconds} ms - '
          '${exacta.points.length} puntos, sin consultar');
      return exacta;
    }

    try {
      final json = await ApiClient.post(
        ApiConfig.recalculate(),
        body: {
          'origin': {'lat': from.latitude, 'lng': from.longitude},
          'destination': {'lat': to.latitude, 'lng': to.longitude},
          'profile': 'driving',
          if (tipo.isNotEmpty) 'vehicle_type': tipo,
        },
        timeout: ApiConfig.osrmTimeout,
      );
      // Respuesta del proxy: {route, geometry, distance_meters,
      // duration_seconds}. La geometria es un LineString GeoJSON con
      // coordenadas [lon, lat], el mismo orden que leia la respuesta de OSRM.
      final geometry = json['geometry'] as Map<String, dynamic>?;
      final coords = geometry?['coordinates'] as List<dynamic>?;
      if (coords == null || coords.length < 2) {
        debugPrint('[OSRM] FALLA en ${cronometro.elapsedMilliseconds} ms - '
            'sin ruta para ${from.latitude},${from.longitude} -> '
            '${to.latitude},${to.longitude}');
        return _cacheada(from, to, exacta: false, vehicleType: tipo);
      }
      final ruta = OsrmRoute(
        points: coords
            .map((c) =>
                LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble()))
            .toList(),
        distanceMeters:
            ((json['distance_meters'] ?? json['distance']) as num).toDouble(),
        durationSeconds:
            ((json['duration_seconds'] ?? json['duration']) as num).toDouble(),
        steps: _pasos(json['steps']),
        nodes: _nodos(json['nodes']),
      );
      _ultima = _RutaCache(
        origen: from,
        destino: to,
        ruta: ruta,
        vehtype: tipo,
        cuando: DateTime.now(),
      );
      debugPrint('[OSRM] OK en ${cronometro.elapsedMilliseconds} ms - '
          '${ruta.points.length} puntos '
          '(${ruta.distanceKm.toStringAsFixed(1)} km, '
          '${ruta.durationMinutes.toStringAsFixed(0)} min)');
      // Se conserva la geometria tal como la devuelve OSRM: sus extremos ya
      // estan sobre la calle y no deben sustituirse por coordenadas que puedan
      // caer dentro de un edificio.
      return ruta;
    } catch (e) {
      final guardada = _cacheada(from, to, exacta: false, vehicleType: tipo);
      debugPrint('[OSRM] FALLA en ${cronometro.elapsedMilliseconds} ms - '
          'sin geometria de calles: $e'
          '${guardada == null ? '' : ' (se reutiliza la ultima ruta buena)'}');
      return guardada;
    }
  }

  /// Devuelve la ultima ruta buena si sirve para este trayecto, o `null`.
  ///
  /// Con [exacta] se exige el mismo origen y destino (redondeados a 4
  /// decimales, ~11 m). Sin ella basta con que el destino sea el mismo para
  /// alguno: el vehiculo se ha movido un poco, pero la ruta por calles sigue
  /// siendo la correcta y desde luego mejor que la recta.
  static OsrmRoute? _cacheada(LatLng from, LatLng to,
      {required bool exacta, String vehicleType = ''}) {
    final c = _ultima;
    if (c == null) return null;
    if (c.vehtype != vehicleType) return null;
    final edad = DateTime.now().difference(c.cuando);
    final vida = exacta ? _vigeExacta : _vigeAproximada;
    if (edad > vida) return null;
    if (exacta) {
      final mismoOrigen = (c.origen.latitude - from.latitude).abs() < 1e-4 &&
          (c.origen.longitude - from.longitude).abs() < 1e-4;
      final mismoDestino = (c.destino.latitude - to.latitude).abs() < 1e-4 &&
          (c.destino.longitude - to.longitude).abs() < 1e-4;
      return (mismoOrigen && mismoDestino) ? c.ruta : null;
    }
    final cerca = (c.destino.latitude - to.latitude).abs() < _tolanciaDestino &&
        (c.destino.longitude - to.longitude).abs() < _tolanciaDestino;
    return cerca ? c.ruta : null;
  }

  /// Olvida la ruta guardada. Se llama al empezar un viaje nuevo, para no
  /// pintar el trayecto del viaje anterior.
  static void olvidarCache() => _ultima = null;

  static List<Map<String, dynamic>> _pasos(dynamic crudo) {
    if (crudo is! List) return const [];
    final salida = <Map<String, dynamic>>[];
    for (final p in crudo) {
      if (p is Map) salida.add(Map<String, dynamic>.from(p));
    }
    return List<Map<String, dynamic>>.unmodifiable(salida);
  }

  static List<int> _nodos(dynamic crudo) {
    if (crudo is! List) return const [];
    final salida = <int>[];
    for (final n in crudo) {
      if (n is num) salida.add(n.toInt());
    }
    return List<int>.unmodifiable(salida);
  }
}

/// Una ruta guardada con los extremos y el momento en que se calculo.
class _RutaCache {
  final LatLng origen;
  final LatLng destino;
  final OsrmRoute ruta;
  final String vehtype;
  final DateTime cuando;

  _RutaCache({
    required this.origen,
    required this.destino,
    required this.ruta,
    required this.vehtype,
    required this.cuando,
  });
}