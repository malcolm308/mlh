import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show MethodChannel, rootBundle;
import 'package:maplibre_gl/maplibre_gl.dart';

import '../api_config.dart';
import '../services/demand_zones_service.dart' show ZonaDemanda;

/// Mapa del conductor sobre MapLibre, con inclinacion y rotacion NATIVAS.
///
/// Este widget sustituye a la version anterior, que simulaba la perspectiva con
/// un `Transform` de `Matrix4`. La diferencia es de fondo:
///
///  * Antes el tilt era falso. `flutter_map` no lo tiene: habia que inclinar el
///    plano con una matriz, y eso obligaba a tres apanes para que no se notara.
///    Con un angulo de 55 grados, la altura proyectada del mapa se multiplica
///    por `cos(55) = 0.57`, asi que la mitad superior se encogia y hacia falta
///    ampliar 1.74 veces para que el plano siguiera llenando la pantalla. De
///    ahi salian el factor `1/cos` y su `Transform.scale`.
///
///  * Ahora `tilt` (o `pitch`) es un atributo de la camara de MapLibre. El
///    motor de render aplica la proyeccion y dibuja el terreno lejano que hace
///    falta, sin ampliar nada y sin que aparezca el hueco. No hay `Transform`,
///    ni `Matrix4`, ni compensacion por coseno, ni `ClipRect`.
///
/// Lo que queda aqui es el contenedor: el mapa y la sincronizacion de la camara
/// con el servicio de navegacion. La UI flotante va en el `Stack` de la
/// pantalla, como hermana de este widget, nunca dentro.
class NavigationMapView extends StatefulWidget {
  /// Tilt actual en GRADOS, 0 = mapa plano. Lo provee el servicio.
  final double tilt;

  /// Rumbo actual en GRADOS, medido en sentido horario desde el norte.
  final double bearing;

  /// Centro de la camara, o `null` mientras no haya posicion del GPS.
  final LatLng? center;

  /// Zoom de la camara.
  final double zoom;

  /// `true` cuando el chófer circula libre: la cámara la mueve la pantalla con
  /// valores suavizados a ~50 Hz y este widget los aplica con `moveCamera`.
  ///
  /// El valor sigue siendo util para el padding y para resetear las caches al
  /// entrar/salir de la navegacion.
  final bool camaraLibre;

  /// Ruta a dibujar como lista de coordenadas, en orden.
  ///
  /// Se convierte a GeoJSON aqui y se manda a una capa del estilo. Va por
  /// parametro y no se fija una vez, porque cambia con cada recalculo de ruta
  /// de OSRM: lo que se hace es comparar con lo ya enviado para no reenviar la
  /// misma geometria.
  final List<LatLng> ruta;

  /// Posicion del vehiculo, para el marcador propio.
  ///
  /// Se dibuja con una capa de circulos, no con `myLocationEnabled`. El punto
  /// azul nativo depende de los permisos de localizacion que pide el motor
  /// MapLibre por su cuenta, y aqui el GPS ya lo gestiona el `MethodChannel`
  /// propio de Kotlin, asi que se dibuja a mano con la posicion que llega del
  /// servicio.
  final LatLng? posicionVehiculo;

  /// Rumbo del vehiculo en GRADOS, para orientar la flecha.
  ///
  /// Lo consume icon-rotate. Va como propiedad del Feature y no como
  /// setLayoutProperty de la capa, porque asi cambiar el rumbo cuesta lo
  /// mismo que cambiar la posicion: solo reenviar el source.
  final double? rumboVehiculo;

  /// Rayo animado en el punto de recogida, o `null` si ya no toca mostrarlo.
  final LatLng? rayoRecogida;

  /// Rayo animado en el punto de destino.
  final LatLng? rayoDestino;

  /// Capa de calor de demanda por municipio (La Habana).
  ///
  /// Solo llega poblada en el build de prueba (`CHOFER_PRUEBA=true`). Los
  /// poligonos se pintan con el nivel de demanda y encima van las etiquetas
  /// del multiplicador. La visibilidad la manda `capaDemandaVisible`: el
  /// interruptor de la pantalla y la regla de viaje activo; el zoom NO la
  /// oculta.
  final List<ZonaDemanda> zonasDemanda;
  final bool capaDemandaVisible;

  /// Se invoca en cuanto el estilo ha cargado y las capas estan listas.
  final VoidCallback? onListo;

  /// Se invoca en cuanto el controlador del mapa existe.
  ///
  /// Lo necesita la pantalla para los movimentos puntuales de camara (cambio de
  /// fase, encuadrar el trayecto), que no son cosa del widget. El controlador
  /// lo crea `MapLibreMap` y no se puede pasar por parametro, asi que se entrega
  /// aqui en lugar de construirse a mano.
  final void Function(MapLibreMapController)? onControlador;

  const NavigationMapView({
    super.key,
    required this.tilt,
    required this.bearing,
    required this.center,
    required this.zoom,
    this.camaraLibre = false,
    this.ruta = const [],
    this.posicionVehiculo,
    this.rumboVehiculo,
    this.rayoRecogida,
    this.rayoDestino,
    this.zonasDemanda = const <ZonaDemanda>[],
    this.capaDemandaVisible = false,
    this.onListo,
    this.onControlador,
  });

  @override
  State<NavigationMapView> createState() => _NavigationMapViewState();

  /// Rumbo, en grados, del punto [a] al [b].
  ///
  /// Es el rumbo inicial de la flecha cuando arranca un viaje: el primer tramo
  /// de la ruta indica por donde va a salir el coche, que es mas fiable que el
  /// sensor, porque con el vehiculo parado apuntando a otro lado el sensor dice
  /// otra cosa.
  ///
  /// Vive en el widget y no en el `State` porque lo consulta la pantalla, que
  /// es quien decide que rumbo pasarle.
  ///
  /// [a] y [b] son [LatLng], que toma (latitud, longitud).
  static double bearingEntre(LatLng a, LatLng b) {
    const grados = 180.0 / math.pi;
    final dLon = (b.longitude - a.longitude) / grados;
    final lat1 = a.latitude / grados;
    final lat2 = b.latitude / grados;

    final y = math.sin(dLon) * math.cos(lat2);
    final x =
        math.cos(lat1) * math.sin(lat2) -
        math.sin(lat1) * math.cos(lat2) * math.cos(dLon);

    return (math.atan2(y, x) * grados + 360.0) % 360.0;
  }

  /// Hooks de prueba: la geometria es privada porque solo la usa este widget,
  /// pero el tamano del chevron y la contencion del disco hay que poder fijarlos.
  /// Viven aqui, en la clase publica, para que el test pueda llamarlos.
  @visibleForTesting
  static Map<String, dynamic> flechaGeoJsonParaPrueba(
    LatLng pos,
    double rumbo,
    double zoom, {
    double escala = 1.0,
  }) =>
      _NavigationMapViewState._flechaGeoJson(pos, rumbo, zoom, escala: escala);

  @visibleForTesting
  static Map<String, dynamic> discoFondoGeoJsonParaPrueba(
    LatLng pos,
    double zoom,
  ) => _NavigationMapViewState._discoFondoGeoJson(pos, zoom);

  @visibleForTesting
  static double get escalaTamano => _NavigationMapViewState._escalaTamano;

  @visibleForTesting
  static double get radioFondoPorAlto =>
      _NavigationMapViewState._radioFondoPorAlto;

  @visibleForTesting
  static bool rutaCambioParaPrueba(List<LatLng> a, List<LatLng> b) =>
      !_NavigationMapViewState._mismaRuta(a, b);

  @visibleForTesting
  static List<LatLng> rutaRecortadaParaPrueba(
    List<LatLng> ruta,
    LatLng pos,
  ) =>
      _NavigationMapViewState._recortarRuta(ruta, pos);
}

class _NavigationMapViewState extends State<NavigationMapView> {
  /// El controlador lo crea `MapLibreMap` y lo entrega en `onMapCreated`.
  ///
  /// No se puede pasar por parametro: el constructor de
  /// `MapLibreMapController` exige `maplibrePlatform`, que es interno del
  /// paquete. Por eso se guarda en un campo al crearse el mapa, y todos los
  /// metodos de este State comprueban que no sea null antes de usarlo.
  MapLibreMapController? _controlador;

  /// `true` cuando el estilo ya cargo y se pueden tocar sources y layers.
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

  @override
  void initState() {
    super.initState();
    _programarReintentoMapa();
    unawaited(_cargarEstiloMapa());
  }

  @override
  void dispose() {
    _temporizadorMapa?.cancel();
    _timerRayo?.cancel();
    super.dispose();
  }

  /// Ultima geometria enviada, para no reenviarla si no cambia.
  ///
  /// Se compara punto por punto, no solo por cantidad: al pasar de la ruta de
  /// recogida a la del destino (o tras un recalculo) el numero de puntos puede
  /// coincidir y, si solo se mira el largo, MapLibre se queda con la vieja.
  List<LatLng>? _rutaEnviada;

  /// Ruta ya recortada que se esta dibujando y la base sobre la que se calculo.
  ///
  /// El recorte se hace EN el vehiculo: la linea no conserva cola por detras.
  /// Se cachea porque la posicion cambia en cada frame y recalcular toda la
  /// polilinea a 60 Hz seria tirar CPU; solo se rehace al cambiar la ruta o al
  /// avanzar mas de 2 m.
  List<LatLng>? _rutaRecortada;
  List<LatLng>? _rutaRecortadaBase;
  LatLng? _posRecorte;

  /// Mas alla de esta distancia el vehiculo se considera fuera de la ruta y no
  /// se recorta nada: seguir cortando por la geometria vieja seria un error.
  static const double _distanciaMaximaRecorteMetros = 60.0;

  // ---------------- rayo de recogida/destino ----------------

  /// La imagen del rayo ya se registro en el estilo.
  bool _rayoImagenLista = false;

  /// La fuente y el circulo del rayo ya existen.
  bool _rayosCreados = false;

  /// La capa de simbolos del rayo ya existe (solo si la imagen se registro).
  bool _rayoSimboloCreado = false;

  /// Ultimos puntos de rayo enviados, para no reenviar el source por frame.
  List<LatLng> _rayosEnviados = const [];

  /// Timer del flotado. Solo corre mientras hay rayos visibles.
  Timer? _timerRayo;

  /// Fase del flotado, en radianes.
  double _faseRayo = 0.0;

  /// Amplitud del flotado, en pixeles de pantalla (como PositionMarker cliente).
  static const double _amplitudRayoPx = 5.0;

  static bool _mismaRuta(List<LatLng> a, List<LatLng> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i].latitude - b[i].latitude).abs() > 1e-6 ||
          (a[i].longitude - b[i].longitude).abs() > 1e-6) {
        return false;
      }
    }
    return true;
  }

  /// Ultima posicion del vehiculo enviada al estilo.
  ///
  /// Se compara por valor, no por numero: el GPS se mueve en cada fix, asi que
  /// aqui no sirve un contador como en la ruta. El umbral descarta las
  /// variaciones de centimas de grado, que son las que hacen parpadear el punto
  /// sin aportarle nada.
  LatLng? _vehiculoEnviado;

  /// Ultimo rumbo enviado, para no reenviar la fuente si no ha girado.
  double _rumboEnviado = -1;

  /// Ultima camara aplicada, para no repetirla en cada actualizacion.
  ///
  /// `moveCamera` con los mismos valores provoca parpadeo, y el GPS manda
  /// centimas de grado en cada fix.
  LatLng? _centroAplicado;
  double? _zoomAplicado;
  double? _tiltAplicado;
  double? _bearingAplicado;

  @override
  void didUpdateWidget(NavigationMapView old) {
    super.didUpdateWidget(old);

    // La camara se actualiza aqui y no en `build`, porque `moveCamera` es
    // asincrono y solo tiene sentido cuando el mapa ya esta montado.
    if (!_estiloListo) return;
    // Al pasar de camara libre (sin viaje) a camara de viaje, o al reves, la
    // cache de lo ultimo aplicado deja de valer: la posicion real del mapa ya
    // no es la que este widget recuerda. Se limpia para que la primera
    // aplicacion tras el cambio sea incondicional y el viaje arranque con sus
    // valores exactos, sin heredar tilt ni rumbo del modo libre.
    if (old.camaraLibre != widget.camaraLibre) {
      _centroAplicado = null;
      _zoomAplicado = null;
      _tiltAplicado = null;
      _bearingAplicado = null;
      // El panel de "Pausado" es mas alto que el de navegacion: al entrar o
      // salir de la camara libre hay que recolocar la flecha para que no
      // quede debajo del panel blanco.
      _aplicarPaddingConduccion();
    }
    _aplicarCamara();
    _aplicarRuta();
    _aplicarRayos();
    _aplicarVehiculo();
    unawaited(_aplicarZonas());
  }

  /// Aplica la camara solo si algo ha cambiado de verdad.
  ///
  /// Los umbrales de tolerancia evitan que el mapa se mueva por variaciones de
  /// centimas del GPS, que se ven como un temblor.
  void _aplicarCamara() {
    // En modo libre tambien se aplica aqui: la pantalla ya no lanza
    // `animateCamera` a 1 Hz. Recibe un bearing suavizado a ~50 Hz y este
    // `moveCamera` por frame es lo que hace la rotacion continua.
    final ctl = _controlador;
    final centro = widget.center;
    if (ctl == null || centro == null) return;

    final c = _centroAplicado;
    final z = _zoomAplicado;
    final t = _tiltAplicado;
    final b = _bearingAplicado;

    final cambiaCentro =
        c == null ||
        (c.latitude - centro.latitude).abs() > 1e-6 ||
        (c.longitude - centro.longitude).abs() > 1e-6;
    final cambiaZoom = z == null || (z - widget.zoom).abs() > 0.01;
    final cambiaTilt = t == null || (t - widget.tilt).abs() > 0.5;
    // El bearing se compara en el camino angular mas corto: de 350 a 10 son
    // +20 grados, no -340, y sin esto la camara daria la vuelta en cada cruce.
    final deltaBearing =
        ((((b ?? 0) - widget.bearing) % 360) + 540) % 360 - 180;
    final cambiaBearing = b == null || deltaBearing.abs() > 0.5;

    if (!cambiaCentro && !cambiaZoom && !cambiaTilt && !cambiaBearing) return;

    _centroAplicado = centro;
    _zoomAplicado = widget.zoom;
    _tiltAplicado = widget.tilt;
    _bearingAplicado = widget.bearing;

    // Sin animacion: la camara la manda el GPS, y una transicion de 500 ms
    // llegaria tarde a cada fix, dejando el vehiculo desfasado del mapa.
    //
    // El catchError es OBLIGATORIO: si el estilo se recarga (rotacion, segundo
    // plano), el canal nativo se recrea y un `camera#move` en ese instante
    // lanza MissingPluginException SIN catch, que tumba el arranque. Un boot
    // asi hace que FlutterPatcher vetee el parche (BOOT_CRASH) y la app pida
    // el APK completo. Vista en el movil 26/12/2026.
    ctl
        .moveCamera(
          CameraUpdate.newCameraPosition(
            CameraPosition(
              target: centro,
              zoom: widget.zoom,
              // `tilt` nativo. El motor aplica su propia proyeccion y dibuja el
              // fondo lejano: no hace falta ni `Transform` ni compensar el coseno.
              tilt: widget.tilt.clamp(0.0, 60.0),
              bearing: widget.bearing,
            ),
          ),
        )
        // moveCamera devuelve Future<bool?>: el handler debe devolver bool?.
        .catchError((_) => null);
  }

  /// Coloca el vehiculo en el tercio inferior de la pantalla.
  ///
  /// El padding de MapLibre NO centra el objetivo en el rectangulo que queda
  /// libre: lo DESPLAZA desde el centro de la pantalla, y el sentido lo decide
  /// la arista, no el lado contrario:
  ///
  ///   - `padding.top` sube el objetivo.
  ///   - `padding.bottom` lo baja.
  ///
  /// Medido en el movil con `top: 0.14` la flecha salio al 36.4 % del alto,
  /// que es exactamente `50 % - 14 %`. Esa medicion es la que fija este
  /// comentario: antes se creia que el objetivo se centraba en el hueco
  /// restante y se uso `top`, con lo que el vehiculo acababa en el tercio
  /// superior, justo al reves de lo pedido.
  ///
  /// El destino es el 65 % medido: el tercio inferior. El panel del viaje empieza
  /// hacia el 78 %, asi que queda sitio de sobra sin que la flecha se meta
  /// debajo del panel.
  ///
  /// OJO: en la pantalla principal ("Pausado") el panel es MUCHO mas alto
  /// (empieza al ~63 % de la pantalla, medido en el movil) y con el padding de
  /// navegacion el chevron quedaba debajo del panel blanco. Por eso el padding
  /// depende del modo: con camara libre se sube la flecha al ~52 %.
  void _aplicarPaddingConduccion() {
    final ctl = _controlador;
    if (ctl == null) return;
    // Proporcion del alto, medida con el tamano real de la pantalla y no con un
    // literal: en un movil pequeno y en una tablet la proporcion que se busca
    // es la misma.
    final alto = MediaQuery.sizeOf(context).height;
    if (alto <= 0) return;
    final proporcion = widget.camaraLibre ? 0.04 : 0.36;
    final valor = alto * proporcion;
    if (_paddingAplicado == valor) return;
    _paddingAplicado = valor;
    // catchError: mismo motivo que en _aplicarCamara. Un setPadding durante
    // la recarga del estilo no debe tumbar el arranque.
    ctl.setPadding(top: valor).catchError((_) {});
  }

  /// `double` con el alto de padding aplicado actualmente (y 0 en pantalla),
  /// para no repetir `setPadding` en cada rebuild pero SI poder cambiarlo al
  /// pasar de la camara libre (Pausado) a la navegacion de un viaje.
  double? _paddingAplicado;

  /// Zoom con el que se construyeron los vertices de la flecha por ultima vez.
  double? _zoomEnviado;

  /// Alto de la flecha en metros, ya con el aumento del 30 % pedido.
  ///
  /// Se calcula en pixeles de pantalla y se traduce a metros con los metros por
  /// pixel del zoom. El coseno de la latitud corrige el estiramiento este-oeste
  /// (sin el, a 23 grados la flecha sale achaparrada). El recorte evita que en
  /// zooms bajos la figura se coma media pantalla.
  static double _altoFlechaMetros(LatLng pos, double zoom) {
    final latRad = pos.latitude * math.pi / 180.0;
    final metrosPorPixel =
        156543.03392 * math.cos(latRad) / math.pow(2.0, zoom);
    return (metrosPorPixel * _altoBasePx * _escalaTamano).clamp(
      1.0 * _escalaTamano,
      40.0 * _escalaTamano,
    );
  }

  /// Disco blanco que envuelve al chevron, como poligono GeoJSON.
  ///
  /// Se añade como una capa ANTES del borde y del chevron azul para que quede
  /// detras de los dos. El radio es proporcional al alto de la flecha, asi que
  /// mantiene la misma relacion al rotar y al cambiar de zoom.
  static Map<String, dynamic> _discoFondoGeoJson(LatLng? pos, double zoom) {
    if (pos == null) {
      return {'type': 'FeatureCollection', 'features': <dynamic>[]};
    }
    final radio = _altoFlechaMetros(pos, zoom) * _radioFondoPorAlto;
    final latRad = pos.latitude * math.pi / 180.0;
    final metrosPorGradoLng = 111320.0 * math.cos(latRad).abs();
    const metrosPorGradoLat = 110574.0;

    final anillo = <List<double>>[];
    for (var i = 0; i < 32; i++) {
      final ang = i * 2 * math.pi / 32;
      anillo.add(<double>[
        pos.longitude + radio * math.cos(ang) / metrosPorGradoLng,
        pos.latitude + radio * math.sin(ang) / metrosPorGradoLat,
      ]);
    }
    anillo.add(anillo.first);

    return {
      'type': 'FeatureCollection',
      'features': <dynamic>[
        {
          'type': 'Feature',
          'geometry': {
            'type': 'Polygon',
            'coordinates': <List<List<double>>>[anillo],
          },
          'properties': <String, dynamic>{},
        },
      ],
    };
  }

  /// Flecha del vehiculo como poligono GeoJSON.
  ///
  /// Se construye en coordenadas geograficas a partir de la posicion, el rumbo
  /// y el zoom, y se pinta con un `FillLayer`, que es la misma primitiva que ya
  /// usan la ruta y el halo (y que si dibujan).
  ///
  /// El tamano se fija en PIXELES DE PANTALLA y se traduce a metros con los
  /// metros por pixel del zoom actual. Asi la flecha mide lo mismo de cerca que
  /// de lejos, que es lo que se ve en las apps de navegacion: el simbolo no
  /// crece con el zoom, lo que lo haria desaparecer en cuanto se aleja un poco.
  ///
  /// Marco local de la figura: `x` hacia delante segun el rumbo, `y` hacia la
  /// derecha.
  static Map<String, dynamic> _flechaGeoJson(
    LatLng? pos,
    double rumbo,
    double zoom, {
    double escala = 1.0,
  }) {
    if (pos == null) {
      return {'type': 'FeatureCollection', 'features': <dynamic>[]};
    }

    // `escala` multiplica el resultado y es lo que dibuja el borde: el mismo
    // poligono un poco mayor, en blanco, debajo del azul. El +20 % pedido ya
    // va incluido en `_altoFlechaMetros`.
    final alto = _altoFlechaMetros(pos, zoom) * escala;
    final latRad = pos.latitude * math.pi / 180.0;

    // Proporciones medidas sobre la silueta de referencia. En ese dibujo la
    // base es tan ancha como el alto (1.005) y la muesca sube un 28 % desde
    // la base, que es lo que hace que se lea como una flecha y no como un
    // triángulo.
    final mediaBase = alto * 0.5025;
    final muesca = alto * 0.28;

    final rad = rumbo * math.pi / 180.0;
    // Ejes locales girados al rumbo: `adelante` y `derecha`.
    final ax = math.sin(rad);
    final ay = math.cos(rad);
    final dx = math.cos(rad);
    final dy = -math.sin(rad);

    // Un grado de longitud vale menos metros que uno de latitud, y cada vez
    // menos al alejarse del ecuador.
    final metrosPorGradoLng = 111320.0 * math.cos(latRad).abs();
    final metrosPorGradoLat = 110574.0;

    List<double> punto(double adelante, double derecha) {
      final este = ax * adelante + dx * derecha;
      final norte = ay * adelante + dy * derecha;
      return <double>[
        pos.longitude + este / metrosPorGradoLng,
        pos.latitude + norte / metrosPorGradoLat,
      ];
    }

    // Silueta de la referencia: chevron de cuatro vertices con la base
    // CONCAVA. Es lo que la diferencia de un simple triangulo: la muesca
    // central hace que se lea como "voy hacia ahi" y no como "estoy ahi".
    //
    // El vertice no se pone en la punta sino a un 55 % del alto: el vehiculo
    // queda bajo el centro de masa de la figura. Asi, al pintar el borde
    // blanco con la misma figura un 45 % mayor, el escalado separa los cuatro
    // vertices por igual. Con la punta en el origen, el borde no se separaria
    // de ella y la flecha quedaria con el punta sin contornear.
    final anillo = <List<double>>[
      punto(alto * 0.55, 0.0), // punta, al frente
      punto(-alto * 0.45, mediaBase), // punta trasera derecha
      punto(-alto * 0.45 + muesca, 0.0), // muesca, concave
      punto(-alto * 0.45, -mediaBase), // punta trasera izquierda
    ];
    anillo.add(anillo.first);

    return {
      'type': 'FeatureCollection',
      'features': <dynamic>[
        {
          'type': 'Feature',
          'geometry': {
            'type': 'Polygon',
            'coordinates': <List<List<double>>>[anillo],
          },
          'properties': <String, dynamic>{},
        },
      ],
    };
  }

  /// Anade sources y layers al estilo recien cargado.
  ///
  /// **CRITICO**: esto va en `onStyleLoadedCallback`, y no en `initState` ni en
  /// un `onMapCreated` propio. Android recrea la actividad al rotar o al volver
  /// del segundo plano, y MapLibre recarga el estilo entero en ese momento. Los
  /// sources y layers que se habian anadido antes se pierden con el estilo, y el
  /// mapa se queda en blanco aunque la app no haya crasheado. Este es el unico
  /// momento en el que el estilo existe de verdad.
  /// Capas de rotulos bajo las que puede ir la ruta, en orden de preferencia.
  ///
  /// El estilo propio de Martin usa `nombres-carretera`; MapTiler basic-v2 usa
  /// `Road labels`. Se elige una u otra segun lo que traiga el estilo cargado:
  /// pasar un `belowLayerId` inexistente puede impedir que se cree la capa.
  static const List<String> _posiblesDebajo = [
    'nombres-carretera',
    'Road labels',
  ];

  // ------------------- Capa de demanda (CHOFER_PRUEBA) -------------------

  /// Source con los poligonos de los 15 municipios.
  static const String _idZonasDemanda = 'zonas-demanda';

  /// Source con los puntos centrales de cada municipio (etiquetas).
  static const String _idEtiquetasDemanda = 'etiquetas-demanda';

  /// Capa FILL de la demanda: color/opacity por feature segun nivel.
  static const String _capaZonasDemanda = 'capa-zonas-demanda';

  /// Capa SYMBOL de las etiquetas del multiplicador (`x0.75`...).
  static const String _capaEtiquetasDemanda = 'capa-etiquetas-demanda';

  /// `true` cuando las capas de demanda ya existen en el estilo actual.
  bool _zonasCreadas = false;

  /// Firma de los ultimos datos enviados a cada source, para no reenviar en
  /// cada tick (los Map no se comparan con ==; la firma barata si).
  String? _zonasEnviado;
  String? _etiquetasEnviado;

  Future<String?> _debajoDeEtiquetas(MapLibreMapController ctl) async {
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

  /// GeoJSON (Map) de los poligonos de demanda: color y opacidad por feature.
  ///
  /// Con `visible = false` (o demanda 0) devuelve una coleccion vacia: el
  /// source no tiene features y el mapa base se ve exactamente igual que sin
  /// la capa, como exige la escala de color.
  Map<String, dynamic> _zonasGeoJson(bool visible) {
    final features = <Map<String, dynamic>>[];
    if (visible) {
      for (final z in widget.zonasDemanda) {
        if (!z.activa) continue;
        final anillos = z.anillos
            .map((a) => a.map((p) => [p.longitude, p.latitude]).toList())
            .toList();
        if (anillos.isEmpty) continue;
        features.add({
          'type': 'Feature',
          'properties': {
            'color': z.colorCalor,
            'opacidad': z.opacidadCalor,
            'zone_id': z.id,
          },
          'geometry': {
            'type': 'MultiPolygon',
            'coordinates': [anillos],
          },
        });
      }
    }
    return {
      'type': 'FeatureCollection',
      'features': features,
    };
  }

  /// GeoJSON (Map) de las etiquetas: un punto por municipio con su `x0.75`.
  Map<String, dynamic> _etiquetasGeoJson(bool visible) {
    final features = <Map<String, dynamic>>[];
    if (visible) {
      for (final z in widget.zonasDemanda) {
        if (!z.activa) continue;
        features.add({
          'type': 'Feature',
          'properties': {
            'etiqueta': z.etiqueta,
            'nivel': z.nivelDemanda,
          },
          'geometry': {
            'type': 'Point',
            'coordinates': [z.centro.longitude, z.centro.latitude],
          },
        });
      }
    }
    return {
      'type': 'FeatureCollection',
      'features': features,
    };
  }

  /// Crea las capas de demanda la primera vez (y tras recargar el estilo).
  ///
  /// SOLO en el build de prueba (`CHOFER_PRUEBA=true`): en la app real no se
  /// crean ni los sources ni los layers, con lo que el mapa queda igual que
  /// siempre. Cada capa va en su propio try: si el estilo no trae glifos de
  /// texto las etiquetas no se pueden crear, pero el relleno de los
  /// municipios (que no depende de glifos) tiene que seguir funcionando.
  static const bool _demandaPorFeature = true;

  Future<void> _crearCapasDemanda(
      MapLibreMapController ctl, String? debajo) async {
    if (!ApiConfig.choferPrueba) return;
    debugPrint('[MAPA] demanda: creando capas (debajo=$debajo, '
        'zonas=${widget.zonasDemanda.length}, '
        'porFeature=$_demandaPorFeature)');
    _zonasCreadas = false;
    _zonasEnviado = null;
    _etiquetasEnviado = null;
    try {
      await ctl.addGeoJsonSource(
          _idZonasDemanda, _zonasGeoJson(false));
      await ctl.addFillLayer(
        _idZonasDemanda,
        _capaZonasDemanda,
        FillLayerProperties(
          fillColor: _demandaPorFeature ? ['get', 'color'] : '#FF0000',
          fillOpacity:
              _demandaPorFeature ? ['get', 'opacidad'] : 0.30,
        ),
        belowLayerId: debajo,
      );
      _zonasCreadas = true;
    } catch (e) {
      debugPrint('[MAPA] capa de demanda no creada: $e');
      return;
    }
    try {
      await ctl.addGeoJsonSource(
          _idEtiquetasDemanda, _etiquetasGeoJson(false));
      await ctl.addSymbolLayer(
        _idEtiquetasDemanda,
        _capaEtiquetasDemanda,
        SymbolLayerProperties(
          textField: ['get', 'etiqueta'],
          // Fuente EXPLICITA: el font-stack por defecto del estilo (Open Sans
          // + Arial Unicode) devuelve 404 en OpenFreeMap y la etiqueta no se
          // dibuja. Noto Sans Regular es la que usan los rotulos del mapa.
          textFont: ['Noto Sans Regular'],
          textSize: [
            'interpolate',
            ['linear'],
            ['zoom'],
            10,
            10.0,
            14,
            13.0,
            18,
            14.0,
          ],
          textColor: '#ffffff',
          textHaloColor: '#B71C1C',
          textHaloWidth: 1.4,
          // Sin esto las etiquetas se pisan entre municipios vecinos.
          textAllowOverlap: true,
          textIgnorePlacement: true,
        ),
        belowLayerId: debajo,
      );
    } catch (e) {
      debugPrint('[MAPA] etiquetas de demanda no creadas: $e');
    }
    await _aplicarZonas();
  }

  /// Sincroniza datos de la capa de demanda.
  ///
  /// La visibilidad NO se cambia con `setLayerProperties`: en el movil de
  /// prueba (Mali-G76, maplibre_gl 0.27) alternar `visibility` dejo el mapa
  /// entero en negro (los tiles dejaban de dibujarse). El control se hace
  /// intercambiando el contenido del source: sin capa = FeatureCollection
  /// vacio, con capa = los poligonos. El layer se crea visible una vez y no
  /// se vuelve a tocar.
  Future<void> _aplicarZonas() async {
    final ctl = _controlador;
    if (ctl == null || !_estiloListo) return;
    if (!_zonasCreadas) return;

    final visible =
        widget.capaDemandaVisible && widget.zonasDemanda.isNotEmpty;

    try {
      final firmaDatos = _firmaZonas(visible);
      if (firmaDatos != _zonasEnviado) {
        await ctl.setGeoJsonSource(_idZonasDemanda, _zonasGeoJson(visible));
        _zonasEnviado = firmaDatos;
      }
      final firmaEtiquetas = _firmaEtiquetas(visible);
      if (firmaEtiquetas != _etiquetasEnviado) {
        await ctl.setGeoJsonSource(
            _idEtiquetasDemanda, _etiquetasGeoJson(visible));
        _etiquetasEnviado = firmaEtiquetas;
      }
    } catch (e) {
      // El estilo pudo recargarse debajo de los pies; no se tumba la app.
      debugPrint('[MAPA] demanda: fallo sincronizando la capa: $e');
    }
  }

  /// Firma barata de los poligonos: id, multiplicador y nivel por zona.
  String _firmaZonas(bool visible) {
    if (!visible) return 'vacia';
    return widget.zonasDemanda
        .map((z) => '${z.id}:${z.multiplicador}:${z.nivelDemanda}:${z.activa}')
        .join('|');
  }

  /// Firma barata de las etiquetas (datos que cambian el texto).
  String _firmaEtiquetas(bool visible) {
    if (!visible) return 'vacia';
    return widget.zonasDemanda
        .map((z) => '${z.id}:${z.multiplicador}:${z.activa}')
        .join('|');
  }

  Future<void> _onStyleLoaded() async {
    final ctl = _controlador;
    if (ctl == null) return;

    _estiloListo = true;
    _temporizadorMapa?.cancel();

    // El estilo se recarga (rotacion, segundo plano, reintento): las capas
    // anteriores ya no existen. Se marcan como no creadas para volver a
    // anadirlas y se detiene el flotado hasta que la nueva capa este lista.
    _rayosCreados = false;
    _rayoSimboloCreado = false;
    _rayoImagenLista = false;
    _timerRayo?.cancel();
    _timerRayo = null;

    try {
      // Capa de la ruta.
      //
      // `belowLayerId` marca la capa POR DEBAJO de la cual se inserta esta. Lo
      // que hay que evitar es 'edificios', que es la capa 5 de 12 del estilo:
      // las carreteras son la 7, con lo que la ruta quedaba tapada por la
      // calzada y solo se veian los tramos en que se salia de la calle.
      // Con la capa de rotulos la ruta va encima de las carreteras y los
      // rotulos siguen escribiendose por encima. El nombre cambia segun el
      // estilo (Martin o MapTiler), por eso se busca entre los existentes.
      final debajo = await _debajoDeEtiquetas(ctl);

      // Capa de demanda por municipio (solo build CHOFER_PRUEBA). Se crea lo
      // PRIMERO con el mismo belowLayerId: como cada insercion nueva queda
      // encima de la anterior y debajo de los rotulos del estilo, el orden
      // final queda demanda -> ruta -> rayos -> vehiculo. Asi la capa pinta
      // los municipios sin tapar la navegacion ni los marcadores.
      await _crearCapasDemanda(ctl, debajo);

      await ctl.addGeoJsonSource(_idRuta, _lineaGeoJson(_rutaParaDibujo()));
      await ctl.addLineLayer(
        _idRuta,
        _capaRutaHalo,
        LineLayerProperties(
          // Halo blanco: separa la ruta de las aceras y los edificios. Sin el,
          // la linea azul se mezcla con la calzada, que tambien es blanca.
          //
          // Va mas ancho que el azul por los dos lados, con lo que queda un
          // margen blanco que dibuja el borde de la calle pintada. Crece con
          // el zoom igual que el azul.
          lineColor: '#ffffff',
          lineWidth: [
            'interpolate',
            ['exponential', 1.6],
            ['zoom'],
            12,
            12.0,
            14,
            17.0,
            16,
            22.0,
            18,
            30.0,
          ],
          lineOpacity: 0.85,
          lineJoin: 'round',
        ),
        belowLayerId: debajo,
      );
      await ctl.addLineLayer(
        _idRuta,
        _capaRuta,
        LineLayerProperties(
          // Azul fuerte de ruta, del ancho de la calzada para que la calle
          // por la que pasa se vea pintada entera en vez de como una raya.
          //
          // El grosor crece con el zoom porque la calzada tambien: si fuera
          // fijo, a zoom 18 la calle seria mas ancha que la linea y se verian
          // las aceras a los lados, que es justo el efecto que se quiere quitar.
          // A zoom 17 quedan unos 19 px de ancho.
          lineColor: '#1E88E5',
          lineWidth: [
            'interpolate',
            ['exponential', 1.6],
            ['zoom'],
            12,
            8.0,
            14,
            12.0,
            16,
            16.0,
            18,
            22.0,
          ],
          lineOpacity: 0.85,
          lineJoin: 'round',
        ),
        belowLayerId: debajo,
      );

      // Rayos de recogida y destino.
      //
      // Mismo PNG que el cliente (`PositionMarker`): un rayo 3D que flota
      // arriba/abajo para marcar el punto. Se dibuja como SymbolLayer en la
      // coordenada real del mapa (no como overlay de pantalla) porque aqui hay
      // dos puntos posibles (recogida y destino), no uno centrado.
      // La animacion de flotado se hace con `icon-translate` (ver
      // [_animarRayo]), no recreando la capa.
      try {
        // Pin 3D amarillo de recogida/destino (el que pidio el admin):
        // cuerpo con degradado, hueco blanco y sombra propia; flota con la
        // animacion de icon-translate que ya tenia el rayo.
        final data = await rootBundle.load('assets/icons/pin_3d.png');
        await ctl.addImage(_rayoImagen, data.buffer.asUint8List());
        _rayoImagenLista = true;
      } catch (e) {
        debugPrint('[MAPA] no se pudo registrar el pin: $e');
      }

      await ctl.addGeoJsonSource(_idRayos, _geojsonRayos());
      // Respaldo discreto por si la imagen no carga: un punto pequeño, no el
      // marcador principal (el marcador principal es el rayo).
      await ctl.addCircleLayer(
        _idRayos,
        _capaRayosHalo,
        CircleLayerProperties(
          circleColor: [
            'match',
            ['get', 'tipo'],
            'recogida',
            '#2E7D32',
            'destino',
            '#C62828',
            '#1A73E8',
          ],
          circleRadius: 4.0,
          circleStrokeColor: '#ffffff',
          circleStrokeWidth: 1.5,
          circleOpacity: 0.75,
        ),
        belowLayerId: debajo,
      );
      _rayosCreados = true;

      if (_rayoImagenLista) {
        await ctl.addSymbolLayer(
          _idRayos,
          _capaRayos,
          SymbolLayerProperties(
            iconImage: _rayoImagen,
            // Pin 3D de 298 px de alto con la sombra dibujada en el propio
            // PNG; anclado 'bottom' para que la punta senale el punto real
            // y el flotado (icon-translate) lo haga subir y bajar sobre su
            // sombra, como lo pedia el admin.
            iconAnchor: 'bottom',
            // Tamano IGUAL al que pintaba el rayo: el rayo era un lienzo de
            // 256 px x 0.22 ~= 56 px de alto. El pin mide 298 px, asi que
            // 56/298 = 0.19 pinta exactamente los mismos ~56 px y no roba
            // mas visibilidad al mapa.
            iconSize: 0.19,
            iconAllowOverlap: true,
            iconIgnorePlacement: true,
            iconTranslateAnchor: 'viewport',
            iconOpacity: 1.0,
          ),
          // Encima del circulo de respaldo y de la ruta.
        );
        _rayoSimboloCreado = true;
      }

      // Flecha de ubicacion del chofer.
      //
      // Se dibuja como POLIGONO en coordenadas geograficas, no como icono ni
      // como glifo. Los dos caminos anteriores fallaron en silencio:
      //
      //  * `text-field: 'â–²'` depende de la pila de fuentes que declara el
      //    servidor de tiles. Si ese caracter no esta, MapLibre no dibuja nada
      //    y la capa se crea sin error.
      //  * `addImage` + `icon-image` tampoco llego a pintarse, con el halo
      //    dibujandose bien al lado.
      //
      // Un `FillLayer` sobre un poligono calculado aqui no depende ni del
      // servidor de tiles ni del registro de imagenes: es la misma primitiva que
      // ya usan la ruta y el halo, que si dibujan. Ademas el tamano lo controlo
      // yo en metros, de modo que la flecha mide lo mismo en pantalla a
      // cualquier zoom.
      // El borde blanco es un SEGUNDO poligono, un 45 % mas grande, pintado
      // debajo del azul. La via rapida habria sido `fill-outline-color`, pero
      // maplibre_gl 0.27 no expone `fill-outline-width`: solo el color, con el
      // ancho por defecto en 0, o sea un contorno de medio pixel que no se ve.
      // Dos poligonos superuestos dan un borde de verdad y con el grosor que
      // se quiera.
      // Disco blanco de fondo: se añade PRIMERO porque todas las capas se
      // insertan justo debajo de `debajo`; el ultimo queda arriba. Asi el orden
      // final es fondo -> borde -> chevron azul.
      await ctl.addGeoJsonSource(
        _idFondoVehiculo,
        _discoFondoGeoJson(widget.posicionVehiculo, widget.zoom),
      );
      await ctl.addFillLayer(
        _idFondoVehiculo,
        _capaFondoVehiculo,
        FillLayerProperties(fillColor: '#ffffff', fillOpacity: 1.0),
        belowLayerId: debajo,
      );

      await ctl.addGeoJsonSource(
        _idFlechaBorde,
        _flechaGeoJson(
          widget.posicionVehiculo,
          widget.rumboVehiculo ?? 0.0,
          widget.zoom,
          escala: _escalaBorde,
        ),
      );
      await ctl.addFillLayer(
        _idFlechaBorde,
        _capaVehiculoBorde,
        FillLayerProperties(fillColor: '#ffffff', fillOpacity: 1.0),
        belowLayerId: debajo,
      );

      await ctl.addGeoJsonSource(
        _idFlecha,
        _flechaGeoJson(
          widget.posicionVehiculo,
          widget.rumboVehiculo ?? 0.0,
          widget.zoom,
        ),
      );
      await ctl.addFillLayer(
        _idFlecha,
        _capaVehiculo,
        FillLayerProperties(
          // Interior azul de marca.
          fillColor: '#1A73E8',
          fillOpacity: 1.0,
        ),
        belowLayerId: debajo,
      );
    } catch (e) {
      // Si el estilo se recarga mientras se anaden las capas, la excepcion es
      // esperable: se pierde parte del grafico, pero la app no cae. Lo
      // imprescindible (el mapa) ya esta.
      //
      // Se registra igual: con `catch (_)` silencioso, una capa que no se puede
      // crear por un motivo real (una imagen que no se encontro, un id repetido)
      // se confundia con un estilo que se recargo, y se perdia el vehiculo sin
      // dejar rastro. Asi el fallo se ve en el log.
      debugPrint('[MAPA] capas no completas: $e');
      return;
    }

    _rutaEnviada = List<LatLng>.from(_rutaParaDibujo());
    _vehiculoEnviado = widget.posicionVehiculo;
    _aplicarRayos();

    _aplicarCamara();
    // Tras recargar el estilo el mapa nativo puede haber perdido el padding:
    // se fuerza a reaplicarlo.
    _paddingAplicado = null;
    _aplicarPaddingConduccion();
    widget.onListo?.call();
  }

  /// Envia la ruta al estilo si ha cambiado.
  void _aplicarRuta() {
    final ctl = _controlador;
    if (ctl == null) return;
    final dibujo = _rutaParaDibujo();
    final enviada = _rutaEnviada;
    if (enviada != null && _mismaRuta(enviada, dibujo)) return;
    _rutaEnviada = List<LatLng>.from(dibujo);
    // catchError: mismo motivo que en _aplicarCamara — una carrera con la
    // recarga del estilo no debe tumbar el arranque ni vetar el parche.
    ctl
        .setGeoJsonSource(_idRuta, _lineaGeoJson(dibujo))
        .catchError((_) {});
  }

  /// Ruta lista para pintar: la completa, o recortada en el vehiculo.
  ///
  /// La linea no pasa del marcador: no se conserva cola por detras. Se hace
  /// aqui y no en el servicio de navegacion porque la ruta de matching debe
  /// conservar la geometria completa (si se recortara, el map-matching
  /// perderia los tramos ya recorridos).
  List<LatLng> _rutaParaDibujo() {
    final ruta = widget.ruta;
    final pos = widget.posicionVehiculo;
    if (ruta.length < 2 || pos == null) return ruta;

    final mismaBase =
        _rutaRecortadaBase != null && _mismaRuta(_rutaRecortadaBase!, ruta);
    final anterior = _posRecorte;
    final movido =
        anterior == null || _distanciaGeografica(anterior, pos) > 2.0;

    if (_rutaRecortada != null && mismaBase && !movido) return _rutaRecortada!;

    _rutaRecortadaBase = List<LatLng>.from(ruta);
    _posRecorte = pos;
    _rutaRecortada = _recortarRuta(ruta, pos);
    return _rutaRecortada!;
  }

  /// Recorta [ruta] EN el punto [pos]: la polilinea no pasa del marcador.
  ///
  /// Si el vehiculo esta a mas de [_distanciaMaximaRecorteMetros] de la linea
  /// (desvio o ruta que aun no llega a su posicion) se devuelve la ruta entera:
  /// cortar por una proyeccion lejana borraria la linea buena.
  static List<LatLng> _recortarRuta(
    List<LatLng> ruta,
    LatLng pos,
  ) {
    final acumulado = List<double>.filled(ruta.length, 0);
    for (var i = 1; i < ruta.length; i++) {
      acumulado[i] =
          acumulado[i - 1] + _distanciaGeografica(ruta[i - 1], ruta[i]);
    }

    var mejorI = 0;
    var mejorT = 0.0;
    var mejorD = double.infinity;
    for (var i = 0; i < ruta.length - 1; i++) {
      final (t, d) = _proyectarEnSegmento(pos, ruta[i], ruta[i + 1]);
      if (d < mejorD) {
        mejorD = d;
        mejorI = i;
        mejorT = t;
      }
    }
    if (mejorD > _distanciaMaximaRecorteMetros) {
      // Lejos de la ruta: no recortar, pero unir la linea al vehiculo para que
      // no quede un hueco visible mientras el recalculo/encaje la corrige.
      if (_distanciaGeografica(pos, ruta.first) > 2.0) {
        return <LatLng>[pos, ...ruta];
      }
      return ruta;
    }

    final largo = acumulado[mejorI + 1] - acumulado[mejorI];
    final progreso = acumulado[mejorI] + largo * mejorT;
    // Sin cola: la linea arranca exactamente donde esta el marcador.
    final inicio = progreso;
    if (inicio <= 0) {
      if (_distanciaGeografica(pos, ruta.first) > 2.0) {
        return <LatLng>[pos, ...ruta];
      }
      return ruta;
    }

    var idx = 0;
    while (idx < ruta.length - 2 && acumulado[idx + 1] <= inicio) {
      idx++;
    }
    final largoInicio = acumulado[idx + 1] - acumulado[idx];
    final t = largoInicio <= 1e-6
        ? 0.0
        : ((inicio - acumulado[idx]) / largoInicio).clamp(0.0, 1.0);
    final primero = LatLng(
      ruta[idx].latitude + (ruta[idx + 1].latitude - ruta[idx].latitude) * t,
      ruta[idx].longitude +
          (ruta[idx + 1].longitude - ruta[idx].longitude) * t,
    );

    // Arranca en la posicion real del vehiculo para que la linea azul llegue
    // hasta el coche y no quede un hueco cuando el GPS cae unos metros fuera
    // de la polilinea.
    final salida = <LatLng>[pos, primero];
    for (var i = idx + 1; i < ruta.length; i++) {
      salida.add(ruta[i]);
    }
    // Evita un pincho si la proyeccion quedo practicamente encima del coche.
    if (salida.length >= 2 && _distanciaGeografica(salida[0], salida[1]) < 1.5) {
      salida.removeAt(1);
    }
    return salida.length >= 2 ? salida : ruta;
  }

  /// Proyeccion de [p] sobre el segmento [a]-[b]: `(fraccion, metros)`.
  static (double, double) _proyectarEnSegmento(LatLng p, LatLng a, LatLng b) {
    const m = 111320.0;
    final cosLat = math.cos(((a.latitude + b.latitude) / 2) * math.pi / 180);
    final ax = a.longitude * m * cosLat;
    final ay = a.latitude * m;
    final bx = b.longitude * m * cosLat;
    final by = b.latitude * m;
    final px = p.longitude * m * cosLat;
    final py = p.latitude * m;
    final dx = bx - ax;
    final dy = by - ay;
    final len2 = dx * dx + dy * dy;
    if (len2 < 1e-9) return (0.0, _distanciaGeografica(p, a));
    var t = ((px - ax) * dx + (py - ay) * dy) / len2;
    t = t.clamp(0.0, 1.0);
    final qx = ax + t * dx;
    final qy = ay + t * dy;
    return (t, math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy)));
  }

  static double _distanciaGeografica(LatLng a, LatLng b) {
    const metrosPorGrado = 111320.0;
    final dLat = (a.latitude - b.latitude) * metrosPorGrado;
    final dLng = (a.longitude - b.longitude) *
        metrosPorGrado *
        math.cos(a.latitude * math.pi / 180.0);
    return math.sqrt(dLat * dLat + dLng * dLng);
  }

  /// Pinta los rayos de recogida/destino y decide si el flotado debe correr.
  void _aplicarRayos() {
    final ctl = _controlador;
    if (ctl == null || !_rayosCreados) return;

    final puntos = <LatLng>[
      if (widget.rayoRecogida != null) widget.rayoRecogida!,
      if (widget.rayoDestino != null) widget.rayoDestino!,
    ];
    if (!_mismasCoordenadas(puntos, _rayosEnviados)) {
      _rayosEnviados = puntos;
      // catchError: la recarga del estilo puede dejar el canal sin registrar
      // un instante; el error no debe tumbar el arranque (ver _aplicarCamara).
      ctl.setGeoJsonSource(_idRayos, _geojsonRayos()).catchError((_) {});
    }
    _refrescarTimerRayo();
  }

  Map<String, dynamic> _geojsonRayos() {
    final features = <dynamic>[];
    void agregar(LatLng? punto, String tipo) {
      if (punto == null) return;
      features.add({
        'type': 'Feature',
        'properties': {'tipo': tipo},
        'geometry': {
          'type': 'Point',
          'coordinates': [punto.longitude, punto.latitude],
        },
      });
    }

    agregar(widget.rayoRecogida, 'recogida');
    agregar(widget.rayoDestino, 'destino');
    return {'type': 'FeatureCollection', 'features': features};
  }

  static bool _mismasCoordenadas(List<LatLng> a, List<LatLng> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i].latitude - b[i].latitude).abs() > 1e-7 ||
          (a[i].longitude - b[i].longitude).abs() > 1e-7) {
        return false;
      }
    }
    return true;
  }

  /// Arranca o para el flotado segun haya rayos visibles.
  void _refrescarTimerRayo() {
    final hay = _rayoSimboloCreado && _rayosEnviados.isNotEmpty;
    if (hay) {
      _timerRayo ??= Timer.periodic(
        const Duration(milliseconds: 33),
        (_) => _animarRayo(),
      );
      return;
    }
    _timerRayo?.cancel();
    _timerRayo = null;
    final ctl = _controlador;
    if (_rayoSimboloCreado && ctl != null) {
      // Sin rayos se deja el icono en su sitio para la proxima vez.
      ctl
          .setLayerProperties(
            _capaRayos,
            const SymbolLayerProperties(
              iconTranslate: [0.0, 0.0],
              iconTranslateAnchor: 'viewport',
            ),
          )
          .catchError((_) {});
    }
  }

  /// Un paso del flotado: sube y baja el icono +/- [_amplitudRayoPx].
  void _animarRayo() {
    final ctl = _controlador;
    if (ctl == null || !_rayoSimboloCreado) return;
    _faseRayo += 0.11;
    final dy = math.sin(_faseRayo) * _amplitudRayoPx;
    ctl
        .setLayerProperties(
          _capaRayos,
          SymbolLayerProperties(
            iconTranslate: [0.0, dy],
            iconTranslateAnchor: 'viewport',
          ),
        )
        .catchError((_) {});
  }

  /// Envia la posicion del vehiculo si ha cambiado de verdad.
  void _aplicarVehiculo() {
    final ctl = _controlador;
    if (ctl == null) return;
    final pos = widget.posicionVehiculo;
    final rumbo = widget.rumboVehiculo ?? 0.0;
    final prev = _vehiculoEnviado;
    final prevRumbo = _rumboEnviado;

    // El umbral esta en la posicion porque es la que mas salta. El rumbo se
    // compara aparte: gira con el vehiculo y en parado se queda quieto, asi
    // que no genera ruido, pero si hay que reenviarlo cuando cambia.
    //
    // El ZOOM tambien cuenta. La flecha no es un icono de tamano fijo: es un
    // poligono cuyos vertices se calculan en metros a partir de los metros por
    // pixel del zoom. Si solo se reenvia cuando se mueve el vehiculo, con el
    // coche parado el zoom cambia de fase y la flecha se queda con la geometria
    // del zoom viejo: medido en el movil, se quedaba con el tamano del zoom 14
    // y a 17 salia de 188 px de ancho en vez de unos 7, que es 26 veces mas.
    final sinCambios =
        pos == null && prev == null ||
        (pos != null &&
            prev != null &&
            (prev.latitude - pos.latitude).abs() < 1e-6 &&
            (prev.longitude - pos.longitude).abs() < 1e-6 &&
            (prevRumbo - rumbo).abs() < 1.0 &&
            (_zoomEnviado == null ||
                (_zoomEnviado! - widget.zoom).abs() < 0.01));
    if (sinCambios) return;

    _vehiculoEnviado = pos;
    _rumboEnviado = rumbo;
    _zoomEnviado = widget.zoom;
    // La flecha es geometria calculada en metros a partir del zoom, asi que
    // tambien hay que reenviarla cuando el zoom cambia, no solo cuando se mueve
    // el vehiculo. Sin esto se quedaba con el tamano del zoom con el que se
    // creo al entrar en modo navegacion.
    //
    // Se mandan las dos: el borde blanco es el mismo poligono con otra escala.
    // catchError en las tres: el vehiculo se repinta a ~60 Hz y una carrera
    // con la recarga del estilo no debe tumbar el arranque (ver _aplicarCamara).
    ctl
        .setGeoJsonSource(
          _idFondoVehiculo,
          _discoFondoGeoJson(pos, widget.zoom),
        )
        .catchError((_) {});
    ctl
        .setGeoJsonSource(_idFlecha, _flechaGeoJson(pos, rumbo, widget.zoom))
        .catchError((_) {});
    ctl
        .setGeoJsonSource(
          _idFlechaBorde,
          _flechaGeoJson(pos, rumbo, widget.zoom, escala: _escalaBorde),
        )
        .catchError((_) {});
  }

  /// GeoJSON de una linea a partir de una lista de coordenadas.
  static Map<String, dynamic> _lineaGeoJson(List<LatLng> puntos) {
    if (puntos.length < 2) {
      return {'type': 'FeatureCollection', 'features': <dynamic>[]};
    }
    final coords = puntos
        .map((p) => <double>[p.longitude, p.latitude])
        .toList(growable: false);
    return {
      'type': 'FeatureCollection',
      'features': <dynamic>[
        {
          'type': 'Feature',
          'geometry': {'type': 'LineString', 'coordinates': coords},
          'properties': <String, dynamic>{},
        },
      ],
    };
  }

  /// Identificadores. El prefijo evita colisionar con las capas del estilo
  // (`carreteras`, `edificios`...), que son suyas y no se deben tocar.
  static const String _idRuta = 'taxi-ruta';
  static const String _capaRutaHalo = 'taxi-ruta-halo';
  static const String _capaRuta = 'taxi-ruta-linea';

  /// Source y capas de los rayos de recogida/destino.
  static const String _idRayos = 'taxi-rayos';
  static const String _capaRayos = 'taxi-rayos-simbolo';
  static const String _capaRayosHalo = 'taxi-rayos-halo';
  static const String _rayoImagen = 'rayo_pin';
  static const String _idFlecha = 'taxi-flecha';
  static const String _capaVehiculo = 'taxi-vehiculo-capa';

  /// Source y capa del contorno blanco.
  ///
  /// Van aparte porque el borde es el MISMO poligono un poco mas grande, no una
  /// propiedad de la capa: maplibre_gl 0.27 no expone `fill-outline-width`.
  static const String _idFlechaBorde = 'taxi-flecha-borde';
  static const String _capaVehiculoBorde = 'taxi-vehiculo-borde-capa';

  /// Cuanto mayor es el poligono blanco del contorno respecto al azul.
  ///
  /// Con 1.45 el blanco asoma unos 2 px por lado a los zooms de navegacion:
  /// suficiente para separar la flecha del asfalto y de la ruta azul, sin que
  /// parezca un contorno gruboso.
  static const double _escalaBorde = 1.45;

  /// Altura base, en pixeles de pantalla, de la silueta de referencia.
  static const double _altoBasePx = 7.2;

  /// Aumento del 30 % pedido para el chevron (`7.2 * 1.3 = 9.36` px).
  static const double _escalaTamano = 1.3;

  /// Radio del disco blanco de fondo respecto al alto del chevron.
  ///
  /// 1.10 lo deja justo por fuera del borde (1.45) en las cuatro puntas, de
  /// modo que el chevron queda contenido sin que el circulo se vea desproporcion.
  static const double _radioFondoPorAlto = 1.10;

  /// Source y capa del disco blanco detras del chevron.
  static const String _idFondoVehiculo = 'taxi-flecha-fondo';
  static const String _capaFondoVehiculo = 'taxi-vehiculo-fondo-capa';

  /// Ajusta el motor para el paneo/zoom.
  ///
  /// Solo se sube el objetivo de refresco a 60 fps y se aplica en nativo una
  /// cache ambiental mayor (512 MB), que EVITA volver a descargar teselas ya
  /// vistas. No se tocan las descargas simultaneas ni la precarga: se dejan
  /// los valores por defecto de MapLibre para no gastar peticiones de mas.
  Future<void> _configurarRendimiento(MapLibreMapController ctl) async {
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
    // Centro de partida: La Habana. Solo se usa el primer frame, antes de que
    // llegue el primer fix del GPS.
    final centro = widget.center ?? const LatLng(23.1136, -82.3666);

    // Cada reintento usa una `key` distinta para obligar a MapLibre a montar
    // un mapa nuevo: si la carga del estilo fallo, el motor no reintenta solo.
    final intento = _intentoMapa;
    final mapa = MapLibreMap(
      key: ValueKey<int>(intento),
      // Estilo servido por Martin desde el MBTiles local. En el telefono
      // `127.0.0.1` es el propio movil, de ahi el `adb reverse tcp:8010`.
      styleString: _estiloMapa ?? ApiConfig.mapStyleUrl,
      initialCameraPosition: CameraPosition(
        target: centro,
        zoom: widget.zoom,
        tilt: widget.tilt.clamp(0.0, 60.0),
        bearing: widget.bearing,
      ),
      onMapCreated: (ctl) {
        if (intento != _intentoMapa) return;
        _controlador = ctl;
        unawaited(_configurarRendimiento(ctl));
        // Se entrega para los movimientos puntuales de camara de la pantalla.
        widget.onControlador?.call(ctl);
        // El estilo puede haber cargado antes de que llegara aqui. Es un caso
        // normal en mapas rapidos, y sin esta comprobacion las capas nunca se
        // anadirian y el mapa se quedaria sin ruta ni marcador.
        if (_estiloListo) _aplicarCamara();
      },
      onStyleLoadedCallback: () {
        if (intento != _intentoMapa) return;
        unawaited(_onStyleLoaded());
      },
      // Limite de zoom acorde a lo que hay en el MBTiles (z8-z16).
      //
      // Sin esto MapLibre usa `MinMaxZoomPreference.unbounded`, o sea de z0 a
      // z22, y las dos cosas se rompen:
      //
      //  * Por debajo de z8 no hay ni una tesela, asi que al alejar el mapa se
      //    queda en blanco. Es el sintoma de "se desaparece cuando lo alejo".
      //  * Por encima de z16 MapLibre estira las teselas de z16 en vez de
      //    pedir otras nuevas. Aguantan pixeladas, y ademas el mapa se ve mas
      //    borroso sin que nada avise de ello.
      minMaxZoomPreference: MinMaxZoomPreference(
        ApiConfig.minZoom.toDouble(),
        ApiConfig.maxZoom.toDouble(),
      ),
      // El marcador lo dibuja la capa propia, no el punto azul nativo: asi se
      // controla su aspecto y no depende de los permisos de localizacion.
      myLocationEnabled: false,
      myLocationTrackingMode: MyLocationTrackingMode.none,
      // La camara la lleva este widget de forma explicita. El seguimiento
      // automatico del motor lo pelea, porque el servicio tambien decide cuando
      // volver al norte arriba.
      trackCameraPosition: false,
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        mapa,
        // Aviso mientras el estilo viaja: sin el, el primer arranque contra un
        // Render dormido parece un fallo de la app.
        if (!_estiloListo)
          const IgnorePointer(
            child: Center(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Color(0xE6FFFFFF),
                  borderRadius: BorderRadius.all(Radius.circular(20)),
                ),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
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
  }
}
