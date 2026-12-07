import 'dart:async';
import 'dart:math' show Point;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel, rootBundle;
import 'package:latlong2/latlong.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as mlib;

import '../api_config.dart';

/// Un punto que se dibuja encima del mapa.
///
/// Los marcadores de color (recogida, destino, vehiculo, mi ubicacion) se
/// pintan como circulos con borde blanco mediante una `CircleLayer` del estilo.
class MapPin {
  final LatLng point;
  final Color color;

  /// Radio en pixeles en pantalla.
  final double radius;

  /// Radio del halo translucido. `0` para no dibujarlo.
  final double haloRadius;
  final Color haloColor;

  const MapPin(
    this.point, {
    required this.color,
    this.radius = 19,
    this.haloRadius = 0,
    this.haloColor = const Color(0x2E007AFF),
  });
}

/// Nombres que el mapa dibuja bajo el rayo (centro de la vista).
///
/// [poi] es un lugar con nombre propio (hotel, restaurante, parque...). La
/// [etiqueta] es cualquier nombre aceptable —incluidas calles— y solo se usa
/// como respaldo cuando el geocodificador inverso no devuelve nada.
class NombreMapa {
  final String? poi;
  final String? etiqueta;

  const NombreMapa({this.poi, this.etiqueta});

  bool get vacio => poi == null && etiqueta == null;
}

/// Tipos administrativos que no sirven como punto de recogida/destino:
/// congelar "La Habana" o "Cuba" como direccion no ayuda a nadie.
const Set<String> _tiposNoPoi = {
  'country', 'state', 'province', 'region', 'county', 'city', 'town',
  'village', 'municipality', 'suburb', 'neighbourhood', 'quarter',
  'locality', 'island', 'water', 'ocean', 'sea', 'river', 'lake',
};

/// Clases de via: su etiqueta es el nombre de la calle, no un POI. Para esos
/// puntos se prefiere la direccion completa del geocodificador inverso.
const Set<String> _clasesVia = {
  'street', 'road', 'highway', 'motorway', 'trunk', 'primary', 'secondary',
  'tertiary', 'residential', 'service', 'living_street', 'pedestrian',
  'footway', 'path', 'track', 'unclassified',
};

String? _textoDeProps(Map props, List<String> claves) {
  for (final clave in claves) {
    final valor = props[clave];
    if (valor == null) continue;
    final texto = valor.toString().trim();
    if (texto.isNotEmpty) return texto;
  }
  return null;
}

/// Nombre propio del POI, o `null` si la feature es una via o una etiqueta
/// administrativa.
String? _nombrePoi(Map f) {
  final props = f['properties'];
  if (props is! Map) return null;
  final tipo =
      (props['type'] ?? props['class'] ?? '').toString().toLowerCase();
  if (_tiposNoPoi.contains(tipo) || _clasesVia.contains(tipo)) return null;
  return _textoDeProps(
      props, const ['name:es', 'name_es', 'name', 'name:latin']);
}

/// Cualquier nombre aceptable, incluida una via con su portal.
String? _etiquetaMapa(Map f) {
  final props = f['properties'];
  if (props is! Map) return null;
  final tipo =
      (props['type'] ?? props['class'] ?? '').toString().toLowerCase();
  if (_tiposNoPoi.contains(tipo)) return null;
  final nombre = _textoDeProps(
      props, const ['name:es', 'name_es', 'name', 'name:latin']);
  if (nombre != null) return nombre;
  final calle = _textoDeProps(props, const ['street']);
  if (calle == null) return null;
  final numero = _textoDeProps(props, const ['housenumber']);
  return numero == null ? calle : '$calle $numero';
}

LatLng? _puntoDeFeature(Map f) {
  final geom = f['geometry'];
  if (geom is! Map) return null;
  if ((geom['type'] ?? '').toString() != 'Point') return null;
  final coords = geom['coordinates'];
  if (coords is! List || coords.length < 2) return null;
  final lng = (coords[0] as num?)?.toDouble();
  final lat = (coords[1] as num?)?.toDouble();
  if (lat == null || lng == null) return null;
  if (lat.abs() > 90 || lng.abs() > 180) return null;
  return LatLng(lat, lng);
}

double _distancia2(LatLng a, LatLng b) {
  final dLat = a.latitude - b.latitude;
  final dLng = a.longitude - b.longitude;
  return dLat * dLat + dLng * dLng;
}

/// Extrae el POI mas cercano a [centro] y la primera etiqueta aceptable.
NombreMapa _nombresDeFeatures(List features, LatLng? centro) {
  String? poi;
  double? mejor;
  String? etiqueta;
  for (final f in features) {
    if (f is! Map) continue;
    etiqueta ??= _etiquetaMapa(f);
    final nombre = _nombrePoi(f);
    if (nombre == null) continue;
    final punto = _puntoDeFeature(f);
    if (punto != null && centro != null) {
      final d = _distancia2(punto, centro);
      if (mejor == null || d < mejor) {
        mejor = d;
        poi = nombre;
      }
    } else {
      poi ??= nombre;
    }
  }
  return NombreMapa(poi: poi, etiqueta: etiqueta ?? poi);
}

/// Fotograma pendiente de la vista 3D (ver [ClientMapController.animar3D]).
class _Peticion3D {
  final LatLng destino;
  final double rumbo;
  final double zoom;
  final double tilt;
  final int durationMs;

  const _Peticion3D(
    this.destino,
    this.rumbo, {
    required this.zoom,
    required this.tilt,
    required this.durationMs,
  });
}

/// Envoltorio de la camara que usan las pantallas.
///
/// Sustituye a `MapController` de `flutter_map`. Se expone con los mismos
/// metodos que usaba el cliente (`move`, `fitPoints`, `contains`, `zoom`,
/// `center`) para que las pantallas cambien lo minimo.
class ClientMapController {
  mlib.MapLibreMapController? _ctl;
  double _zoom = ApiConfig.defaultZoom;
  LatLng? _center;

  /// Peticion de vista 3D que llego mientras otra animacion estaba en vuelo.
  ///
  /// MapLibre no tolera dos `animateCamera` solapadas sobre el mismo mapa:
  /// la segunda puede dejar el PlatformView a medio redimensionar y tumbar la
  /// app. Se guarda solo la ultima (la posicion mas reciente) y se lanza al
  /// terminar la actual.
  _Peticion3D? _anim3DPendiente;
  bool _animando3D = false;

  /// Ventana durante la cual se ignoran los gestos, para que el `onCameraMove`
  /// que provoca un `moveCamera` propio no se confunda con un arrastre.
  DateTime _ignorarGestosHasta = DateTime.fromMillisecondsSinceEpoch(0);

  bool get listo => _ctl != null;

  double get zoom => _zoom;

  LatLng? get center => _center;

  /// `true` mientras un movimiento pedido por la propia pantalla este en curso.
  ///
  /// MapLibre 0.27.1 no expone ningun callback de "el usuario ha empezado a
  /// tocar el mapa" (`onCameraMoveStarted` no existe), asi que se distingue por
  /// tiempo: los `onCameraMove` de un `moveCamera` sin animacion llegan de
  /// inmediato, mientras que los de un arrastre se reparten en el tiempo.
  bool get enMovimientoPropio =>
      DateTime.now().isBefore(_ignorarGestosHasta);

  void _anotarCamara(mlib.CameraPosition cam) {
    _zoom = cam.zoom;
    _center = LatLng(cam.target.latitude, cam.target.longitude);
  }

  /// Tamano en pixeles de la vista del mapa.
  ///
  /// Lo actualiza el widget en cada layout. Es lo que permite preguntar por lo
  /// que hay bajo el rayo: el centro de la vista.
  Size? _tamanoPx;

  /// Nombres que el mapa dibuja bajo el rayo.
  ///
  /// La seleccion del pasajero es el rayo, no un toque: se consulta el centro
  /// de la vista. Primero se busca un POI (hotel, restaurante...) y, si no hay,
  /// cualquier etiqueta aceptable (una calle) como respaldo cuando el
  /// geocodificador inverso no devuelve direccion.
  Future<NombreMapa> nombresBajoElRayo() async {
    final ctl = _ctl;
    final tam = _tamanoPx;
    if (ctl == null || tam == null || tam.isEmpty) return const NombreMapa();
    final centroPx = Point<double>(tam.width / 2, tam.height / 2);
    final centroGeo = _center;
    try {
      final features =
          await ctl.queryRenderedFeatures(centroPx, const [], null);
      final encontrados = _nombresDeFeatures(features, centroGeo);
      if (!encontrados.vacio) return encontrados;

      // La etiqueta puede estar desplazada unos pixeles por colision. Se
      // ensancha la consulta a un cuadrado pequeño alrededor del rayo.
      final rect = Rect.fromCenter(
        center: Offset(centroPx.x, centroPx.y),
        width: 40,
        height: 40,
      );
      final alrededor =
          await ctl.queryRenderedFeaturesInRect(rect, const [], null);
      return _nombresDeFeatures(alrededor, centroGeo);
    } catch (_) {
      // Sin estilo listo no se puede consultar; el llamador usa la direccion
      // inversa como siempre.
      return const NombreMapa();
    }
  }

  /// Centra la camara en [p] con el zoom indicado.
  void move(LatLng p, double zoom) {
    final ctl = _ctl;
    if (ctl == null) return;
    // Se anota de inmediato: la pantalla puede leer `center` justo despues de
    // pedir el movimiento, antes de que llegue el primer `onCameraMove`.
    _center = p;
    _zoom = zoom;
    _ignorarGestosHasta = DateTime.now().add(const Duration(milliseconds: 400));
    ctl.moveCamera(
      mlib.CameraUpdate.newCameraPosition(
        mlib.CameraPosition(target: _ml(p), zoom: zoom),
      ),
    );
  }

  /// Encuadra todos los puntos con el margen indicado.
  void fitPoints(
    List<LatLng> puntos, {
    EdgeInsets padding = const EdgeInsets.fromLTRB(40, 80, 40, 140),
    double maxZoom = ApiConfig.defaultZoom,
  }) {
    final ctl = _ctl;
    if (ctl == null || puntos.length < 2) return;
    final sur = puntos.reduce(
      (a, b) => LatLng(
        a.latitude < b.latitude ? a.latitude : b.latitude,
        a.longitude < b.longitude ? a.longitude : b.longitude,
      ),
    );
    final norte = puntos.reduce(
      (a, b) => LatLng(
        a.latitude > b.latitude ? a.latitude : b.latitude,
        a.longitude > b.longitude ? a.longitude : b.longitude,
      ),
    );
    _ignorarGestosHasta = DateTime.now().add(const Duration(milliseconds: 400));
    ctl.moveCamera(
      mlib.CameraUpdate.newLatLngBounds(
        mlib.LatLngBounds(southwest: _ml(sur), northeast: _ml(norte)),
        left: padding.left.toDouble(),
        top: padding.top.toDouble(),
        right: padding.right.toDouble(),
        bottom: padding.bottom.toDouble(),
      ),
    );
  }

  /// `true` si [p] cae dentro de la region visible.
  Future<bool> contains(LatLng p) async {
    final ctl = _ctl;
    if (ctl == null) return true;
    try {
      return (await ctl.getVisibleRegion()).contains(_ml(p));
    } catch (_) {
      return true;
    }
  }

  /// Anima la camara al estilo "vista 3D": target en el vehiculo, bearing con
  /// su rumbo, tilt fijo y zoom cerca. Es la emulacion en el cliente de la
  /// camara de navegacion del chofer.
  ///
  /// La animacion va con [duration] para que no sea un salto seco, y mientras
  /// corre se ignora el `onCameraMove` que provoca del propio movimiento
  /// (misma ventana que usa `move`), de modo que la pantalla no confunda el
  /// seguimiento automatico con un arrastre del usuario.
  Future<void> animar3D(LatLng destino, double rumbo,
      {double zoom = 16.0,
      double tilt = 50.0,
      int durationMs = 1000}) async {
    final ctl = _ctl;
    if (ctl == null) return;
    if (_animando3D) {
      // Ya hay una animacion en marcha: solo se recuerda la ultima peticion.
      _anim3DPendiente = _Peticion3D(
        destino,
        rumbo,
        zoom: zoom,
        tilt: tilt,
        durationMs: durationMs,
      );
      return;
    }
    _animando3D = true;
    _ignorarGestosHasta =
        DateTime.now().add(Duration(milliseconds: durationMs + 200));
    try {
      await ctl.animateCamera(
        mlib.CameraUpdate.newCameraPosition(
          mlib.CameraPosition(
            target: _ml(destino),
            zoom: zoom,
            bearing: rumbo % 360,
            tilt: tilt,
          ),
        ),
        duration: Duration(milliseconds: durationMs),
      );
    } catch (_) {
      // Un fallo de animacion no debe tumbar el seguimiento.
    } finally {
      _animando3D = false;
    }
    final siguiente = _anim3DPendiente;
    _anim3DPendiente = null;
    if (siguiente != null && _ctl != null) {
      await animar3D(
        siguiente.destino,
        siguiente.rumbo,
        zoom: siguiente.zoom,
        tilt: siguiente.tilt,
        durationMs: siguiente.durationMs,
      );
    }
  }

  void dispose() {
    _anim3DPendiente = null;
    _animando3D = false;
    _ctl = null;
  }

  static mlib.LatLng _ml(LatLng p) => mlib.LatLng(p.latitude, p.longitude);
}

/// Mapa del cliente sobre MapLibre, con teselas vectoriales servidas por Martin.
///
/// A diferencia de `flutter_map`, aqui no hay widgets `Marker` ni `Polyline`:
/// maplibre_gl 0.27.1 los elimino. Todo se pinta con fuentes GeoJSON y capas
/// del estilo (`addGeoJsonSource` + `addLineLayer` / `addCircleLayer`), que es
/// el mismo patron que usa la app del chofer.
class ClientMapView extends StatefulWidget {
  final ClientMapController controller;

  final LatLng initialCenter;
  final double initialZoom;
  final double minZoom;
  final double maxZoom;

  /// Trazado a pintar. Si tiene menos de dos puntos se usa [straightLine].
  final List<LatLng> route;

  /// Recta entre origen y destino, usada mientras no hay trazado de carretera.
  final List<LatLng> straightLine;

  final Color routeColor;
  final Color routeHaloColor;
  final double routeWidth;
  final Color straightColor;

  final List<MapPin> pins;
  final Color haloColor;

  /// Puntos que llevan el marcador 3D "rayo" (recogida y destino ya fijados).
  ///
  /// Se pintan como una capa de simbolos con la imagen
  /// `assets/icons/rayo_3d.png`, anclada por la punta inferior.
  final List<LatLng> rayoPins;

  /// Tap en una zona sin pin.
  ///
  /// El toque no sirve para elegir puntos: la seleccion del pasajero es el
  /// rayo. Se usa solo para avisar a la pantalla (p. ej. salir del seguimiento
  /// del vehiculo).
  final void Function(LatLng point)? onTap;

  /// El usuario ha tocado o arrastrado el mapa.
  final VoidCallback? onGesture;

  /// La cámara se ha detenido (fin de arrastre o de animación).
  final VoidCallback? onCameraIdle;

  /// La cámara se ha movido (arrastre del usuario o animación propia).
  ///
  /// Se usa para reiniciar la espera de 2 s que dispara la geocodificación
  /// inversa del centro del mapa.
  final VoidCallback? onCameraMove;

  const ClientMapView({
    super.key,
    required this.controller,
    required this.initialCenter,
    required this.initialZoom,
    required this.minZoom,
    required this.maxZoom,
    this.route = const [],
    this.straightLine = const [],
    this.routeColor = const Color(0xFF007AFF),
    this.routeHaloColor = const Color(0xE6FFFFFF),
    this.routeWidth = 4,
    this.straightColor = const Color(0x66000000),
    this.pins = const [],
    this.haloColor = const Color(0x2E007AFF),
    this.rayoPins = const [],
    this.onTap,
    this.onGesture,
    this.onCameraIdle,
    this.onCameraMove,
  });

  @override
  State<ClientMapView> createState() => _ClientMapViewState();
}

class _ClientMapViewState extends State<ClientMapView> {
  static const _srcRuta = 'cliente-ruta';
  static const _layerRutaHalo = 'cliente-ruta-halo';
  static const _layerRuta = 'cliente-ruta-linea';
  static const _srcRecta = 'cliente-recta';
  static const _layerRecta = 'cliente-recta-linea';
  static const _srcPins = 'cliente-pins';
  static const _layerPins = 'cliente-pins-circulo';
  static const _srcPinsHalo = 'cliente-pins-halo';
  static const _layerPinsHalo = 'cliente-pins-halo-circulo';
  static const _srcRayos = 'cliente-rayos';
  static const _layerRayos = 'cliente-rayos-simbolo';
  static const _rayoImagen = 'rayo_pin';

  /// Capas de rotulos bajo las que puede ir la ruta, en orden de preferencia.
  ///
  /// El estilo propio de Martin usa `nombres-carretera`; MapTiler basic-v2 usa
  /// `Road labels`. Se elige una u otra segun lo que traiga el estilo cargado:
  /// pasar un `belowLayerId` inexistente puede impedir que se cree la capa.
  static const List<String> _posiblesDebajo = [
    'nombres-carretera',
    'Road labels',
  ];

  bool _estiloListo = false;

  /// Estilo resuelto para el mapa: la URL por defecto o el JSON plano sin
  /// edificios en 3D. Se llena en `_cargarEstiloMapa` y alimenta el primer
  /// frame del mapa.
  String? _estiloMapa;

  /// Reintentos de carga del mapa.
  ///
  /// Render duerme el servidor de tiles cuando no hay trafico y el primer
  /// arranque puede tardar mas de 30 s. MapLibre no reintenta solo: si el
  /// estilo no llega, el mapa se queda en blanco hasta reabrir la app. Aqui se
  /// recrea el mapa cada [ _esperaMapa ] mientras el estilo no este listo.
  int _intentoMapa = 0;
  Timer? _temporizadorMapa;

  static const int _maxIntentosMapa = 4;
  static const Duration _esperaMapa = Duration(seconds: 25);

  /// Carga el estilo una sola vez: con API Key de MapTiler descarga el JSON
  /// Streets-V2 y le quita la capa de edificios en 3D; sin key devuelve la URL
  /// por defecto. Si el estilo viene en JSON se recarga el mapa con esa clave
  /// para que MapLibre lo monte en vez del que llega por URL.
  Future<void> _cargarEstiloMapa() async {
    final estilo = await ApiConfig.resolverEstiloMapa();
    if (!mounted) return;
    final esUrl =
        estilo.startsWith('http://') || estilo.startsWith('https://');
    setState(() {
      _estiloMapa = estilo;
      if (!esUrl) _intentoMapa++;
    });
  }

  void _programarReintentoMapa() {
    _temporizadorMapa?.cancel();
    _temporizadorMapa = Timer(_esperaMapa, () {
      if (!mounted || _estiloListo || _intentoMapa >= _maxIntentosMapa) {
        return;
      }
      debugPrint('[Mapa] el estilo no cargo: reintento ${_intentoMapa + 1}');
      setState(() => _intentoMapa++);
      _programarReintentoMapa();
    });
  }

  /// La imagen del rayo ya se registro en el estilo del mapa.
  bool _rayoImagenLista = false;

  /// La fuente y la capa de simbolos del rayo ya existen.
  bool _rayosCreados = false;

  @override
  void initState() {
    super.initState();
    widget.controller._ctl = null;
    _programarReintentoMapa();
    unawaited(_cargarEstiloMapa());
  }

  @override
  void didUpdateWidget(ClientMapView old) {
    super.didUpdateWidget(old);
    if (!_estiloListo) return;
    unawaited(_pintarRuta());
    unawaited(_pintarPins());
    unawaited(_pintarRayos());
  }

  @override
  void dispose() {
    _temporizadorMapa?.cancel();
    widget.controller.dispose();
    super.dispose();
  }

  Map<String, dynamic> _geojsonLinea(List<LatLng> pts) => {
        'type': 'Feature',
        'properties': {},
        'geometry': {
          'type': 'LineString',
          'coordinates': [
            for (final p in pts) [p.longitude, p.latitude]
          ],
        },
      };

  /// Vacia en una unica cordenada no es valido en GeoJSON, asi que se degrada
  /// a la misma cordenada repetida. La capa queda sin pintar, que es lo que se
  /// busca cuando aun no hay trazado.
  Map<String, dynamic> _geojsonLineaSegura(List<LatLng> pts) {
    final seguras = pts.length >= 2 ? pts : const <LatLng>[];
    return _geojsonLinea(seguras);
  }

  Map<String, dynamic> _geojsonPins() => {
        'type': 'FeatureCollection',
        'features': [
          for (final pin in widget.pins)
            {
              'type': 'Feature',
              'properties': {
                'color': _hex(pin.color.withValues(alpha: 1)),
                'radio': pin.radius,
              },
              'geometry': {
                'type': 'Point',
                'coordinates': [pin.point.longitude, pin.point.latitude],
              },
            }
        ],
      };

  Map<String, dynamic> _geojsonHalos() => {
        'type': 'FeatureCollection',
        'features': [
          for (final pin in widget.pins)
            if (pin.haloRadius > 0)
              {
                'type': 'Feature',
                'properties': {
                  'color': _hex(pin.haloColor),
                  'radio': pin.haloRadius,
                },
                'geometry': {
                  'type': 'Point',
                  'coordinates': [pin.point.longitude, pin.point.latitude],
                },
              }
        ],
      };

  Map<String, dynamic> _geojsonRayos() => {
        'type': 'FeatureCollection',
        'features': [
          for (final punto in widget.rayoPins)
            {
              'type': 'Feature',
              'properties': const <String, dynamic>{},
              'geometry': {
                'type': 'Point',
                'coordinates': [punto.longitude, punto.latitude],
              },
            }
        ],
      };

  /// Convierte un `Color` a `#rrggbb`, que es lo que espera MapLibre.
  static String _hex(Color c) =>
      '#${(c.r * 255).round().toRadixString(16).padLeft(2, '0')}'
          '${(c.g * 255).round().toRadixString(16).padLeft(2, '0')}'
          '${(c.b * 255).round().toRadixString(16).padLeft(2, '0')}';

  /// Se invoca cuando el estilo finishes de cargar. MapLibre lo llama sin
  /// argumentos, asi que el controlador se toma del que guardo `onMapCreated`.
  Future<void> _onStyleLoaded() async {
    _temporizadorMapa?.cancel();
    _estiloListo = true;
    _rayoImagenLista = false;
    _rayosCreados = false;
    try {
      await _pintarRuta(crearCapas: true);
      await _pintarPins(crearCapas: true);
      await _pintarRayos(crearCapas: true);
    } catch (e) {
      debugPrint('Mapa del cliente: no se pudieron crear las capas: $e');
    }
  }

  /// Capa de rotulos bajo la que va la ruta, segun el estilo cargado.
  ///
  /// Devuelve `null` si el estilo no tiene ninguna de [_posiblesDebajo]: en
  /// ese caso MapLibre apila la ruta encima, que se ve igual pero no rompe la
  /// creacion de la capa por un id inexistente.
  Future<String?> _debajoDeEtiquetas(mlib.MapLibreMapController ctl) async {
    try {
      final capas = await ctl.getLayerIds();
      for (final id in _posiblesDebajo) {
        if (capas.contains(id)) return id;
      }
    } catch (_) {
      // El estilo pudo recargarse mientras se consultaba; se sigue sin capa.
    }
    return null;
  }

  Future<void> _pintarRuta({bool crearCapas = false}) async {
    final ctl = widget.controller._ctl;
    if (ctl == null) return;

    if (crearCapas) {
      final debajo = await _debajoDeEtiquetas(ctl);
      await ctl.addGeoJsonSource(_srcRuta, _geojsonLineaSegura(const []));
      // Halo blanco: separa la ruta de las aceras, que tambien son blancas.
      // Va mas ancho que el azul y crece con el zoom, igual que el trazo azul.
      await ctl.addLineLayer(
        _srcRuta,
        _layerRutaHalo,
        mlib.LineLayerProperties(
          lineColor: _hex(widget.routeHaloColor),
          lineWidth: _grosor(widget.routeWidth + 4),
          lineOpacity: 1,
          lineJoin: 'round',
          lineCap: 'round',
        ),
        belowLayerId: debajo,
      );
      await ctl.addLineLayer(
        _srcRuta,
        _layerRuta,
        mlib.LineLayerProperties(
          lineColor: _hex(widget.routeColor),
          lineWidth: _grosor(widget.routeWidth),
          lineOpacity: 1,
          lineJoin: 'round',
          lineCap: 'round',
        ),
        belowLayerId: debajo,
      );

      // La recta es PROVISIONAL, mientras OSRM no responde: azul muy sutil y
      // PUNTEADA, para que nadie la confunda con la ruta real ni con la
      // recta negra que era antes.
      await ctl.addGeoJsonSource(_srcRecta, _geojsonLineaSegura(const []));
      await ctl.addLineLayer(
        _srcRecta,
        _layerRecta,
        mlib.LineLayerProperties(
          lineColor: _hex(widget.straightColor),
          lineWidth: _grosor(widget.routeWidth - 1),
          lineOpacity: 0.55,
          lineJoin: 'round',
          lineCap: 'round',
          lineDasharray: const [2.0, 2.5],
        ),
        belowLayerId: _layerRutaHalo,
      );
      return;
    }

    // El trazado de carretera tiene prioridad; la recta solo aparece si aun no
    // hay ninguno, para no dibujar las dos cosas encima.
    final hayRuta = widget.route.length >= 2;
    final hayRecta = !hayRuta && widget.straightLine.length >= 2;

    await ctl.setGeoJsonSource(
      _srcRuta,
      _geojsonLineaSegura(hayRuta ? widget.route : const []),
    );
    await ctl.setGeoJsonSource(
      _srcRecta,
      _geojsonLineaSegura(hayRecta ? widget.straightLine : const []),
    );
  }

  Future<void> _pintarPins({bool crearCapas = false}) async {
    final ctl = widget.controller._ctl;
    if (ctl == null) return;

    if (crearCapas) {
      await ctl.addGeoJsonSource(_srcPinsHalo, _geojsonHalos());
      await ctl.addCircleLayer(
        _srcPinsHalo,
        _layerPinsHalo,
        mlib.CircleLayerProperties(
          circleColor: ['get', 'color'],
          circleRadius: ['get', 'radio'],
          circleStrokeColor: 'rgba(0,0,0,0)',
          circleStrokeWidth: 0,
        ),
        belowLayerId: _layerRutaHalo,
      );

      await ctl.addGeoJsonSource(_srcPins, _geojsonPins());
      await ctl.addCircleLayer(
        _srcPins,
        _layerPins,
        mlib.CircleLayerProperties(
          circleColor: ['get', 'color'],
          circleRadius: ['get', 'radio'],
          // Borde blanco: es lo que hacia el marcador con `Container`.
          // Reducido un 25 % (era 3) junto con el radio del punto.
          circleStrokeColor: '#ffffff',
          circleStrokeWidth: 2.5,
        ),
        belowLayerId: _layerRuta,
      );
      return;
    }

    await ctl.setGeoJsonSource(_srcPins, _geojsonPins());
    await ctl.setGeoJsonSource(_srcPinsHalo, _geojsonHalos());
  }

  /// Pinta el marcador 3D "rayo" en los puntos ya fijados (recogida/destino).
  ///
  /// La imagen se registra una sola vez por estilo y la punta del PNG coincide
  /// con el centro-abajo del lienzo, por eso `iconAnchor: bottom` la deja
  /// exactamente sobre la coordenada.
  Future<void> _pintarRayos({bool crearCapas = false}) async {
    final ctl = widget.controller._ctl;
    if (ctl == null) return;

    if (crearCapas) {
      if (!_rayoImagenLista) {
        final data = await rootBundle.load('assets/icons/rayo_3d.png');
        await ctl.addImage(_rayoImagen, data.buffer.asUint8List());
        _rayoImagenLista = true;
      }
      if (!_rayosCreados) {
        await ctl.addGeoJsonSource(_srcRayos, _geojsonRayos());
        await ctl.addSymbolLayer(
          _srcRayos,
          _layerRayos,
          mlib.SymbolLayerProperties(
            iconImage: _rayoImagen,
            iconAnchor: 'bottom',
            iconSize: 0.25,
            iconAllowOverlap: true,
            iconIgnorePlacement: true,
          ),
        );
        _rayosCreados = true;
      }
      return;
    }

    if (!_rayosCreados) return;
    await ctl.setGeoJsonSource(_srcRayos, _geojsonRayos());
  }

  /// El grosor sigue al zoom para que la calle pintada se vea entera igual que
  /// en la app del chofer, en vez de quedarse en una raya al acercarse.
  static List<dynamic> _grosor(double anchoPx) => [
        'interpolate',
        ['exponential', 1.6],
        ['zoom'],
        12,
        anchoPx,
        14,
        anchoPx * 1.5,
        16,
        anchoPx * 2.0,
        18,
        anchoPx * 2.75,
      ];

  /// Coloca el pin en el punto tocado del mapa.
  ///
  /// MapLibre 0.27.1 no expone `project()`, asi que no se pueden superponer
  /// widgets sobre el mapa: toda la interaccion del toque se resuelve aqui.
  ///
  /// El toque NO elige POIs: la seleccion del pasajero es el rayo que se mueve
  /// con el mapa. Aqui solo se avisa de la coordenada tocada para que la
  /// pantalla pueda reaccionar (por ejemplo, salir del seguimiento del viaje).
  void _gestionarTap(mlib.LatLng punto) {
    widget.onTap?.call(LatLng(punto.latitude, punto.longitude));
  }

  /// Ajusta el motor para el paneo/zoom.
  ///
  /// Solo se sube el objetivo de refresco a 60 fps y se aplica en nativo una
  /// cache ambiental mayor (512 MB), que EVITA volver a descargar teselas ya
  /// vistas. No se tocan las descargas simultaneas ni la precarga: se dejan
  /// los valores por defecto de MapLibre para no gastar peticiones de mas.
  Future<void> _configurarRendimiento(mlib.MapLibreMapController ctl) async {
    try {
      await ctl.setMaximumFps(60);
    } catch (_) {
      // El motor puede no aceptar el ajuste; el mapa funciona igual.
    }
    // Cache ambiental ampliada (512 MB). Se hace en nativo porque el plugin no
    // la expone en Dart; si el canal no existe el mapa sigue con los ajustes
    // previos.
    try {
      await _canalMapa.invokeMethod<void>('tune');
    } catch (_) {}
  }

  /// Canal nativo de ajustes de MapLibre (ver MainActivity.kt).
  static const MethodChannel _canalMapa = MethodChannel('taxirapid/map_tuning');

  @override
  Widget build(BuildContext context) {
    // Cada reintento usa una `key` distinta para obligar a MapLibre a montar
    // un mapa nuevo: si la carga del estilo fallo, el motor no reintenta solo.
    final intento = _intentoMapa;
    final mapa = mlib.MapLibreMap(
      key: ValueKey<int>(intento),
      styleString: _estiloMapa ?? ApiConfig.mapStyleUrl,
      initialCameraPosition: mlib.CameraPosition(
        target: ClientMapController._ml(widget.initialCenter),
        zoom: widget.initialZoom,
      ),
      onMapCreated: (ctl) {
        if (intento != _intentoMapa) return;
        widget.controller._ctl = ctl;
        unawaited(_configurarRendimiento(ctl));
        // Centro inicial conocido desde el primer frame: sin esto la pantalla
        // no puede geocodificar hasta que el usuario mueva el mapa.
        widget.controller._anotarCamara(mlib.CameraPosition(
          target: mlib.LatLng(
            widget.initialCenter.latitude,
            widget.initialCenter.longitude,
          ),
          zoom: widget.initialZoom,
        ));
        // El estilo puede haber cargado antes de llegar aqui; sin esta
        // comprobacion las capas nunca se crearian y el mapa se quedaria sin
        // ruta ni marcadores.
        if (_estiloListo) {
          unawaited(_pintarRuta(crearCapas: true));
          unawaited(_pintarPins(crearCapas: true));
          unawaited(_pintarRayos(crearCapas: true));
        }
      },
      onStyleLoadedCallback: () {
        if (intento != _intentoMapa) return;
        unawaited(_onStyleLoaded());
      },
      onCameraMove: (cam) {
        widget.controller._anotarCamara(cam);
        // Un arrastre del usuario llega aqui sin que la pantalla haya pedido
        // nada: es la unica senal de que deja de seguir al vehiculo.
        if (!widget.controller.enMovimientoPropio) widget.onGesture?.call();
        widget.onCameraMove?.call();
      },
      onMapClick: (_, punto) => _gestionarTap(punto),
      onCameraIdle: widget.onCameraIdle,
      // Sin esto MapLibre usa MinMaxZoomPreference.unbounded y por debajo de z8
      // el mapa se queda en blanco, y por encima de z16 estira teselas.
      minMaxZoomPreference: mlib.MinMaxZoomPreference(
        widget.minZoom,
        widget.maxZoom,
      ),
      // El punto azul nativo no se usa: el marcador propio lo dibuja la capa.
      myLocationEnabled: false,
      myLocationTrackingMode: mlib.MyLocationTrackingMode.none,
      // La camara la lleva la pantalla de forma explicita; el seguimiento
      // automatico del motor pelea con ella.
      //
      // PERO el seguimiento de posicion SI debe estar activo: en MapLibre
      // Android `onCameraMove` retorna sin emitir nada si
      // `trackCameraPosition` es false, y `cameraPosition` se queda congelada.
      // Sin esto la pantalla nunca sabia donde estaba el rayo (geocodificaba
      // el centro inicial) y el destino acababa siendo el mismo punto que la
      // recogida (ruta de 0.0 km).
      trackCameraPosition: true,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        // El widget conoce su tamano real: sin el no se puede preguntar por lo
        // que hay bajo el rayo (el centro de la vista).
        if (constraints.maxWidth.isFinite && constraints.maxHeight.isFinite) {
          widget.controller._tamanoPx =
              Size(constraints.maxWidth, constraints.maxHeight);
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            mapa,
            // Aviso mientras el estilo viaja: sin el, el primer arranque contra
            // un Render dormido parece un fallo de la app.
            if (!_estiloListo)
              const IgnorePointer(
                child: Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Color(0xE6FFFFFF),
                      borderRadius: BorderRadius.all(Radius.circular(20)),
                    ),
                    child: Padding(
                      padding:
                          EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 10),
                          Text('Cargando mapa...'),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}