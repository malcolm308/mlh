import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show ValueListenable, debugPrint, kIsWeb, visibleForTesting;
import 'package:flutter/scheduler.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import '../api_config.dart';
import '../models/geo_fix.dart';
import 'calle_cercana_service.dart';
import 'camara_libre.dart';
import 'filtro_gps.dart';
import 'heading_filter.dart';
import 'heading_provider.dart';
import 'location_service.dart';
import 'map_matching_service.dart';
import 'traza_fichero.dart';

/// Estado de la camara de navegacion.
enum ModoNavegacion {
  /// Sin viaje: norte arriba, sin rotacion, sin tilt. Es el comportamiento de
  /// siempre que tuvo la app.
  apagado,

  /// Camara bloqueada al vehiculo, con heading-up y tilt.
  siguiendo,

  /// El usuario ha cogido el mapa con la mano: la camara es suya y el servicio
  /// no la toca hasta que pulse "Recentrar".
  explorando,
}

/// Camara de navegacion viva: sigue al vehiculo, rota con su rumbo y aplica
/// un tilt con perspectiva.
///
/// Por que vive en un servicio y no dentro de `NavCamera`:
///
///  * el rumbo llega a ~50 Hz del sensor y la posicion a 1 Hz del GPS, con
///    ritmos distintos; mezclarlos necesita estado propio;
///  * hay que interpolar en cada frame (un [Ticker]) y `NavCamera` esta pensado
///    para mover la camara solo en eventos discretos (cambio de fase, encuadre);
///  * hay que arbitrar los gestos del usuario: si el chofer toca el mapa, el
///    servicio suelta la camara y espera al boton de recentrar.
class NavigationModeService {
  NavigationModeService({
    required TickerProvider vsync,
    HeadingProvider? heading,
  }) : _ticker = vsync.createTicker(_callbackTic),
       _heading = heading ?? HeadingProvider();

  /// Un único [Ticker] para camara y marcador.
  ///
  /// Al principio el suavizado del marcador tenia su propio ticker, pero un
  /// `SingleTickerProviderStateMixin` solo permite crear uno. ComparTir este es
  /// ademas mas barato: un solo bucle de frames mueve las dos cosas.

  /// Adaptador para el [Ticker].
  ///
  /// Hace falta porque en un inicializador de campo no se puede referenciar
  /// `this`, asi que no se puede pasar `_alTic` directamente. Se declara despues
  /// del constructor a proposito: es un metodo, no un campo.
  static void _callbackTic(Duration elapsed) =>
      _instanciaActual?._alTic(elapsed);

  /// Instancia viva, solo para que el callback estatico del ticker la alcance.
  ///
  /// Hay una sola camara de navegacion en la app, asi que una referencia
  /// estatica es suficiente y evita la indireccion de una closure por frame.
  static NavigationModeService? _instanciaActual;

  // ---------------- configuracion ----------------

  /// Buffer circular con N = 5 muestras.
  ///
  /// Del buffer solo se lee la velocidad suavizada (que decide el zoom y el
  /// indicador de la interfaz). Su campo de rumbo no lo consulta nadie desde que
  /// el heading-up salio de la ruta: se sigue alimentando porque es lo que lleva
  /// la media movil de velocidad, y lo que se pasa como rumbo es un dato a pelo.
  final BufferCircularRumbo _buffer = BufferCircularRumbo();

  /// Encaje de la posición sobre la ruta. Corrige el "coche por los edificios"
  /// del GPS urbano; el rumbo sigue siendo GPS + Kalman, no sale de aqui.
  final MapMatchingService _mapMatching = MapMatchingService();

  /// Encaje sobre la vía más cercana cuando NO hay ruta de viaje (chofer libre
  /// o ruta aún no calculada). Es el mismo algoritmo, alimentado con el trozo de
  /// geometría que devuelve Supabase (`public.streets`).
  final MapMatchingService _mapMatchingCalle = MapMatchingService();

  /// Matching que se está usando ahora. Lo consulta [_extrapolar] para avanzar
  /// por la geometría correcta: la del viaje o la de la calle libre.
  MapMatchingService? _matchingActual;

  /// Último anclaje recibido del backend. Solo se usa cuando no hay ruta.
  AnclajeCalle? _anclajeCalle;
  List<LatLng>? _geomAnclaje;
  DateTime? _ultimaPeticionAnclaje;

  /// Posición visible cuando no hay ruta: la real si aún no llegó el anclaje,
  /// o el punto proyectado sobre la calle. La posición publicada al backend no
  /// se toca nunca.
  LatLng? _posicionAnclada;

  /// Último encaje calculado sobre la calle libre. Se reutiliza en
  /// `_recalcularObjetivo` para no llamar al map-matching dos veces por fix.
  PuntoRuta? _ajusteAnclaje;

  /// Filtro de la posición real. Se aplica ANTES del map-matching: el encaje
  /// corrige la calle, no el ruido del sensor. Antes se encajaba el fix crudo y
  /// el marcador heredaba cada rebote del GPS.
  final FiltroGps _filtroGps = FiltroGps();

  /// Última posición filtrada del GPS, sin encajar.
  LatLng? _posicionFiltrada;

  /// Precisión horizontal del último fix, en metros.
  double? _precisionMetros;

  /// Tope de extrapolacion entre fixes.
  ///
  /// 5 s. Pasado ese tiempo ya no se sabe donde esta el coche. A partir de
  /// [_extrapolacionDecaimientoDesde] la velocidad estimada se reduce de forma
  /// lineal hasta 0 en el tope, en vez de congelar de golpe: el punto sigue
  /// moviendose un poco mientras el GPS vuelve y nunca da un salto hacia atras.
  static const double _extrapolacionMaxima = 5.0;

  /// A partir de aqui la extrapolacion empieza a decaer, en segundos.
  static const double _extrapolacionDecaimientoDesde = 2.5;

  /// Tope del avance recto cuando el coche esta FUERA de ruta.
  ///
  /// No se puede seguir la polilinea (seria la calle que acaba de abandonar),
  /// pero tampoco conviene inventar una posicion lejana: 30 m bastan para que
  /// el punto no parezca congelado entre dos fixes y no lo sacan del barrio.
  static const double _avanceFueraRutaMaximoMetros = 30.0;

  /// A partir de aqui se considera que la senal GPS esta debil.
  static const double _avisoGpsDebilSegundos = 1.5;

  /// Constante de tiempo del suavizado del MARCADOR, en segundos.
  ///
  /// Más bajo = menos retraso visual (mejor para giros), a costa de algo menos
  /// de suavidad. 0.12 acompaña el fix de 1 Hz sin sentirse congelado.
  static const double _suavizadoMarcadorSegundos = 0.12;

  /// Distancia a partir de la cual se recoloca el marcador sin interpolar.
  ///
  /// Solo para discontinuidades de verdad (arranque de la app, cambio de
  /// ciudad): un rebote de 40 m del GPS ya lo filtra [FiltroGps] o el
  /// map-matching, asi que no llega hasta aqui. Si se interpolara un salto de
  /// kilometros, el coche cruzaria el mapa en linea recta durante medio segundo.
  static const double _saltoMarcadorMaximoMetros = 120.0;

  /// Se apaga en pruebas para que un fix sintético no dispare HTTP real.
  @visibleForTesting
  static bool pedirAnclajeAutomatico = true;

  /// Cuanto se acerca la camara al CENTRO y al ZOOM por frame (a 60 Hz).
  ///
  /// El rumbo ya NO usa este valor: tiene su propia respuesta, [_respuestaRotacion].
  /// 0.12 son ~135 ms de constante de tiempo, suficiente para que el vehiculo no
  /// se vea atrasado respecto al marcador sin que el mapa tiemble con el ruido
  /// del GPS a 1 Hz.
  static const double _respuesta = 0.12;

  /// Respuesta de la ROTACION por frame (a 60 Hz).
  ///
  /// Estaba en 0.035 (~470 ms): sumado al Kalman lento del rumbo, el mapa tardaba
  /// varios segundos en girar en una curva y la flecha apuntaba por un lado
  /// mientras el mapa miraba por otro. 0.22 llega al 90 % del giro en ~160 ms.
  static const double _respuestaRotacion = 0.22;

  /// Rapidez maxima con la que la camara puede girar, en grados por segundo.
  ///
  /// Antes, cualquier error mayor de 12 grados se corregia al 45 % POR FRAME:
  /// un giro de 90 grados se completaba en ~4 frames (66 ms). Eso, sumado a que
  /// el rumbo llegaba de golpe, era el "salto" que se veia en las esquinas.
  /// Con 110 grados/s el mismo giro tarda ~0,8 s y se ve como un barrido por la
  /// curva; las correcciones pequenas siguen siendo inmediatas.
  static const double _velocidadAngularMaximaGradosPorSegundo = 110.0;

  final Ticker _ticker;

  // ---------------- estado ----------------

  ModoNavegacion _modo = ModoNavegacion.apagado;
  ModoNavegacion get modo => _modo;

  /// `true` si la camara sigue al vehiculo.
  bool get siguiendo => _modo == ModoNavegacion.siguiendo;

  /// `true` si el usuario tiene el mapa cogido.
  bool get explorando => _modo == ModoNavegacion.explorando;

  /// Fase del viaje para la que se esta aplicando la camara.
  String? _fase;

  /// Ultimo fix recibido.
  GeoFix? _fix;

  /// Encaje calculado para [fix]. Se recalcula SOLO cuando llega un fix nuevo:
  /// `_recalcularObjetivo` corre en cada frame (~60 Hz) y si el map-matching se
  /// llamara ahi, su histeresis de 3 muestras se cumpliria en 50 ms en vez de
  /// 3 s. La extrapolacion si se recalcula por frame.
  GeoFix? _fixAjustado;
  PuntoRuta? _ajusteActual;

  /// Posicion actual, extrapolada entre fixes. Es la que se dibuja y la que
  /// sigue la camara.
  LatLng _pos = ApiConfig.defaultDriverLocation;
  LatLng get posicion => _pos;

  /// Posicion real del ultimo fix, sin extrapolar. Al backend se le manda esta,
  /// nunca la proyectada: un punto inventado falsearia su posicion real.
  LatLng get posicionReal => _fix?.position ?? _pos;

  /// Posicion real YA FILTRADA, sin encajar sobre la ruta.
  ///
  /// Es la que se dibuja cuando el vehiculo esta fuera de la ruta y la que
  /// alimenta al detector de desvios. Sin viaje tambien es la posicion del
  /// marcador: antes se pintaba el fix crudo a 1 Hz y el ruido se veia en el
  /// mapa.
  LatLng get posicionFiltrada => _posicionFiltrada ?? _fix?.position ?? _pos;

  /// Posición que debe dibujarse cuando el chofer está libre o el viaje aún no
  /// tiene ruta. Ancla el vehículo a la calle; si el servicio aún no respondió,
  /// cae a la posición filtrada sin inventar nada.
  LatLng get posicionAnclada => _posicionAnclada ?? posicionFiltrada;

  /// Posicion suavizada que debe pintar el mapa en TODOS los casos.
  ///
  /// Mientras no haya ningun fix se cae al punto sembrado por la pantalla, para
  /// que el primer cuadro no muestre el centro fijo del configuracion.
  LatLng get posicionVisual => _posicionVisual ??
      (_hayViajeActivo ? _pos : posicionAnclada);

  /// Precision horizontal del ultimo fix, en metros.
  double? get precisionMetros => _precisionMetros;

  /// `true` si el vehiculo esta sobre la ruta que se sigue.
  bool get enRuta => (_matchingActual ?? _mapMatching).enRuta;

  /// `true` si ya llego al menos un fix del GPS.
  ///
  /// Lo usa la camara libre (sin viaje) para no centrar en el punto por defecto
  /// antes de tener una posicion de verdad.
  bool get tieneFix => _fix != null;

  /// Velocidad del ultimo fix en km/h, sin suavizar.
  ///
  /// La camara libre la usa para decidir si el movimiento basta para calcular
  /// rumbo. Durante un viaje manda la velocidad filtrada del buffer.
  double? get velocidadRealKmh => _fix?.velocidadKmh;

  /// Rumbo filtrado en grados (0 = norte), o `null` si no hay dato.
  double? _rumbo;
  double? get rumbo => _rumbo;

  /// Ultimo rumbo GPS valido, para no perder la orientacion.
  ///
  /// Cuando el coche se para o el GPS no junta dos fixes con desplazamiento
  /// suficiente, el mapa se queda en el ultimo rumbo conocido en vez de saltar
  /// al norte.
  double? _rumboRetenido;
  double? get rumboRetenido => _rumboRetenido;

  /// Rumbo medido por el movimiento real del GPS y suavizado con Kalman 1D
  /// circular. Es la UNICA fuente de orientacion durante el viaje.
  final RumboMovimiento _rumboGps = RumboMovimiento();

  /// Fuente unica del rumbo: ruta, calle anclada, IMU o GPS adaptativo.
  ///
  /// Vive aqui y no en la pantalla para que la cascada se resuelva igual con
  /// viaje y sin el, y para que el giroscopio tenga un solo consumidor.
  final HeadingProvider _heading;

  /// Engancha el giroscopio (o cualquier stream inyectado en pruebas).
  void conectarGiroscopio(Stream<MuestraGiro> muestras) {
    _heading.conectarGiroscopio(muestras);
  }

  /// Entrada manual de una muestra de giroscopio.
  void informarGiro(MuestraGiro muestra) => _heading.informarGiro(muestra);

  /// Rumbo resuelto por la cascada, tambien sin viaje (modo libre).
  ///
  /// La camara libre lo usa para orientar el mapa y para animar la rotacion con
  /// la duracion que corresponda al angulo que falta.
  LecturaRumbo get lecturaRumbo => _heading.leer();

  /// Lectura reactiva del rumbo.
  ///
  /// El modo libre se engancha aqui: el giroscopio publica a ~50 Hz y el mapa
  /// gira sin esperar al fix del GPS. El GPS y la geometria solo actualizan el
  /// estado del provider; esta es la señal que pinta la UI.
  ValueListenable<LecturaRumbo> get rumboListenable => _heading.rumboListenable;

  /// `true` si la maquina de estados del giroscopio detecta un giro real.
  bool get enGiroRumbo => _heading.enGiro;

  /// Olvida el rumbo filtrado (al mover el pin o reiniciar la navegacion).
  void reiniciarRumbo() {
    _heading.reiniciar();
    _rumboGps.reiniciar();
    _rumbo = null;
    _rumboRetenido = null;
  }

  /// Ultima fuente de rumbo usada, para diagnostico.
  FuenteRumbo get fuenteRumbo => _heading.leer().fuente;

  /// Momento del fix anterior, para medir cuantos segundos han pasado entre dos
  /// posiciones y descartar los saltos imposibles del GPS.
  int? _ultimoFixMs;

  /// `true` si el ultimo fix dio un salto que no puede ser movimiento real.
  bool _fixConSalto = false;

  /// Velocidad suavizada en km/h.
  double _velocidadKmh = 0;
  double get velocidadKmh => _velocidadKmh;

  /// Ultima velocidad conocida del GPS, en m/s.
  ///
  /// Si un fix llega con `speed == null` se conserva esta en vez de asumir 0:
  /// un 0 congelaria la extrapolacion y haria creer al rumbo que el coche esta
  /// parado. Solo es `null` antes del primer fix con velocidad.
  double? _ultimaVelocidadMps;

  /// Posicion del fix anterior, para el salto imposible.
  LatLng? _fixAnterior;

  // Direccion de la ruta

  /// Trazado que se esta siguiendo ahora mismo, en el orden del viaje.
  ///
  /// Llega desde la pantalla con [informarRuta] y se conserva solo para
  /// diagnostico (cuantos puntos tiene la ruta viva). Ya NO orienta el mapa: el
  /// rumbo sale del movimiento real del GPS, ver [_aplicarOrientacion].
  List<LatLng> _ruta = const [];

  /// `true` si hay un viaje al que orientar el mapa.
  ///
  /// Es `_fase != null`: sin viaje no hay destino, y sin destino no hay rumbo que
  /// valga. El mapa se queda entonces en norte arriba y sin tilt.
  bool get _hayViajeActivo => _fase != null;
  bool get hayViajeActivo => _hayViajeActivo;

  // Dead reckoning. Se guarda en el reloj MONOTONO del servicio (Stopwatch),
  // no en el del fix: `_extrapolar` corre en cada frame del ticker y necesita
  // comparar siempre contra la misma referencia.
  int? _ultimoFixRelojServicioMs;

  /// Diferencia entre el reloj del servicio y `elapsedRealtimeMs` del fix.
  ///
  /// Los dos son monotonos y comparten base (CLOCK_MONOTONIC), asi que el
  /// desfase es constante. Se calcula con el primer fix y sirve para saber
  /// CUANDO se midio la posicion, no cuando llego: Android suele entregarla
  /// 0,3-1 s despues y ese retraso se dibujaba como coche siempre atrasado.
  int? _desfaseRelojFixMs;

  /// `true` cuando llevamos demasiado tiempo sin un fix de posicion.
  ///
  /// Se muestra en la interfaz para que el chofer sepa que el punto se esta
  /// estimando, no midiendo. Se limpia en cuanto llega un fix nuevo.
  bool _gpsDebil = false;
  bool get gpsDebil => _gpsDebil;

  // Camara interpolada: el objetivo es lo que se quiere, el actual es lo que se
  // va moviendo hacia el. Se guardan los dos para poder interpolar sin saltos.
  LatLng? _centroObjetivo;
  double? _zoomObjetivo;
  double? _rotacionObjetivo;

  LatLng? _centroActual;
  double? _zoomActual;
  double? _rotacionActual;

  /// Posicion que se DIBUJA: persigue al objetivo con suavizado por frame.
  ///
  /// El objetivo es `_pos` con viaje y ruta, y `posicionAnclada` sin ella. Antes
  /// el mapa pintaba el objetivo directamente, asi que cada fix, cada respuesta
  /// de `/geo/calle-cercana` y cada caducidad de la extrapolacion se veia como
  /// un teletransporte. Este valor es solo visual: lo que se publica al backend
  /// sigue siendo [posicionReal].
  LatLng? _posicionVisual;

  /// Reloj del último frame que interpoló el marcador.
  ///
  /// El [Ticker] acumula su `elapsed` entre arranques y paradas, así que usarlo
  /// directamente como `dt` daría un primer salto grande cada vez que el coche
  /// lleva un rato parado. Se guarda el valor al arrancar y se mide el delta.
  int _ultimoTicVisualMicros = 0;

  /// Puesto al arrancar el ticker: el primer frame solo toma la referencia de
  /// tiempo, para no aplicar como `dt` todo el rato que el ticker estuvo parado.
  bool _reiniciarDeltaVisual = true;

  // Histeresis
  int? _quietoDesdeMs;
  int? _enMarchaDesdeMs;

  // Rendimiento
  double _fps = 60.0;
  final double _fpsMedia = 0;
  int? _bajoFpsDesdeMs;
  int? _altoFpsDesdeMs;
  bool _tiltDegradado = false;

  /// Se avisa UNA vez de cada degradacion o recuperacion, para que la pantalla
  /// pueda mostrar el aviso sin repetirlo en cada frame.
  void Function(bool degradado)? _alDegradar;

  /// Registra el aviso de degradacion.
  void alDegradar(void Function(bool degradado)? fn) => _alDegradar = fn;

  void _avisarDegradacion(bool degradado) => _alDegradar?.call(degradado);

  /// Tilt que se persigue ahora mismo, ya degradado por rendimiento.
  ///
  /// Se mueve con una rampa de [ApiConfig.rampaTiltGradosPorSegundo] y nunca
  /// de golpe: el objetivo sale de la velocidad, pero el camino se recorre
  /// despacio para que no se vea como un tirón al salir de un semaforo.
  double _tiltActual = ApiConfig.tiltDegradado;

  /// Tilt y zoom que impone el recentrar, o `null` cuando manda la velocidad.
  ///
  /// Los usa [recentrar]. El tilt se fuerza porque parado no habria inclinacion,
  /// y el zoom porque el de la fase suele estar mas abierto de lo que se quiere
  /// al situarse sobre el vehiculo.
  ///
  /// Se limpian en cuanto el GPS vuelve a marcar velocidad, para que no se
  /// conviertan en un valor fijo que congele la vista adaptativa.
  double? _tiltForzado;
  double? _zoomForzado;

  /// Suscripciones internas.
  StreamSubscription<GeoFix>? _subFix;

  // ---------------- ciclo de vida ----------------

  /// Prepara el servicio. No mueve el mapa: eso lo hace [activar].
  ///
  /// Se separa para que la pantalla pueda crear el servicio en `initState` y
  /// decidir despues si hay viaje activo.
  void iniciar() {
    if (_subFix != null) return;
    _instanciaActual = this;

    // Se pide el GPS a 1 Hz SIN sensor de rumbo.
    //
    // El heading-up sale del movimiento real del GPS + Kalman (ver
    // [_aplicarOrientacion]), no de la brujula. Se apago del todo y no solo de
    // dejar de leerla: [LocationService.watchNavegacion] avisa al nativo con
    // `sensor: false`, de modo que Android no registra el listener y no llegan
    // ~50 eventos por segundo por el canal. En un taxi durante un viaje son
    // unas 180.000 notificaciones que no se usan para nada.
    _subFix = LocationService.watchNavegacion(
      usarSensor: false,
    ).listen(_alRecibirFix);
  }

  void dispose() {
    if (_instanciaActual == this) _instanciaActual = null;
    _subFix?.cancel();
    unawaited(_heading.dispose());
    _desactivarMedicionFps();
    _ticker.dispose();
  }

  /// Activa el modo navegacion para la fase indicada.
  ///
  /// [rumboInicial] siembra el filtro de rumbo con el ultimo valor del modo
  /// libre. Solo se aplica al arrancar un viaje (transicion de apagado a activo):
  /// asi el mapa no salta al norte mientras el GPS junta dos fixes con
  /// desplazamiento suficiente. El filtro lo corrige con cada muestra.
  ///
  /// Cambiar de fase reevalua el encuadre y dispara el unico momento en el que se
  /// toca el tilt (entrar o salir del modo). El tilt NUNCA se anima por tic: la
  /// perspectiva repinta la capa entera y hacerlo cada frame deja el mapa a 20
  /// fps.
  ///
  /// Si la fase no cambia no hace nada: es el guardado contra reencuadrar en cada
  /// fix del GPS.
  void activar(
    String? status, {
    LatLng? posicionConocida,
    double? rumboInicial,
  }) {
    if (_fase == status && _modo != ModoNavegacion.apagado) return;
    final estabaApagado = _modo == ModoNavegacion.apagado;
    _fase = status;

    if (status == null) {
      apagar();
      return;
    }

    // Siembra el rumbo al arrancar el viaje, no en cada cambio de fase: el
    // valor que llega es el ultimo del modo libre y solo sirve para el salto
    // inicial. Despues manda el GPS.
    if (estabaApagado && rumboInicial != null) {
      _rumboGps.sembrar(rumboInicial);
      _heading.sembrar(rumboInicial);
      // Orienta la camara YA, sin esperar al primer fix. [_recalcularObjetivo]
      // vuelve antes de tocar nada si todavia no llego ningun GPS, y sin esto
      // el mapa arrancaba mirando al norte para girar de golpe un segundo
      // despues, justo el salto que quiere evitar la siembra.
      _aplicarOrientacion();
    }

    // Siembra la posicion con la que ya se sabe, en vez de esperar al primer
    // fix de 1 Hz. Sin esto, [_pos] sigue valiendo el punto fijo por defecto de
    // `ApiConfig.defaultDriverLocation` (el centro de La Habana) y el mapa, y
    // con el el marcador del vehiculo, aparecen ahi en vez de donde esta el
    // coche. Se nota al aceptar un viaje parado: la flecha salta y parece que
    // desaparece.
    if (posicionConocida != null) _pos = posicionConocida;

    // El filtro no debe arrastrar muestras de la fase anterior. Si se conoce la
    // posicion se siembra con ella, para que el primer fix real no se mezcle con
    // un historial viejo.
    if (estabaApagado) {
      _filtroGps.reiniciar();
      _precisionMetros = null;
      if (posicionConocida != null) {
        _posicionFiltrada = _filtroGps.filtrar(
          posicionConocida,
          ahora: DateTime.fromMillisecondsSinceEpoch(_ahoraMs, isUtc: true),
        );
      } else {
        _posicionFiltrada = null;
      }
    }

    _modo = ModoNavegacion.siguiendo;
    _iniciarTicker();
    _activarMedicionFps();
    _recalcularObjetivo();
    notificar();
    debugPrint('[NAV] modo navegacion ACTIVADO fase=$status pos=$_pos');

    // Unico sitio donde se toca el tilt: entrar o salir del modo. Adentro la
    // rampa por frame se encarga sola.
    //
    // Se entra ya inclinado ([ApiConfig.tiltEntradaNavegacion]) en vez de
    // arrancar en 0 y subirlo con el primer fix. Recoger un viaje parado no
    // es momento de ver el mapa aplanarse y luego inclinarse: el conductor
    // esta quieto, mirando la calle, y el angulo le hace falta ya. Al arrancar
    // en movimiento, la rampa lo lleva igual al valor de velocidad en ~2 s.
    if (estabaApagado) {
      _tiltActual = _tiltDegradado
          ? ApiConfig.tiltReducidoPorRendimiento
          : ApiConfig.tiltEntradaNavegacion;
      _notificarCambioTilt();
    }
  }

  /// Corta el modo navegacion y deja el mapa como estaba.
  void apagar() {
    final estabaSiguiendo = _modo == ModoNavegacion.siguiendo;
    _modo = ModoNavegacion.apagado;
    _fase = null;
    _rumbo = null;
    _ruta = const [];
    _fixAjustado = null;
    _ajusteActual = null;
    _quietoDesdeMs = null;
    _enMarchaDesdeMs = null;
    _centroObjetivo = null;
    _rotacionObjetivo = null;
    _filtroGps.reiniciar();
    _posicionFiltrada = null;
    _precisionMetros = null;
    _ticker.stop();
    _desactivarMedicionFps();
    notificar();
    if (estabaSiguiendo) _notificarCambioTilt();
  }

  /// Detiene el modo navegacion al terminar o cancelarse el viaje.
  ///
  /// A diferencia de [apagar], aqui se deja la camara en el punto en el que
  /// estaba: si el mapa volviera de golpe al centro de La Habana seria jarringo.
  void finalizar() {
    _modo = ModoNavegacion.apagado;
    _fase = null;
    _rumbo = null;
    _ruta = const [];
    _fixAjustado = null;
    _ajusteActual = null;
    _enMarchaDesdeMs = null;
    _quietoDesdeMs = null;
    _filtroGps.reiniciar();
    _posicionFiltrada = null;
    _precisionMetros = null;
    _ticker.stop();
    notificar();
  }

  /// El usuario ha movido el mapa con la mano: suelta la camara.
  ///
  /// Se llama desde `onPositionChanged` cuando `hasGesture` es `true`. flutter_map
  /// marca con `hasGesture: false` sus propias llamadas, asi que `true` significa
  /// gesture del usuario sin ambiguedad.
  void usuarioExplorando() {
    if (_modo == ModoNavegacion.apagado) return;
    _modo = ModoNavegacion.explorando;
    _centroObjetivo = null;
    _rotacionObjetivo = null;
    _ticker.stop();
    notificar();
  }

  /// El usuario ha pulsado "Recentrar": vuelve al modo seguimiento.
  ///
  /// Recupera ademas el detalle de calle ([ApiConfig.zoomRecentrar]) y el angulo
  /// de ciudad ([ApiConfig.tiltRecentrar]). El zoom lo elige recentrar y no la
  /// fase porque el chofer que pulsa esto quiere ver la calle que tiene delante,
  /// no un encuadre de conjunto. El tilt se fuerza porque recentrar no cambia la
  /// velocidad, y por tanto el tilt adaptativo daria 0 justo en el momento en que
  /// mas falta hace la perspectiva.
  ///
  /// Sin viaje activo no hace nada: no hay modo navegacion al que volver, y la
  /// camara la lleva [NavCamera]. La excepcion es el movimiento en idle: si el
  /// chofer se esta desplazando sin carrera, el modo de conduccion esta vivo y
  /// recentrar debe recuperar el control, como durante un viaje.
  void recentrar() {
    // Sin viaje no hay modo navegacion al que volver: el mapa va en norte
    // arriba y lo lleva [NavCamera]. Con viaje, el rumbo sale del GPS + Kalman y
    // se conserva hasta el siguiente fix.
    if (!_hayViajeActivo) return;
    _modo = ModoNavegacion.siguiendo;
    _quietoDesdeMs = null;
    _enMarchaDesdeMs = null;
    _buffer.clear();
    _tiltForzado = ApiConfig.tiltRecentrar;
    _zoomForzado = ApiConfig.zoomRecentrar;
    _iniciarTicker();
    _recalcularObjetivo();
    _notificarCambioTilt();
    notificar();
  }

  /// Entra en el modo navegacion.
  ///
  /// Es el equivalente publico de [activar] con la semantica del enunciado: el
  /// `AnimationController` de [NavigationMapView] escucha [alCambiarTilt] y anima
  /// de 0 al objetivo adaptativo.
  void enterMode([String? status]) {
    _tiltDegradadoPorFpsAntesDeEntrar = _tiltDegradado;
    activar(status ?? _fase ?? 'in_progress');
  }

  /// Sale del modo navegacion.
  ///
  /// El orden importa y lo hace cumplir quien llama, no este metodo: primero hay
  /// que llamar a `MapController.rotate(0)` y despues a [exitMode], porque bajar
  /// el tilt no resetea la rotacion por si sola.
  void exitMode() {
    _tiltActual = ApiConfig.tiltDegradado;
    apagar();
  }

  /// Estado de degradacion previo a la entrada, para no perder un aviso ya
  /// mostrado si el dispositivo ya venia degradado.
  bool _tiltDegradadoPorFpsAntesDeEntrar = false;

  /// Si el tilt estaba degradado antes de la ultima [enterMode].
  ///
  /// Permite que el widget decida si tiene que avisar al usuario: si ya se
  /// degrado en una ventana anterior, el aviso se dio entonces.
  bool get tiltDegradadoAlEntrar => _tiltDegradadoPorFpsAntesDeEntrar;

  /// Se avisa de un cambio en el objetivo de tilt, para que el widget lo anime.
  ///
  /// Se dispara solo al entrar y al salir del modo, nunca por tic del GPS: es el
  /// unico sitio donde el `AnimationController` tiene permiso a repintar.
  void Function(double objetivo)? _alCambiarTilt;

  /// Registra el callback que anima el tilt.
  void alCambiarTilt(void Function(double objetivo)? fn) => _alCambiarTilt = fn;

  void _notificarCambioTilt() => _alCambiarTilt?.call(tiltObjetivo);

  /// Tilt que corresponde al modo navegacion, en grados.
  ///
  /// Es un valor FIJO de [ApiConfig.tiltNavegacion] (45) mientras la camara
  /// sigue al vehiculo, sea cual sea la velocidad o que haya viaje activo.
  /// Antes era adaptativo por velocidad ([ApiConfig.tiltObjetivoParaVelocidad]):
  /// al frenar en un semaforo el mapa se aplanaba y al acelerar volvia a
  /// levantarse, un doble salto en cada cruce. Con el angulo constante la
  /// perspectiva no se pierde al parar, que es justo lo que se pide: durante
  /// un viaje activo (o mientras el coche se mueve en idle) el mapa se queda
  /// inclinado siempre.
  double get tiltObjetivo {
    if (_modo != ModoNavegacion.siguiendo) return ApiConfig.tiltDegradado;
    if (_tiltDegradado) return ApiConfig.tiltReducidoPorRendimiento;
    return ApiConfig.tiltNavegacion;
  }

  /// Tilt vigente, ya rampingado, en grados.
  ///
  /// Es lo que aplica la perspectiva. NUNCA se asigna de golpe: [_rampearTilt]
  /// lo acerca al objetivo como mucho [ApiConfig.rampaTiltGradosPorSegundo]
  /// grados por segundo, de modo que acelerar o frenar no produce un tirón.
  double get tiltActual => _tiltActual;

  /// Tilt objetivo en grados. Lo consume la transicion de entrada al modo.
  double get tiltObjetivoActual => tiltObjetivo;

  /// `true` si el mapa esta mostrando la perspectiva.
  bool get tieneTilt => _tiltActual > 0.5;

  /// Velocidad filtrada en m/s, que es la unidad en la que decide el tilt.
  double get _velocidadMps => _buffer.velocidadFiltrada();

  /// Velocidad filtrada en m/s, en publica.
  ///
  /// La consume el detector de desvios, que necesita exactamente el mismo
  /// dato suavizado que usa el tilt. Si tomara la velocidad cruda del sensor,
  /// un aceleron de leitura daria un desvio que no existe.
  double get velocidadMps => _velocidadMps;

  /// FPS medidos, utiles para diagnosticar en el log.
  double get fps => _fps;

  /// Si la perspectiva se ha desactivado por rendimiento.
  bool get tiltDegradadoPorRendimiento => _tiltDegradado;

  /// Pasa el trazado de la ruta que se esta siguiendo.
  ///
  /// [ruta] es la geometria que se DIBUJA (puede caer a la recta de respaldo).
  /// [rutaParaMatching] es la polilinea real de calles, la misma que usa la
  /// pantalla para encajar la posicion. Si no se entrega, se usa [ruta].
  ///
  /// La orientacion de la camara sigue saliendo del rumbo GPS + Kalman; la
  /// geometria solo corrige DONDE esta el coche. Antes este metodo guardaba la
  /// ruta unicamente para diagnostico y el `_mapMatching` de este servicio se
  /// quedaba sin ruta: el marcador seguia yendo por los edificios aunque la
  /// pantalla ya publicara la posicion encajada al pasajero.
  void informarRuta(List<LatLng> ruta, {List<LatLng>? rutaParaMatching}) {
    _ruta = List<LatLng>.unmodifiable(ruta);
    _mapMatching.actualizarRuta(rutaParaMatching ?? ruta);
    // La geometria cambio: el encaje guardado pertenece a la ruta vieja. Se
    // fuerza recalcularlo con el proximo fix (o con el actual, en el proximo frame).
    _fixAjustado = null;
  }

  /// Entrega el anclaje a la calle más cercana calculado por el backend.
  ///
  /// Se usa SOLO mientras no hay ruta de viaje. Con ruta, el encaje manda la
  /// geometría del viaje y este valor queda guardado para cuando se acabe.
  void informarAnclajeCalle(AnclajeCalle? anclaje) {
    _anclajeCalle = anclaje;
    if (anclaje == null) {
      _mapMatchingCalle.actualizarRuta(const []);
      _geomAnclaje = null;
      _posicionAnclada = _posicionFiltrada;
      _fixAjustado = null;
      return;
    }

    if (_geomAnclaje == null || !_mismaGeom(_geomAnclaje!, anclaje.geom)) {
      _mapMatchingCalle.actualizarRuta(anclaje.geom);
      _geomAnclaje = List<LatLng>.unmodifiable(anclaje.geom);
    }
    // NO se toma `anclaje.punto` como posición absoluta. Antes el marcador se
    // congelaba en ese punto hasta que llegaba la respuesta siguiente (5 s o
    // más) y entonces daba un salto. Ahora se proyecta la posición filtrada
    // actual sobre la geometría de la calle, así el coche sigue avanzando por
    // la vía entre respuestas.
    _posicionAnclada = _calcularPosicionAnclada();
    _fixAjustado = null;
    // Una respuesta nueva de Supabase puede mover el objetivo aunque no llegue
    // ningún fix: se reanima el marcador también en ese caso.
    if (_posicionAnclada != null) _iniciarTicker();
    notificar();
  }

  /// Punto de la calle que debe dibujarse cuando no hay ruta de viaje.
  ///
  /// Usa el map-matching de la geometría corta que devuelve Supabase, no el
  /// punto del backend a secas: el marcador avanza por la vía con cada fix y un
  /// rebote contra un edificio no lo mete en la manzana. El punto publicado al
  /// backend no se toca nunca.
  LatLng? _calcularPosicionAnclada() {
    final real = _posicionFiltrada;
    final anclaje = _anclajeCalle;
    _ajusteAnclaje = null;
    if (real == null ||
        anclaje == null ||
        LocationService.distanceBetween(real, anclaje.punto) > 80.0) {
      return real;
    }
    final ajuste = _mapMatchingCalle.ajustar(
      real,
      rumbo: _rumbo ?? _rumboGps.rumbo,
      precisionMetros: _precisionMetros,
      velocidadKmh: _velocidadKmh,
    );
    _ajusteAnclaje = ajuste;
    return ajuste.enRuta
        ? ajuste.posicion
        : (_mapMatchingCalle.ultimoAjuste ?? real);
  }

  bool _mismaGeom(List<LatLng> a, List<LatLng> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Pide el anclaje sin bloquear el canal del GPS.
  ///
  /// La limitación de frecuencia vive en [CalleCercanaService]; aquí solo se
  /// evita que una respuesta antigua sobrescriba una posición ya alejada.
  void _pedirAnclajeCalle(LatLng real) {
    if (!pedirAnclajeAutomatico) return;
    final ahora = DateTime.now();
    final ultima = _ultimaPeticionAnclaje;
    // En marcha la calle que hay bajo el coche cambia rápido: 2 s. Parado o
    // lento el barrido de edificios no justifica pedir más, y 4 s ahorra red.
    final intervalo = _velocidadKmh >= 10
        ? const Duration(seconds: 2)
        : const Duration(seconds: 4);
    if (ultima != null && ahora.difference(ultima) < intervalo) {
      return;
    }
    _ultimaPeticionAnclaje = ahora;
    unawaited(CalleCercanaService.de(real).then((anclaje) {
      if (anclaje == null) return;
      final actual = _posicionFiltrada;
      if (actual == null ||
          LocationService.distanceBetween(real, actual) > 50.0) {
        return;
      }
      informarAnclajeCalle(anclaje);
    }));
  }

  // ---------------- datos ----------------

  void _alRecibirFix(GeoFix fix) {
    if (fix.mocked) return;

    _fix = fix;
    _fixAnterior = _fixAnterior ?? fix.position;

    // Se descarta el fix si entre los dos se ha movido mas de lo que un coche
    // puede hacer en el intervalo. Medido en el backend: a las 05:19:51 la
    // posicion salto de 23.1391 a 23.1277, un 1,2 km entre dos fixes seguidos. Un
    // salto asi no es movimiento, es un fix malo.
    //
    // Solo se marca: la posicion es real aunque el salto no lo sea, y lo que
    // decide el rumbo es la ruta, no este fix.
    final anterior = _fixAnterior;
    var salto = false;
    if (anterior != null) {
      final d = LocationService.distanceBetween(anterior, fix.position);
      final dt = _ultimoFixMs == null
          ? null
          : (_ahoraMs - _ultimoFixMs!) / 1000.0;
      final velocidadImplicita = (dt == null || dt <= 0.2) ? null : d / dt;
      if (velocidadImplicita != null &&
          velocidadImplicita > ApiConfig.velocidadMaximaGps) {
        salto = true;
      }
    }
    // Se refresca en cada fix: antes solo se ponia a `true`, asi que el
    // diagnostico `salto=` quedaba pegado para siempre y ocultaba si el fix
    // actual era bueno o malo.
    _fixConSalto = salto;
    _fixAnterior = fix.position;
    _ultimoFixMs = _ahoraMs;

    // Filtro de posicion. Se alimenta con TODOS los fixes, tambien con los que
    // dan un salto: es el filtro quien los rechaza y conserva la ultima
    // posicion buena, incluida su precision.
    // El filtro usa el mismo reloj monotono que la extrapolacion. Antes tomaba
    // `DateTime.now()`, asi que el `dt` que veia no era el del GPS (latencia,
    // reloj del test) y un hueco de 5 s podia parecer de milisegundos: la
    // prediccion no se corregia y el marcador se quedaba metros por delante.
    _posicionFiltrada = _filtroGps.filtrar(
      fix.position,
      ahora: DateTime.fromMillisecondsSinceEpoch(_ahoraMs, isUtc: true),
      accuracyMetros: fix.accuracy,
      velocidadKmh: fix.velocidadKmhSiHay,
    );
    _precisionMetros = _filtroGps.precisionMetros ?? fix.accuracy;

    // Sin ruta de viaje (chofer libre, o viaje aceptado al que aún no llegó el
    // trazado) no hay polilínea donde encajar. Se pide la vía más cercana a la
    // malla de Supabase y se dibuja sobre ella, nunca sobre los edificios.
    if (!_hayViajeActivo || !_mapMatching.tieneRuta) {
      final real = _posicionFiltrada!;
      _posicionAnclada = _calcularPosicionAnclada();
      // El encaje de este fix se reutiliza abajo en `_recalcularObjetivo`: dos
      // pasadas por muestra adelantarían la histeresis de cambio de calle.
      final ajusteAnclaje = _ajusteAnclaje;
      if (ajusteAnclaje != null) {
        _ajusteActual = ajusteAnclaje;
        _fixAjustado = fix;
      }
      if (ApiConfig.inMapArea(real)) _pedirAnclajeCalle(real);
    } else {
      _posicionAnclada = null;
    }

    // Rumbo por movimiento GPS + Kalman. Se ignora un fix con salto imposible
    // o con precision muy mala: su direccion es ruido y mete giros falsos en
    // intersecciones (el clasico "gira o sigue recto" por deriva del GPS).
    // null = precision desconocida (no bloquear; muchos dispositivos/tests).
    final accuracy = fix.accuracy;
    final precisionOk = accuracy == null || accuracy <= 35.0;
    if (!salto && precisionOk) {
      _rumboGps.actualizar(
        posicion: fix.position,
        velocidadKmh: fix.velocidadKmh,
        ahoraMs: _ahoraMs,
      );
    }

    // El buffer se sigue alimentando para leer la velocidad suavizada (la que
    // decide el zoom y el indicador). Si el fix no trae `speed`, se usa la
    // ultima velocidad conocida, NUNCA 0: un 0 congelaria la extrapolacion y el
    // marcador se veria parado entre fixes.
    final speedDelFix = fix.speedMps;
    if (speedDelFix != null) _ultimaVelocidadMps = speedDelFix;
    final speedMps = speedDelFix ??
        _ultimaVelocidadMps ??
        ((_filtroGps.velocidadKmh ?? 0.0) / 3.6);
    _buffer.add(
      rumbo: _rumboGps.rumbo ?? 0.0,
      velocidadMps: speedMps,
      tiempoMs: _ahoraMs,
    );

    // La cascada de rumbo recibe el fix crudo: el curso GPS manda en recta y la
    // IMU solo puentea en giros. Se pasa `fix.speedMps` (puede ser null) para
    // que el provider sepa que NO debe aprender sesgo en ese caso.
    _heading.informarFix(
      posicion: fix.position,
      velocidadMps: fix.speedMps,
      rumboGps: (!salto && precisionOk) ? _rumboGps.rumbo : null,
      ahoraMs: _ahoraMs,
      accuracyMetros: accuracy,
    );

    // Instante del ultimo fix en el reloj del servicio. La extrapolacion se
    // recalcula en cada frame, asi que mide el tiempo desde AQUI con el mismo
    // reloj monotono. Antes se guardaba la hora de LLEGADA del fix: el coche se
    // dibujaba siempre retrasado por la latencia de Android y, en cada fix,
    // retrocedia al punto medido y volvia a avanzar.
    //
    // `elapsedRealtimeMs` dice cuando se MIDIO. Los dos relojes son monotonos y
    // comparten base, asi que el desfase es constante; se calcula una vez y solo
    // se recalibra si se desvia mas de 2 s (reinicio del proceso, etc.).
    final servicioAhora = _ahoraMs;
    final medidoMs = fix.elapsedRealtimeMs;
    if (medidoMs != null) {
      final candidato = servicioAhora - medidoMs;
      final desfase = _desfaseRelojFixMs;
      if (desfase == null || (candidato - desfase).abs() > 2000) {
        _desfaseRelojFixMs = candidato;
      }
      final medicion = medidoMs + _desfaseRelojFixMs!;
      _ultimoFixRelojServicioMs =
          medicion <= servicioAhora ? medicion : servicioAhora;
    } else {
      _desfaseRelojFixMs = null;
      _ultimoFixRelojServicioMs = servicioAhora;
    }
    _gpsDebil = false;

    // El marcador se interpola por frame TAMBIÉN sin viaje: se arranca el mismo
    // ticker que mueve la cámara, que en modo libre se detenía solo.
    _iniciarTicker();

    if (_modo == ModoNavegacion.siguiendo) {
      _recalcularObjetivo();
      _revisarHisteresis(fix);
    }

    // Aviso de fix, UNA vez por posicion del GPS (1 Hz). Existe para el detector
    // de desvios, que cuenta "muestras" de GPS y por tanto tiene que correr al
    // ritmo del GPS. Antes se alimentaba desde [notificar], que se dispara en
    // cada frame del bucle de camara (~60 Hz): sus tres muestras consecutivas
    // se cumplian en 50 ms en vez de 3 s, y sus diez muestras de parado en 170 ms
    // en vez de 10 s. Con eso cualquier salto de posicion del GPS lanzaba un
    // POST de recalculo y la pausa por semaforo no pausaba nada.
    _actualizarGeometriaRumbo();
    _alFix?.call();

    notificar();
  }

  /// Registra el callback que se dispara con cada fix del GPS.
  ///
  /// A diferencia de [alCambiar], que es por frame y para repintar el mapa, este
  /// es por posicion del GPS. Lo que cuenta muestras del GPS (el detector de
  /// desvios) tiene que engancharse aqui, no ahi.
  void alFix(void Function()? fn) => _alFix = fn;

  void Function()? _alFix;

  /// Reloj monotono del servicio, en milisegundos.
  ///
  /// [Stopwatch] es monotono por definicion: no se ve afectado por el cambio de
  /// hora del movil ni por la zona horaria. `DateTime.now()` SI lo sufre, y aqui
  /// eso produciria intervalos negativos y decisiones de histeresis equivocadas,
  /// que es justo lo que no puede pasar en un mapa de conduccion.
  static final Stopwatch _reloj = Stopwatch()..start();

  /// Reloj falso, usado solo por las pruebas para avanzar sin esperar de verdad.
  @visibleForTesting
  static int? relojPruebaMs;

  /// Milisegundos monotonos desde que arranco el servicio.
  static int get _ahoraMs => relojPruebaMs ?? _reloj.elapsedMilliseconds;

  /// Duracion de un tramo, en milisegundos monotonos.
  static int _desde(int? desde) => desde == null ? 0 : _ahoraMs - desde;

  void _revisarHisteresis(GeoFix fix) {
    // Si el fix no trae `speed`, se usa la ultima conocida en vez de asumir que
    // el coche esta parado.
    final v = fix.speedMps ?? _ultimaVelocidadMps ?? 0.0;
    final ahora = _ahoraMs;

    if (v >= ApiConfig.velocidadMinimaHeading) {
      _quietoDesdeMs = null;
      _enMarchaDesdeMs ??= ahora;
      // Si el usuario habia cogido el mapa y el coche lleva mas de 3 s en
      // marcha, se vuelve al follow solo: estaba mirando el barrio, no
      // conduciendo.
      if (_modo == ModoNavegacion.explorando &&
          v >= ApiConfig.velocidadReactivarFollow &&
          _desde(_enMarchaDesdeMs) >=
              ApiConfig.antiguedadReactivar.inMilliseconds) {
        _modo = ModoNavegacion.siguiendo;
        _centroObjetivo = null;
        _iniciarTicker();
        _recalcularObjetivo();
        notificar();
      }
    } else {
      _enMarchaDesdeMs = null;
      _quietoDesdeMs ??= ahora;
    }
  }

  // ---------------- objetivo de camara ----------------

  void _recalcularObjetivo() {
    final fix = _fix;
    if (fix == null) return;

    final v = _buffer.velocidadFiltrada();
    _velocidadKmh = v * 3.6;

    // Posición dibujada. Se encaja la posición YA FILTRADA sobre la geometría
    // de la calle mientras el vehículo va en ruta. Si se desvía, el map-matching
    // devuelve la posición real con `enRuta = false` y el marcador deja de
    // arrastrarse por la polilínea vieja sin esperar al recálculo.
    // El encaje se calcula una vez por fix; la extrapolación se refresca en
    // cada frame con el mismo punto ya encajado.
    // Con viaje y ruta se encaja sobre el trazado del viaje; sin ruta se usa la
    // geometría de la calle que devolvió Supabase. Así el avance entre fixes
    // sigue la vía en los dos casos y no corta manzanas.
    _matchingActual = _anclajeCalle != null &&
            (!_hayViajeActivo || !_mapMatching.tieneRuta)
        ? _mapMatchingCalle
        : _mapMatching;

    if (!identical(fix, _fixAjustado)) {
      _ajusteActual = (_matchingActual ?? _mapMatching).ajustar(
        posicionFiltrada,
        // El map-matching usa el rumbo de la CASCADA (GPS, IMU, calle o ruta),
        // no solo el del Kalman: en una esquina lenta el rumbo GPS todavia
        // apunta a la calle vieja y `_rumboCompatible` rechazaba el tramo nuevo,
        // dejando la histeresis de 2 fixes que se veia como coche clavado en el
        // vertice. Con el rumbo de la geometria/IMU el tramo se acepta en el acto.
        rumbo: _rumbo ?? _rumboGps.rumbo,
        precisionMetros: _precisionMetros,
        velocidadKmh: _velocidadKmh,
      );
      _fixAjustado = fix;
    }
    final ajuste = _ajusteActual;
    if (ajuste == null) return;
    _pos = _extrapolar(ajuste, fix);

    // El recentrar solo impone tilt y zoom mientras el vehiculo siga parado.
    // En cuanto arranca, manda la velocidad y la vista vuelve a ser adaptativa;
    // si no, el forzado se congelaria para siempre (zoom 19, el mismo de la
    // navegacion).
    if (v >= ApiConfig.velocidadMinimaTilt &&
        (_tiltForzado != null || _zoomForzado != null)) {
      _tiltForzado = null;
      _zoomForzado = null;
      _notificarCambioTilt();
    }

    // Rumbo. La cascada (GPS -> IMU -> calle -> ruta) vive en
    // [HeadingProvider]; aqui solo se refrescan sus dos fuentes de geometria
    // y se aplica lo que devuelva.
    _actualizarGeometriaRumbo();
    _aplicarOrientacion();

    // Zoom de la fase. Al ir a 30 km/h o mas se ALEJA un nivel (zoom out),
    // filosofia tipo Google Maps/Waze: con velocidad el conductor necesita
    // horizonte, no el detalle de calle. Parado o lento se mantiene la fase.
    var z = ApiConfig.zoomParaFase(status: _fase);
    if (v >= ApiConfig.velocidadParaZoomRapido) {
      z -= 1;
    }
    // El recentrar impone su zoom mientras el GPS siga sin velocidad.
    final zoomForzado = _zoomForzado;
    if (zoomForzado != null && v < ApiConfig.velocidadMinimaTilt) {
      z = zoomForzado;
    }
    // Suelo y techo a 20: zoom de calle siempre, tambien al acelerar. La resta
    // por velocidad queda neutralizada por el clamp y se conserva solo para no
    // perder el gancho si algun dia se vuelve a permitir alejar la vista.
    _zoomObjetivo = z.clamp(
      ApiConfig.zoomSueloNavegacion,
      ApiConfig.zoomTechoNavegacion,
    );

    // La rotacion sale de [_aplicarOrientacion]. Con viaje es el rumbo del GPS +
    // Kalman; sin viaje es 0 (norte arriba).
    //
    // Con el vehiculo parado el mapa CONGELA la ultima orientacion estable en
    // vez de apagarse: en un semaforo el chofer quiere seguir viendo hacia donde
    // avanza, no que el mapa le salte al norte. La cascada ya hace esa
    // congelacion (por debajo de 0,8 m/s no hay rumbo GPS nuevo y la IMU solo
    // aprende el sesgo) y [_rumboRetenido] cubre el arranque.
    _centroObjetivo = _pos;

    // Traza de la camara: una linea cada vez que el objetivo cambia de verdad.
    // Es lo que dice si el heading-up tiene datos con los que trabajar o si se
    // queda clavado en el norte porque nunca llega un rumbo. `fuente` indica
    // cual de las cuatro fuentes de la cascada esta mandando.
    final fuente = _heading.leer().fuente.name;
    final clave =
        '${_rotacionObjetivo?.toStringAsFixed(0)}|'
        '${_rotacionActual?.toStringAsFixed(0)}|'
        '${_rumboRetenido?.toStringAsFixed(0)}|'
        '$fuente|'
        '$_contadorTics|${_ticker.isActive}|'
        '${_tiltActual.toStringAsFixed(0)}|${z.toStringAsFixed(1)}';
    if (clave != _trazaCamara) {
      _trazaCamara = clave;
      TrazaFichero.instancia.escribir(
        '[NAV] rotacion=${_rotacionObjetivo?.toStringAsFixed(0)} '
        'actual=${_rotacionActual?.toStringAsFixed(0)} '
        'ruta=${_ruta.length} '
        'viaje=$_hayViajeActivo '
        'fuente=$fuente '
        'retenido=${_rumboRetenido?.toStringAsFixed(0)} '
        'tics=$_contadorTics act=${_ticker.isActive} '
        'salto=$_fixConSalto '
        'v=${v.toStringAsFixed(1)} tilt=${_tiltActual.toStringAsFixed(0)} '
        'zoom=${_zoomObjetivo ?? z}',
      );
    }
  }

  /// Ultima combinacion de camara registrada en la traza, para no repetir linea.
  String? _trazaCamara;

  /// Cuantos tics ha corrido el bucle de camara desde que arranco el modo.
  ///
  /// Solo diagnostico. La rotacion aplicada solo se interpola en [_alTic], asi
  /// que si este numero no crece mientras la traza si que cambia, es que las
  /// lineas vienen de la llegada de fixes y el bucle no esta corriendo: la
  /// camara se queda con el ultimo valor, o en null, y el mapa no rota.
  int _contadorTics = 0;
  int get contadorTics => _contadorTics;

  /// Mueve el tilt vigente hacia el objetivo sin pasarse.
  ///
  /// El objetivo depende de la velocidad y por eso cambia de forma continua,
  /// pero el valor aplicado va con rampa de
  /// [ApiConfig.rampaTiltGradosPorSegundo]. Sin esta rampa, entrar y salir de un
  /// semaforo a 40 km/h cambiaria el angulo de golpe y se veria como un jerk.
  ///
  /// El reloj es monotono y se avanza por frame, no por fix del GPS: asi la
  /// rampa dura lo mismo a 1 Hz que a 60 Hz.
  void _rampearTilt(Duration elapsed) {
    final objetivo = tiltObjetivo;
    final delta = objetivo - _tiltActual;
    if (delta.abs() < 0.1) {
      _tiltActual = objetivo;
      return;
    }
    final dt = (elapsed.inMicroseconds / 1e6).clamp(0.0, 0.1);
    final maximo = ApiConfig.rampaTiltGradosPorSegundo * dt;
    _tiltActual += delta.clamp(-maximo, maximo);
  }

  /// Avanza la posicion entre fixes para que el mapa no se congele.
  ///
  /// La posicion es 100% GPS. El avance entre dos fixes usa:
  ///  * la velocidad del GPS (ultima conocida si el fix no trae `speed`), y
  ///  * el rumbo del **curso sobre el suelo del GPS**, nunca el de la IMU.
  ///
  /// Con viaje y ruta se avanza por la geometria ordenada del viaje, que
  /// mantiene el coche pegado a la calle. Sin ruta, o fuera de ella, se avanza
  /// en la direccion real del movimiento GPS: usar la geometria de la calle
  /// libre arrastraba el coche al reves cuando el `geom` de OSM venia invertido.
  LatLng _extrapolar(PuntoRuta ajuste, GeoFix fix) {
    final desde = _ultimoFixRelojServicioMs;
    if (desde == null) return ajuste.posicion;

    final dtReal = (_ahoraMs - desde) / 1000.0;
    _gpsDebil = dtReal >= _avisoGpsDebilSegundos;

    if (dtReal <= 0) return ajuste.posicion;

    final vMps = _velocidadParaAvance(fix);
    if (vMps <= 0.2) return ajuste.posicion;

    final metros = _distanciaExtrapolada(vMps, dtReal);
    if (metros <= 0) return ajuste.posicion;

    // Solo la ruta del VIAJE esta ordenada y tiene sentido de circulacion. La
    // calle libre de Supabase (`_mapMatchingCalle`) no: su tramo puede estar
    // digitado al reves y `avanzar` moveria el coche hacia atras.
    final avanzaPorRuta =
        _hayViajeActivo &&
        _mapMatching.tieneRuta &&
        identical(_matchingActual, _mapMatching) &&
        ajuste.enRuta;
    if (avanzaPorRuta) {
      return _mapMatching.avanzar(ajuste, metros);
    }

    // Fuera de ruta: avance recto con el ultimo curso GPS, con tope para no
    // inventar una posicion lejana si el GPS se pierde. Sin curso GPS no se
    // avanza: es preferible congelar un instante a derivar de lado con la IMU.
    final rumbo = _rumboGps.rumbo;
    if (rumbo == null) return ajuste.posicion;
    final metrosFuera = math.min(metros, _avanceFueraRutaMaximoMetros);
    if (metrosFuera <= 0) return ajuste.posicion;
    return _desplazar(
      ajuste.posicion,
      rumbo,
      metrosFuera,
    );
  }

  /// Velocidad usada para avanzar entre fixes, en m/s.
  ///
  /// Prioriza la velocidad suavizada del buffer; si aun no hay, la ultima del
  /// GPS y, en ultimo caso, la que observo el filtro por desplazamiento.
  double _velocidadParaAvance(GeoFix fix) {
    final filtrada = _buffer.velocidadFiltrada();
    if (filtrada > 0.2) return filtrada;
    final ultima = _ultimaVelocidadMps;
    if (ultima != null && ultima > 0.2) return ultima;
    final delFix = fix.speedMps;
    if (delFix != null && delFix > 0.2) return delFix;
    return (_filtroGps.velocidadKmh ?? 0.0) / 3.6;
  }

  /// Desplaza [punto] [metros] en la direccion [rumbo] (0 = norte, horario).
  static LatLng _desplazar(LatLng punto, double rumbo, double metros) {
    const metrosPorGrado = 111320.0;
    final rad = rumbo * math.pi / 180.0;
    final cosLat =
        math.cos(punto.latitude * math.pi / 180.0).abs().clamp(0.01, 1.0);
    return LatLng(
      punto.latitude + metros * math.cos(rad) / metrosPorGrado,
      punto.longitude + metros * math.sin(rad) / (metrosPorGrado * cosLat),
    );
  }

  /// Metros que debe avanzar el marcador tras [dt] segundos a [vMps].
  ///
  /// Hasta [_extrapolacionDecaimientoDesde] avanza a velocidad plena; despues
  /// la velocidad estimada cae linealmente hasta 0 en [_extrapolacionMaxima].
  /// El resultado es la integral de esa rampa, no `v * dt`: multiplicar por dt
  /// haria que al llegar al tope el punto retrocediera hacia el ultimo fix.
  static double _distanciaExtrapolada(double vMps, double dt) {
    if (dt <= 0 || vMps <= 0) return 0;
    final t0 = _extrapolacionDecaimientoDesde;
    final tm = _extrapolacionMaxima;
    if (dt <= t0) return vMps * dt;
    final extra = math.min(dt, tm) - t0;
    if (extra <= 0) return vMps * t0;
    final factorMedio = 1 - extra / (2 * (tm - t0));
    return vMps * (t0 + extra * factorMedio);
  }

  // Avance estimado en linea recta eliminado: usaba el rumbo de la IMU y
  // derivaba perpendicularmente con el movil inclinado. Ahora [_extrapolar]
  // avanza con el curso GPS o por la ruta ordenada del viaje.

  // ---------------- rumbo por movimiento GPS ----------------

  /// Vuelca a la cascada las fuentes de geometria disponibles.
  ///
  /// * **Ruta**: solo con viaje, ruta OSRM viva y el coche encajado EN ella.
  ///   `_rumboPorRuta` no se toca; sigue midiendo la tangente a 15 m.
  /// * **Calle**: el anclaje de `streets`, solo si el coche esta encajado y a
  ///   menos de 20 m del punto que devolvio el backend (lo comprueba el provider).
  ///
  /// Fuera de ambos casos la cascada continua con la IMU o el GPS adaptativo.
  void _actualizarGeometriaRumbo() {
    final rumboRuta = _hayViajeActivo && _mapMatching.tieneRuta
        ? _rumboPorRuta()
        : null;
    final ajuste = _ajusteAnclaje;
    // Sin viaje, la calle anclada es la referencia absoluta del modo libre.
    // `ajuste.distanciaMetros` es la distancia REAL del GPS actual a la
    // geometria cacheada; `anclaje.distanciaMetros` era la del punto donde se
    // pidio el anclaje y crecia sola al avanzar, provocando el vaiven
    // calle -> IMU -> calle cada pocos segundos.
    final rumboCalle = !_hayViajeActivo && ajuste != null && ajuste.enRuta
        ? rumboPorCalleAnclada
        : null;
    _heading.actualizarGeometria(
      rumboRuta: rumboRuta,
      rumboCalle: rumboCalle,
      distanciaAnclajeMetros: ajuste?.distanciaMetros,
    );
  }

  /// Aplica la orientacion que resuelve la cascada de [HeadingProvider].
  ///
  /// La integracion de sensores y el respaldo GPS viven en el provider; aqui
  /// solo se guarda el objetivo de rotacion. Sin viaje no se orienta la camara
  /// del servicio (lo hace la pantalla en modo libre), pero la cascada se sigue
  /// alimentando para no perder el rumbo al aceptar un viaje.
  void _aplicarOrientacion() {
    if (!_hayViajeActivo) {
      _rumbo = null;
      _rotacionObjetivo = 0.0;
      return;
    }

    final medido = _heading.leer().rumbo;
    if (medido != null) {
      _rumboRetenido = medido;
      _rumbo = medido;
      _rotacionObjetivo = normalizarGrados(medido);
      return;
    }

    _rumbo = null;
    _rotacionObjetivo = normalizarGrados(
      _rumboRetenido ?? _rotacionActual ?? 0.0,
    );
  }

  /// Rumbo derivado de la geometria de la ruta/ajuste actual.
  ///
  /// Se usa solo como respaldo cuando el GPS no da un bearing confiable. La
  /// ruta ya conoce si el trayecto gira o sigue recto en una interseccion.
  double? _rumboPorRuta() {
    final matching = _matchingActual ?? _mapMatching;
    final ajuste = _ajusteActual;
    if (matching.tieneRuta && ajuste != null && ajuste.enRuta) {
      final adelante = matching.avanzar(ajuste, 15.0);
      final d = LocationService.distanceBetween(ajuste.posicion, adelante);
      if (d >= 3.0) {
        return LocationService.bearingBetween(ajuste.posicion, adelante);
      }
    }
    // Sin ajuste dentro de la ruta no hay tangente de viaje. La calle anclada
    // NO se devuelve aqui: viaja por `rumboCalle`, donde el provider le
    // desambigua los 180 grados del `geom` de OSM. Si se colara como `ruta`,
    // tendria prioridad absoluta y volveriamos a los saltos.
    return null;
  }

  /// Respaldo de rumbo para modo libre (sin viaje): geometria de la calle
  /// encajada. `null` si no hay anclaje confiable.
  double? get rumboPorCalleAnclada {
    final anclaje = _ajusteAnclaje;
    if (anclaje == null || !anclaje.enRuta) return null;
    final adelante = _mapMatchingCalle.avanzar(anclaje, 12.0);
    final d = LocationService.distanceBetween(anclaje.posicion, adelante);
    if (d < 3.0) return null;
    return LocationService.bearingBetween(anclaje.posicion, adelante);
  }

  /// Visible para las pruebas: rumbo suavizado que orienta el mapa.
  @visibleForTesting
  double? get rumboGps => _rumboGps.rumbo;

  // ---------------- bucle de render ----------------

  void _iniciarTicker() {
    if (!_ticker.isActive) {
      _reiniciarDeltaVisual = true;
      _ticker.start();
    }
  }

  /// Un frame del suavizado del marcador.
  ///
  /// El objetivo salta a 1 Hz con el GPS y cada varios segundos con el anclaje
  /// de la calle; aquí se recorre ese camino en ~0,3 s con exponencial por
  /// tiempo, así que el salto no se ve. Si la distancia es enorme se recoloca
  /// sin interpolar: eso es un reinicio de la app, no un movimiento del coche.
  ///
  /// Devuelve `true` mientras quede camino por recorrer, para que [_alTic]
  /// sepa si debe seguir pidiendo frames cuando no hay viaje (la cámara libre
  /// no necesita animación).
  bool _alTicVisual(Duration elapsed) {
    if (_reiniciarDeltaVisual) {
      _ultimoTicVisualMicros = elapsed.inMicroseconds;
      _reiniciarDeltaVisual = false;
    }
    // En TODOS los modos el objetivo es [_pos], la posicion extrapolada entre
    // fixes. Antes sin viaje era `posicionAnclada`, que solo cambia al llegar un
    // fix o una respuesta de Supabase: el marcador avanzaba ~0,3 s y se quedaba
    // clavado el resto del segundo. Ese era el "congelamiento" en recta.
    final objetivo = _fix == null ? posicionAnclada : _pos;
    final actual = _posicionVisual;
    if (actual == null ||
        LocationService.distanceBetween(actual, objetivo) >
            _saltoMarcadorMaximoMetros) {
      final cambia = actual == null ||
          LocationService.distanceBetween(actual, objetivo) > 1e-4;
      _posicionVisual = objetivo;
      if (cambia) notificar();
      return false;
    }

    final distancia = LocationService.distanceBetween(actual, objetivo);
    if (distancia < 0.02) {
      // Ya está encima: se iguala y no se notifica para no repintar parado.
      _posicionVisual = objetivo;
      return false;
    }

    final micros = elapsed.inMicroseconds;
    final dt = ((micros - _ultimoTicVisualMicros) / 1e6).clamp(0.0, 0.1);
    _ultimoTicVisualMicros = micros;
    final k = 1 - math.exp(-dt / _suavizadoMarcadorSegundos);
    _posicionVisual = LatLng(
      actual.latitude + (objetivo.latitude - actual.latitude) * k,
      actual.longitude + (objetivo.longitude - actual.longitude) * k,
    );
    notificar();
    return true;
  }

  /// Un tic del bucle de animacion. Mueve el marcador siempre y la camara solo
  /// cuando el chofer no ha cogido el mapa con la mano.
  void _alTic(Duration elapsed) {
    // La posicion extrapolada se recalcula en cada frame en TODOS los modos,
    // tambien con el chofer libre. Es barato: el map-matching solo se repite
    // cuando cambia el fix; aqui solo se avanza por la geometria.
    _recalcularObjetivo();
    final suavizadoPendiente = _alTicVisual(elapsed);
    if (_modo != ModoNavegacion.siguiendo) {
      // Sin viaje no hay camara que animar; se cortan los frames en cuanto el
      // marcador alcanza al objetivo para no gastar bateria parado.
      if (!suavizadoPendiente) _ticker.stop();
      return;
    }
    _contadorTics++;

    final centroObjetivo = _centroObjetivo;
    final zoomObjetivo = _zoomObjetivo;
    final rotacionObjetivo = _rotacionObjetivo;
    if (centroObjetivo == null || zoomObjetivo == null) return;

    if (_centroActual == null) {
      // Primer tick tras arrancar el modo: se coloca sin interpolar, o la
      // camara haria un barrido largo desde donde el usuario la dejo.
      _centroActual = centroObjetivo;
      _zoomActual = zoomObjetivo;
      _rotacionActual = rotacionObjetivo;
    } else {
      // Interpolacion exponencial. Se pondera por el tiempo real del frame y no
      // por un factor fijo: asi la velocidad de la camara es la misma a 30 fps
      // que a 60.
      final dt = (elapsed.inMicroseconds / 1e6).clamp(0.0, 0.1);
      final k = 1 - math.pow(1 - _respuesta, dt * 60).toDouble();

      final ca = _centroActual!;
      _centroActual = LatLng(
        ca.latitude + (centroObjetivo.latitude - ca.latitude) * k,
        ca.longitude + (centroObjetivo.longitude - ca.longitude) * k,
      );

      final za = _zoomActual!;
      _zoomActual = za + (zoomObjetivo - za) * k;

      final ra = _rotacionActual;
      if (ra != null && rotacionObjetivo != null) {
        final d = deltaCorto(ra, rotacionObjetivo);
        if (d.abs() >= ApiConfig.deadbandRotacion) {
          final kRot = 1 - math.pow(1 - _respuestaRotacion, dt * 60).toDouble();
          // El limitador convierte un escalon de rumbo en un giro visible: da
          // igual que el objetivo cambie 80 grados de un fix al siguiente, la
          // camara nunca gira mas rapido de lo que un coche puede doblar.
          final maxPaso =
              _velocidadAngularMaximaGradosPorSegundo * dt;
          final paso = (d * kRot).clamp(-maxPaso, maxPaso).toDouble();
          _rotacionActual = normalizarGrados(ra + paso);
        }
      } else {
        _rotacionActual = rotacionObjetivo;
      }
    }

    // El tilt se rampea con el reloj del frame, nunca por fix del GPS.
    _rampearTilt(elapsed);

    // El widget lee estos valores y aplica `move` + `rotate` una vez por frame.
    notificar();
  }

  // ---------------- rendimiento ----------------

  /// Registra la medicion de FPS por `SchedulerBinding`.
  ///
  /// Se usa el callback del framework y no un reloj propio porque es el unico
  /// que ve los tiempos reales de construccion de cada frame, incluidos los que
  /// se pierden antes de llegar al `Ticker`.
  ///
  /// En un binding de test la asercion de `addTimingsCallback` falla, porque el
  /// binding de `flutter_test` gestiona los timings por su cuenta. La medicion
  /// se salta ahi en lugar de romper: en tests no hay FPS que vigilar.
  void _activarMedicionFps() {
    if (!_timingsDisponibles) return;
    _desactivarMedicionFps();
    SchedulerBinding.instance.addTimingsCallback(_callbackTimings);
  }

  void _desactivarMedicionFps() {
    if (!_timingsDisponibles) return;
    SchedulerBinding.instance.removeTimingsCallback(_callbackTimings);
  }

  /// `true` si `addTimingsCallback` va a funcionar en este binding.
  static bool get _timingsDisponibles {
    if (kIsWeb) return false;
    // `flutter_test` sustituye el binding por uno que ya entrega las medidas de
    // frame por otra via; ahi el callback nativo no se puede instalar.
    return !SchedulerBinding.instance.runtimeType.toString().contains('Test');
  }

  /// Acumula las duraciones de frame y decide si degrada la perspectiva.
  ///
  /// Criterio: por debajo de [ApiConfig.fpsMinimoTilt] durante mas de
  /// [ApiConfig.antiguedadDegradacion] se apaga el tilt, y se recupera al
  /// superar [ApiConfig.fpsRecuperacionTilt] durante
  /// [ApiConfig.antiguedadRecuperacion]. Los dos margenes son deliberados: sin
  /// ellos la perspectiva entraria y saldria en cada cambio de carga.
  void _callbackTimings(List<FrameTiming> timings) {
    if (timings.isEmpty) return;

    var us = <int>[0];
    for (final t in timings) {
      us[0] += t.totalSpan.inMicroseconds;
    }
    if (us[0] <= 0) return;
    final fpsMuestra = 1000.0 / ((us[0] / timings.length) / 1000.0);

    // Media movil: un frame perdido no debe degradar la perspectiva.
    _fps = _fpsMedia == 0 ? fpsMuestra : _fpsMedia * 0.7 + fpsMuestra * 0.3;
    _evaluarFps();
  }

  /// Aplica los umbrales sobre el FPS actual.
  ///
  /// Vive aparte para que [informarFps] pueda reutilizarla en las pruebas.
  void _evaluarFps() {
    if (_fps < ApiConfig.fpsMinimoTilt) {
      _altoFpsDesdeMs = null;
      _bajoFpsDesdeMs ??= _ahoraMs;
      if (!_tiltDegradado &&
          _desde(_bajoFpsDesdeMs) >=
              ApiConfig.antiguedadDegradacion.inMilliseconds) {
        _tiltDegradado = true;
        _avisarDegradacion(true);
        notificar();
      }
      return;
    }

    _bajoFpsDesdeMs = null;
    if (_fps > ApiConfig.fpsRecuperacionTilt) {
      _altoFpsDesdeMs ??= _ahoraMs;
      if (_tiltDegradado &&
          _desde(_altoFpsDesdeMs) >=
              ApiConfig.antiguedadRecuperacion.inMilliseconds) {
        _tiltDegradado = false;
        _avisarDegradacion(false);
        notificar();
      }
    } else {
      _altoFpsDesdeMs = null;
    }
  }

  /// Inyecta FPS medidos, para las pruebas.
  ///
  /// Permite simular 20 fps sin depender del rendimiento real de la maquina, y
  /// comprobar que la degradacion se produce tras el tiempo exigido.
  @visibleForTesting
  void informarFps(double fps) {
    _fps = fps;
    _evaluarFps();
  }

  /// Inyecta un fix del GPS como si llegara del canal nativo.
  ///
  /// Permite probar el rumbo GPS + Kalman sin depender del plugin de ubicacion
  /// ni del canal de plataforma. El servicio usa su reloj monotono igual que en
  /// produccion; lo que el test controla es la posicion y la velocidad.
  @visibleForTesting
  void informarFix(GeoFix fix) => _alRecibirFix(fix);

  /// Avanza un frame del bucle de camara sin depender del [Ticker] real.
  ///
  /// En un test de widgets el Ticker solo corre si el servicio quedo como
  /// instancia activa ([iniciar] arranca ademas el GPS real). Con esto los
  /// tests de interpolacion/limitador de rotacion son deterministas.
  @visibleForTesting
  void avanzarFrame(Duration elapsed) => _alTic(elapsed);

  // ---------------- estado para el widget ----------------

  void Function()? _alCambiar;

  /// Se registra el callback que repinta el mapa.
  void alCambiar(void Function()? fn) => _alCambiar = fn;

  void notificar() => _alCambiar?.call();

  /// Centro ya interpolado que el mapa debe tener ahora mismo.
  LatLng? get centroActual => _centroActual;

  /// Zoom ya interpolado que el mapa debe tener ahora mismo.
  double? get zoomActual => _zoomActual;

  /// Rotacion ya interpolada, en grados.
  ///
  /// Se interpola por el camino angular mas corto: de 350 a 10 son +20 grados.
  /// Sin esto el mapa "daria la vuelta" en cada cruce. El deadband evita tocar
  /// nada por variaciones de decimas de grado, que si no redibujan los tiles y
  /// hacen que el mapa tiemble.
  double? get rotacionActual => _rotacionActual;

  /// `true` si la camara debe seguir al vehiculo.
  bool get debeSeguir => _modo == ModoNavegacion.siguiendo;

  /// Velocidad actual en km/h, para el indicador de la interfaz.
  double get velocidadActual => _velocidadKmh;

  /// `true` si el GPS nativo deberia seguir activo.
  ///
  /// El nativo se pausa solo tras 10 s parado, pero el servicio lo refleja para
  /// el indicador de la interfaz.
  bool get gpsPausado => _velocidadKmh < 1.0;
}
