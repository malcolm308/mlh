import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../api_config.dart';
import 'api_client.dart';

/// Lugar devuelto por una búsqueda de direcciones
class GeoPlace {
  final String displayName;
  final String? shortLabel;
  final double lat;
  final double lng;

  GeoPlace({
    required this.displayName,
    this.shortLabel,
    required this.lat,
    required this.lng,
  });

  LatLng get point => LatLng(lat, lng);
}

/// Direccion inversa cruda del backend, con la provincia aparte.
class ReverseAddress {
  final String texto;
  final String? provincia;

  const ReverseAddress(this.texto, {this.provincia});
}

/// Servicio de geocodificación basado en backend propio (/geo/buscar).
class GeocodeService {
  static final Map<String, List<GeoPlace>> _cache = {};

  static DateTime _lastRequest = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<void> _pending = Future.value();

  static Future<T> _guarded<T>(Future<T> Function() action) {
    final run = _pending.then((_) async {
      var waitMs = 500 - DateTime.now().difference(_lastRequest).inMilliseconds;
      if (waitMs > 0) await Future<void>.delayed(Duration(milliseconds: waitMs));
      _lastRequest = DateTime.now();
      return action();
    });
    _pending = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<List<GeoPlace>> search(
    String query, {
    LatLng? near,
    int limit = 8,
    String? viewBox,
  }) async {
    final trimmed = query.trim();
    if (trimmed.length < 2) return const [];
    final nearLat = near?.latitude;
    final nearLon = near?.longitude;
    final key =
        '${trimmed.toLowerCase()}|${nearLat ?? ''}|${nearLon ?? ''}|$limit';
    if (_cache.containsKey(key)) return _cache[key]!;

    final tieneKey = ApiConfig.mapTilerApiKey.isNotEmpty;

    List<GeoPlace> backend = const [];
    Object? backendError;
    List<GeoPlace> externos = const [];

    if (tieneKey) {
      // Consulta en paralelo: el backend prioriza calles locales y MapTiler
      // cubre POIs/lugares por nombre ("Hotel Habana Libre", "El Laurel",
      // etc.). No se toca el backend ni sus endpoints.
      await Future.wait([
        () async {
          try {
            backend = await _searchBackend(
              trimmed,
              nearLat: nearLat,
              nearLon: nearLon,
              limit: limit,
            );
          } catch (e) {
            backendError = e;
          }
        }(),
        () async {
          externos = await _searchMapTiler(
            trimmed,
            nearLat: nearLat,
            nearLon: nearLon,
            limit: limit,
          );
        }(),
      ]);
    } else {
      // Sin key de MapTiler en el cliente: consultar backend y Nominatim en
      // paralelo para no perder POIs del mapa (hoteles, restaurantes, etc.).
      await Future.wait([
        () async {
          try {
            backend = await _searchBackend(
              trimmed,
              nearLat: nearLat,
              nearLon: nearLon,
              limit: limit,
            );
          } catch (e) {
            backendError = e;
          }
        }(),
        () async {
          externos = await _searchNominatim(
            trimmed,
            nearLat: nearLat,
            nearLon: nearLon,
            limit: limit,
          );
        }(),
      ]);
    }

    var places = backend;
    final externosUtiles = externos; // MapTiler (con key) o Nominatim (sin key)
    if (externosUtiles.isNotEmpty) {
      final hayMatchExterno =
          externosUtiles.any((e) => _coincideNombre(e, trimmed));
      final priorizarExternos = backend.isEmpty ||
          _pareceBusquedaDeLugar(trimmed) ||
          backendError != null ||
          hayMatchExterno;
      places = priorizarExternos
          ? _mergePlaces(externosUtiles, backend, limit)
          : _mergePlaces(backend, externosUtiles, limit);
    } else {
      places = _mergePlaces(backend, const [], limit);
    }

    // Fallback extra sin key: si aun no hay match util para un POI, reintentar
    // Nominatim (cubre hospitales/restaurantes pintados en OSM).
    if (!tieneKey &&
        (places.isEmpty ||
            (_pareceBusquedaDeLugar(trimmed) &&
                !places.any((p) => _coincideNombre(p, trimmed))))) {
      final osm = await _searchNominatim(
        trimmed,
        nearLat: nearLat,
        nearLon: nearLon,
        limit: limit,
      );
      if (osm.isNotEmpty) {
        places = _mergePlaces(osm, places, limit);
      }
    }

    final err = backendError;
    if (places.isEmpty && err != null) {
      if (err is GeocodeException) throw err;
      throw GeocodeException('No se pudo consultar el servidor: $err');
    }

    _cache[key] = places;
    return places;
  }

  /// Heurística barata: nombres con varias palabras o palabras típicas de
  /// lugar suelen ser POIs, no calles.
  static bool _pareceBusquedaDeLugar(String q) {
    final lower = q.toLowerCase();
    const pistas = [
      'hotel',
      'restaurante',
      'bar',
      'cafeteria',
      'cafe',
      'hospital',
      'clinica',
      'parque',
      'escuela',
      'universidad',
      'tienda',
      'mercado',
      'aeropuerto',
      'terminal',
      'museo',
      'habana libre',
    ];
    if (pistas.any(lower.contains)) return true;
    return q.trim().split(RegExp(r'\s+')).length >= 3;
  }

  /// `true` cuando el resultado externo coincide claramente con lo buscado.
  /// Evita que POIs como "El Laurel" queden enterrados bajo resultados de
  /// calles del backend.
  static bool _coincideNombre(GeoPlace p, String query) {
    final q = query.toLowerCase().trim();
    if (q.length < 3) return false;
    final name = p.displayName.toLowerCase();
    final short = (p.shortLabel ?? '').toLowerCase();
    if (name.contains(q) || short.contains(q)) return true;
    final tokens = q.split(RegExp(r'\s+')).where((t) => t.length >= 3).toList();
    if (tokens.isEmpty) return false;
    final hits = tokens.where((t) => name.contains(t) || short.contains(t)).length;
    return hits >= tokens.length && hits >= 1;
  }

  static Future<List<GeoPlace>> _searchBackend(
    String trimmed, {
    double? nearLat,
    double? nearLon,
    required int limit,
  }) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}/geo/buscar').replace(
      queryParameters: {
        'q': trimmed,
        if (nearLat != null) 'lat': nearLat.toString(),
        if (nearLon != null) 'lon': nearLon.toString(),
        'limit': limit.toString(),
      },
    );

    try {
      final resp = await http
          .get(uri, headers: {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) return const [];
      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      if (json['ok'] != true) return const [];
      final resultados = json['resultados'] as List? ?? const [];
      final places = <GeoPlace>[];
      for (final r in resultados) {
        if (r is! Map) continue;
        final latv = (r['lat'] as num?)?.toDouble();
        final lngv = (r['lng'] as num?)?.toDouble();
        if (latv == null || lngv == null) continue;
        final shortRaw = (r['short_label'] ?? '').toString().trim();
        final displayRaw = (r['display_name'] ?? '').toString().trim();
        final display = displayRaw.isNotEmpty ? displayRaw : shortRaw;
        final short = shortRaw.isNotEmpty ? shortRaw : display;
        if (display.isEmpty) continue;
        places.add(GeoPlace(
          lat: latv,
          lng: lngv,
          displayName: display,
          shortLabel: short,
        ));
      }
      return places;
    } catch (e) {
      // Si el backend falla, el caller puede usar el fallback externo.
      throw GeocodeException('No se pudo consultar el servidor: $e');
    }
  }

  static Future<List<GeoPlace>> _searchMapTiler(
    String trimmed, {
    double? nearLat,
    double? nearLon,
    required int limit,
  }) async {
    final key = ApiConfig.mapTilerApiKey;
    if (key.isEmpty) return const [];
    final params = <String, String>{
      'key': key,
      'limit': '$limit',
      'language': 'es',
      'country': 'cu',
      'types': 'poi,address,place,street',
    };
    if (nearLon != null && nearLat != null) {
      params['proximity'] = '$nearLon,$nearLat';
    }
    final uri = Uri.https('api.maptiler.com', '/geocoding/$trimmed.json', params);
    try {
      final resp = await http
          .get(uri, headers: {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return const [];
      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      final features = json['features'] as List? ?? const [];
      final places = <GeoPlace>[];
      for (final f in features) {
        if (f is! Map) continue;
        final center = f['center'];
        if (center is! List || center.length < 2) continue;
        final lngv = (center[0] as num?)?.toDouble();
        final latv = (center[1] as num?)?.toDouble();
        if (latv == null || lngv == null) continue;
        final display = (f['place_name'] ?? f['text'] ?? '').toString().trim();
        final short = (f['text'] ?? display).toString().trim();
        if (display.isEmpty) continue;
        places.add(GeoPlace(
          lat: latv,
          lng: lngv,
          displayName: display,
          shortLabel: short.isEmpty ? display : short,
        ));
      }
      return places;
    } catch (_) {
      return const [];
    }
  }

  /// Fallback de busqueda sin API key: Nominatim (OSM).
  ///
  /// Cubre POIs y direcciones en Cuba (dentro y fuera de La Habana). Se usa
  /// solo cuando el backend/MapTiler no dieron resultados utiles.
  static Future<List<GeoPlace>> _searchNominatim(
    String trimmed, {
    double? nearLat,
    double? nearLon,
    required int limit,
  }) async {
    try {
      final params = <String, String>{
        'q': trimmed,
        'format': 'jsonv2',
        'addressdetails': '1',
        'limit': '$limit',
        'countrycodes': 'cu',
        'accept-language': 'es',
      };
      // Sesgo alrededor del usuario sin limitar (no es un bounding box estricto).
      if (nearLat != null && nearLon != null) {
        final d = 0.45; // ~50km
        params['viewbox'] =
            '${nearLon - d},${nearLat + d},${nearLon + d},${nearLat - d}';
        params['bounded'] = '0';
      }
      final uri = Uri.https('nominatim.openstreetmap.org', '/search', params);
      final resp = await _guarded(() => http
          .get(uri, headers: {
            'Accept': 'application/json',
            'User-Agent': 'RapiTaxi/1.0 (contact: soporte@rapitaxi.cu)',
          })
          .timeout(const Duration(seconds: 10)));
      if (resp.statusCode != 200) return const [];
      final data = jsonDecode(resp.body);
      if (data is! List) return const [];
      final places = <GeoPlace>[];
      for (final it in data) {
        if (it is! Map) continue;
        final latv = double.tryParse('${it['lat'] ?? ''}');
        final lngv = double.tryParse('${it['lon'] ?? ''}');
        if (latv == null || lngv == null) continue;
        final display = (it['display_name'] ?? '').toString().trim();
        if (display.isEmpty) continue;
        final addr = it['address'];
        String short = (it['name'] ?? '').toString().trim();
        if (short.isEmpty && addr is Map) {
          short = (addr['amenity'] ??
                  addr['tourism'] ??
                  addr['shop'] ??
                  addr['road'] ??
                  addr['neighbourhood'] ??
                  '')
              .toString()
              .trim();
        }
        places.add(GeoPlace(
          lat: latv,
          lng: lngv,
          displayName: display,
          shortLabel: short.isEmpty ? display : short,
        ));
      }
      return places;
    } catch (_) {
      return const [];
    }
  }

  static List<GeoPlace> _mergePlaces(
    List<GeoPlace> primary,
    List<GeoPlace> secondary,
    int limit,
  ) {
    final out = <GeoPlace>[...primary];
    for (final p in secondary) {
      final yaEsta = out.any((e) {
        final cerca = (e.lat - p.lat).abs() < 0.0005 &&
            (e.lng - p.lng).abs() < 0.0005;
        final mismoNombre = e.displayName.toLowerCase().trim() ==
            p.displayName.toLowerCase().trim();
        return cerca || mismoNombre;
      });
      if (!yaEsta) out.add(p);
      if (out.length >= limit) break;
    }
    return out.take(limit).toList();
  }

  static Future<ReverseAddress?> reverse(LatLng p) async {
    try {
      final res = await _guarded(
        () => ApiClient.get('/geo/direccion?lat=${p.latitude}&lon=${p.longitude}'),
      );
      if (res is! Map<String, dynamic>) return null;
      if (res['ok'] != true) return null;
      final texto = res['texto']?.toString() ?? res['calle']?.toString();
      if (texto == null || texto.isEmpty) return null;
      final provincia = res['provincia']?.toString().trim();
      return ReverseAddress(
        texto,
        provincia: (provincia == null || provincia.isEmpty) ? null : provincia,
      );
    } on ApiException {
      return null;
    }
  }
}

/// Error de red al consultar el backend de geocodificacion.
class GeocodeException implements Exception {
  final String message;
  GeocodeException(this.message);
  @override
  String toString() => message;
}
