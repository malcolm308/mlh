import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../api_config.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/api_service.dart';
import '../services/cancellation_service.dart';
import '../services/conectividad_service.dart';
import '../services/demand_zones_service.dart';
import '../services/estado_flotante_controller.dart';
import '../widgets/driver_map/driver_idle_layouts.dart';
import '../widgets/driver_map/trip_request_layout.dart';
import '../widgets/estado_flotante/estado_flotante_overlay.dart';
import '../widgets/estado_flotante/widget_red.dart';
import '../widgets/menu_lateral_chofer.dart';
import '../services/address_service.dart';
import '../services/nav_camera.dart';
import '../services/vehicle_types_service.dart';
import '../services/location_service.dart';
import '../services/map_matching_service.dart';
import '../services/navigation_mode_service.dart';
import '../services/offline_fare_service.dart';
import '../services/offline_trip_store.dart';
import '../services/osrm_service.dart';
import '../models/estado_red.dart';
import '../models/geo_fix.dart';
import '../services/route_recalculation_service.dart';
import '../services/trip_notification_service.dart';
import '../services/update_service.dart';
import '../notifications/notification_store.dart';
import '../notifications/notifications_screen.dart';
import '../services/ofertas_background_service.dart';
import '../services/token_store.dart';
import '../services/asistente_ruta.dart';
import '../services/camara_libre.dart';
import '../services/filtro_gps.dart';
import '../services/gyro_source.dart';
import '../services/heading_filter.dart';
import '../services/heading_provider.dart';
import '../services/ws_chofer.dart';
import '../services/whatsapp_service.dart';
import '../theme/app_theme.dart';
import '../widgets/navigation_map_view.dart';
import '../widgets/slide_to_confirm.dart';
import '../widgets/asistente_ruta.dart';
import '../widgets/cancel_reason_dialog.dart';
import '../widgets/cancel_trip_dialog.dart';
import '../widgets/trip_info_panel.dart';
import '../widgets/ui/glass_sheet.dart';
import '../widgets/ui/scrollable_address.dart';
import '../widgets/ui/warning_box.dart';
import 'blocked_passengers_screen.dart';
import 'bonificaciones_screen.dart';
import 'driver_profile_screen.dart';
import 'driver_settings_screen.dart';
import 'driver_fondo_screen.dart';
import 'garage_screen.dart';
import 'history_screen.dart';
import 'support_screen.dart';
import '../services/traza_fichero.dart';

class DriverHomeScreen extends StatefulWidget {
  final ApiService api;
  final DriverProfile profile;
  final String driverId;

  const DriverHomeScreen({
    super.key,
    required this.api,
    required this.profile,
    required this.driverId,
  });

  @override
  State<DriverHomeScreen> createState() => _DriverHomeScreenState();
}

/// Un aviso de «viaje ya no está activo» solo tiene sentido cuando el chofer
/// tocó una notificación o llegó un evento nuevo. Las asignaciones que la app
/// recupera sola de `SharedPreferences` pueden quedar de un viaje que cerró
/// mientras estaba en segundo plano: avisar ahí hace creer que existe una
/// solicitud que nunca se hizo.
bool debeAvisarViajeInactivo({required bool asignacionRecuperada}) =>
    !asignacionRecuperada;

/// Desenlace de una oferta que dejo de venir en el sondeo del chofer.
///
/// El sondeo solo dice "ya no esta". Antes de acusar a nadie se consulta el
/// estado real y este enum guarda el veredicto: expirar y ser tomada por otro
/// son desenlaces distintos y la UI no puede tratarlos igual.
enum _FinOferta { tomadaPorOtro, expirada, cancelada, esMia, desconocida }

class _DriverHomeScreenState extends State<DriverHomeScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// Respaldo del plazo de una oferta cuando el backend no manda
  /// `offer_expires_in_secs`. Es el MISMO tiempo unico de solicitud del viaje
  /// (360 s): antes eran 20 s locales y la tarjeta se cerraba antes que la
  /// condicion real del servidor.
  static const int _offerLimitSecs = 360;
  static const int _lostCloseSecs = 5;

  /// Máximo de antigüedad de un viaje 'accepted' para restaurarlo al abrir.
  ///
  /// En Cuba la red se cae y los móviles se apagan a media carrera. Un
  /// 'accepted' reciente (menos de este tiempo) es una carrera legítima que
  /// el chofer estaba siguiendo y se restaura tal cual. Uno más viejo es un
  /// viaje huérfano (el pasajero se fue, la app de cliente se quedó sin red,
  /// el chofer cerró la suya...): se libera solo para que no quede atascado
  /// con un fantasma que no puede completar ni cancelar.
  static const int _maxAcceptedAgeMinutes = 15;

  /// Marcador del viaje activo en `SharedPreferences`. No guarda el viaje
  /// entero (la fuente de verdad es el backend), solo el par id + timestamp
  /// con el que medir la antigüedad de un 'accepted' cuando el backend no
  /// manda `requested_at`.
  static const String _prefViajeTrip = 'viaje_activo_trip';
  static const String _prefViajeTs = 'viaje_activo_ts';

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  /// Controlador del mapa, que entrega NavigationMapView al crearse.
  ///
  /// Lo usan los movimientos puntuales de camara (cambio de fase, encuadrar
  /// el trayecto). No se puede crear aqui: el constructor de
  /// MapLibreMapController exige maplibrePlatform, que es interno del
  /// paquete. El seguimiento continuo NO lo usa: de eso se encarga el widget.
  MapLibreMapController? _controlador;

  /// Tick que repinta SOLO el mapa.
  ///
  /// Antes cada frame (~60 Hz) llamaba a `setState` y reconstruia la pantalla
  /// entera: paneles, drawers, banners... El mapa es lo unico que cambia a esa
  /// frecuencia, asi que el repintado se aisla aqui y el resto de la UI solo se
  /// reconstruye cuando de verdad cambia su estado.
  final ValueNotifier<int> _mapTick = ValueNotifier<int>(0);
  final WhatsAppService _whatsappService = WhatsAppService();
  final Map<String, String> _addrCache = {};

  /// Ruta que se dibuja en el mapa segun la fase del viaje.
  ///
  /// Antes cada polilinea se insertaba en el `PolylineLayer` por separado. Con
  /// maplibre hay una sola capa de linea, asi que se elige aqui cual se pinta:
  /// la del trayecto en curso durante el viaje, y la de ir a recoger el
  /// pasajero mientras se va a por el.
  ///
  /// Solo se dibuja geometria calculada por calles. Si OSRM falla se deja el
  /// mapa sin linea: una recta entre extremos puede cruzar edificios y mostrar
  /// un recorrido que no existe.
  List<LatLng> get _rutaVisible {
    if (_tripPhase) return _route;
    // La ruta a recogida tambien se pinta mientras la solicitud sigue abierta,
    // no solo cuando ya hay viaje aceptado. Si no, el mapa se queda sin la linea
    // azul justo cuando el chofer esta decidiendo si aceptar.
    final mostrandoRecogida =
        _pickupPhase || (_activeTrip == null && _selectedOffer != null);
    if (mostrandoRecogida) return _routeToPickup;
    return const [];
  }

  /// Ruta usada SOLO para el map-matching de la posición.
  ///
  /// Aqui solo se entrega una polilínea calculada por calles; nunca la recta de
  /// reserva, porque sacaría el marcador de la calle de verdad.
  List<LatLng> get _rutaParaMatching {
    if (_activeTrip == null) return const [];
    if (_tripPhase) return _route.length >= 2 ? _route : const [];
    return _routeToPickup.length >= 2 ? _routeToPickup : const [];
  }

  /// Punto de recogida que lleva el rayo animado, o `null` si ya no toca.
  ///
  /// Se oculta al pulsar "He llegado" (`driver_arrived`): a partir de ahi el
  /// chofer ya esta en el punto y lo que importa es el destino.
  LatLng? get _rayoRecogida {
    final viaje = _activeTrip;
    if (viaje == null) return _selectedOffer?.pickup;
    if (viaje.status == 'driver_arrived' || viaje.status == 'in_progress') {
      return null;
    }
    return viaje.pickup;
  }

  /// Destino que lleva el rayo animado.
  ///
  /// Solo desde "He llegado" en adelante: antes de eso el rayo es el de
  /// recogida.
  LatLng? get _rayoDestino {
    final viaje = _activeTrip;
    if (viaje == null) return null;
    if (viaje.status == 'driver_arrived' || viaje.status == 'in_progress') {
      return viaje.dropoff;
    }
    return null;
  }

  /// Camara de navegacion: sigue al vehiculo, rota con su rumbo y aplica el
  /// tilt. Necesita el `TickerProvider` del State, asi que no se puede
  /// inicializar en la declaracion (aun no existe `this`): se crea en
  /// `initState` y se deja `late`.
  /// Tipos de vehiculo del backend, para pintar las etiquetas correctas.
  ///
  /// Comparte la misma fuente que el registro: la tabla `tariffs` de
  /// PostgreSQL. Si el backend no responde, el servicio deja una lista de
  /// respaldo para que los viajes existentes se sigan mostrando bien.
  final VehicleTypesService _tiposVehiculo = VehicleTypesService();

  /// Limite de cancelaciones del dia.
  ///
  /// Solo cuenta lo que el chofer cancela DESPUES de aceptar. Rechazar una
  /// oferta no pasa por aqui, asi que se puede rechazar todas las veces que
  /// haga falta.
  final CancellationService _cancelacion = CancellationService();

  late final NavigationModeService _nav;

  /// Detecta desvios y pide ruta nueva al backend.
  ///
  /// Se crea aqui y no en la declaracion porque es `ChangeNotifier` y
  /// necesita el `addListener` montado. Lo consume el servicio de navegacion
  /// a traves de la posicion suavizada, nunca con la del GPS crudo.
  late final RouteRecalculationService _recalc;

  /// Suscripcion a las rutas nuevas que devuelve el recalculo.
  StreamSubscription<OsrmRoute>? _subRecalc;

  /// Bandera para no encadenar SnackBars mientras dura una peticion.
  bool _avisandoRecalculo = false;

  LatLng _driverPos = ApiConfig.defaultDriverLocation;
  bool _online = false;
  bool _busy = false;
  bool _loading = false;
  String? _error;

  /// Estado del GPS del dispositivo.
  LocationPermissionState? _gpsState;

  /// El chofer movio el pin a mano: el GPS deja de sobrescribir la posicion.
  bool _manualPos = false;
  StreamSubscription<GeoFix>? _gpsSub;

  Timer? _ticker;
  Timer? _tripPoller;
  Timer? _earningsTimer;
  Timer? _offerTimer;

  /// Reloj de 1 s del contador de cortesía. Solo corre mientras el viaje está
  /// en `driver_arrived`; el backend sigue siendo quien decide la espera real
  /// al cerrar el viaje.
  Timer? _esperaTimer;

  /// Reloj de 1 s del tiempo de trayecto. Solo corre en `in_progress` y usa
  /// `api.ahoraUtc`, el mismo reloj del servidor que el contador de espera.
  Timer? _viajeTimer;
  int _offerCountdown = 0;
  DateTime? _offerDeadlineAt;
  Timer? _lostTimer;
  TripOffer? _lostOffer;
  int _lostCountdown = 0;
  TripOffer? _selectedOffer;
  TripOffer? _activeTrip;

  /// Viaje cuya aceptacion esta en vuelo (el POST ya salio, la respuesta no
  /// ha llegado).
  ///
  /// Mientras este marcado, el sondeo no debe tratar ese viaje como perdido:
  /// al aceptar, el viaje deja de salir en `requested-nearby` antes de que la
  /// respuesta asigne [_activeTrip], y en esa ventana el poller veia "ya no
  /// está" y mostraba la carta de "Otro conductor aceptó el viaje" sobre el
  /// viaje que acababa de ganar el propio chofer.
  String? _aceptandoTripId;

  /// Viaje asignado por el administrador que se esta montando.
  ///
  /// Evita que el evento WS y el respaldo por HTTP monten el mismo viaje dos
  /// veces (doble peticion, doble asistente y doble SnackBar).
  String? _forzandoTripId;

  /// Bloqueo del boton "Aceptar".
  ///
  /// Se activa en el mismo instante en que el chofer toca y no se suelta hasta
  /// que el backend responde. Sin esto, dos toques rapidos podian encolar dos
  /// POST antes de que la tarjeta desapareciera: el segundo recibia el 409 de
  /// "ya fue aceptado por otro conductor", que con un solo chofer conectado era
  /// siempre un falso positivo contra su propia peticion.
  bool _isAccepting = false;

  /// Ya se aviso en esta sesion que falta "Mostrar sobre otras apps". Evita
  /// repetir el dialogo en cada oferta.
  bool _overlayAvisado = false;

  /// Servicio en primer plano (notificacion persistente + relevo del sondeo
  /// en segundo plano). Se configura en `initState`.
  final OfertasBackgroundService _bg = OfertasBackgroundService.instancia;

  /// Tipo del vehiculo ACTIVO del garaje.
  ///
  /// Antes se leia del perfil fijo con el que la pantalla se creo
  /// (`widget.profile.tipoVehiculo`): cambiar de coche en "Mi Garaje" no
  /// cambiaba las ofertas hasta reiniciar la app. Ahora es estado, y "Mi
  /// Garaje" lo actualiza de vuelta al seleccionar otro vehiculo.
  String? _tipoVehiculoActivo;

  /// Nombre visible del vehiculo activo (marca + modelo) para el panel de
  /// "Mi vehiculo". Antes salia de `widget.profile.vehicleModel`, que no
  /// cambia al elegir otro coche en el garaje.
  String? _nombreVehiculoActivo;

  /// El asistente de ruta paso a paso. Con viaje activo pide `steps` del OSRM
  /// via backend y avanza pasos por radio de 30 m con cada fix del GPS.
  final AsistenteRutaService _asistente = AsistenteRutaService();

  /// Filtro de posicion: media movil + rechazo de puntos fantasma. Se aplica
  /// antes de dibujar, de avisar al asistente y de publicar la posicion.
  final FiltroGps _filtroGps = FiltroGps();

  /// Encaje de la posición que se publica al pasajero sobre la ruta real.
  ///
  /// El detector de desvíos sigue usando la posición sin encajar, para que un
  /// desvío de verdad no quede disfrazado de "siempre sobre la ruta".
  final MapMatchingService _mapMatching = MapMatchingService();

  /// Estado compartido de los widgets flotantes del mapa (saldo y red).
  ///
  /// Cada widget decide su visibilidad por separado: el saldo se oculta con
  /// viaje activo y el de red desaparece cuando la conexión es buena.
  final EstadoFlotanteController _flotante = EstadoFlotanteController();

  /// Vigila si el backend responde para avisar de señal débil o sin señal.
  ///
  /// Se crea en `initState`. La sonda es adaptativa (15 s con red buena, 5 s
  /// con problemas) y se pausa en segundo plano.
  late final ConectividadService _conectividad;

  // ---------------- CAMARA LIBRE (SOLO SIN VIAJE) ----------------

  /// Ultimo rumbo aplicado a la camara libre.
  ///
  /// La fuente es la cascada de `NavigationModeService` (GPS -> IMU -> calle ->
  /// -> IMU -> GPS adaptativo); aqui solo se guarda el valor ya aplicado para
  /// animar la rotacion y para la flecha del mapa.
  double? _bearingLibre;

  /// Zoom dinamico de la camara libre, segun la velocidad.
  double _zoomLibre = ApiConfig.zoomIdle;

  /// Centro que sigue la camara libre. Se actualiza con la posicion suavizada
  /// del servicio a ~60 Hz y con el fix del GPS.
  LatLng _centroLibre = ApiConfig.defaultDriverLocation;

  /// Instante del ultimo suavizado del rumbo libre, para que la respuesta no
  /// dependa del numero de repintados.
  int? _ultimoRumboLibreMs;

  /// Ultimo log `[NAV] UI tick` y su fuente, para no inundar logcat a 50 Hz.
  int _ultimoLogUiMs = 0;
  FuenteRumbo? _ultimaFuenteLogUi;

  /// WebSocket (`/ws/chofer/{id}`): envia la posicion con rumbo para el
  /// cliente y recibe la oferta empujada. El sondeo queda de respaldo.
  final WsChofer _ws = WsChofer();

  // ---------------- DEMANDA DINAMICA Y MODO NAVEGACION ----------------
  // Todo este bloque SOLO existe en el build de prueba
  // (`--dart-define=CHOFER_PRUEBA=true`): en el APK real de Play/Render el
  // flag es false y ninguna pieza de aqui se monta.

  /// Sondeo de demanda por municipio (La Habana).
  final DemandaZonasService _demanda = DemandaZonasService.instancia;

  /// Interruptor de la capa de calor, DEBAJO de las notificaciones.
  /// Por defecto OFF y persiste entre sesiones (SharedPreferences).
  bool _capaDemandaOn = false;

  /// Modo navegacion del FAB flotante: ON por defecto (camara sigue al
  /// chofer con zoom 19); OFF libera el zoom y el arrastre del mapa.
  /// Persiste mientras la pantalla esta activa y entre sesiones.
  bool _navegacionActiva = true;

  /// Claves de SharedPreferences.
  static const _prefCapaDemanda = 'demanda_capa_on';
  static const _prefNavegacion = 'modo_navegacion_on';

  /// Camara CONGELADA mientras el modo navegacion esta OFF: los valores con
  /// los que el mapa dejo de moverse la ultima vez. Si no se congelaran, el
  /// siguiente fix (o el repintado del servicio) recolocaria la camara de
  /// nuevo y el chofer no podria mirar a su aire.
  LatLng? _centroNavegacionOff;
  double _zoomNavegacionOff = ApiConfig.defaultZoom;
  double _bearingNavegacionOff = 0.0;
  double _tiltNavegacionOff = 0.0;

  /// Recibos ya mostrados: evita que el evento WS y el sondeo de 4 s abran el
  /// mismo vale dos veces cuando el administrador fuerza el fin.
  final Set<String> _recibosMostrados = <String>{};

  /// Vista previa del panel de viaje en curso, para desarrollo.
  ///
  /// Se activa solo con `flutter run --dart-define=PANEL_DEMO=true`: al abrir
  /// la pantalla se pinta un viaje ficticio, sin oferta ni backend. En build
  /// normal vale `false` y todo este codigo se elimina del binario.
  static const bool _panelDemo = bool.fromEnvironment('PANEL_DEMO');

  /// Aviso de oferta en el panel de notificaciones, con su sonido y su
  /// contador en el icono.
  ///
  /// No decide el flujo de la oferta ni llama al backend: eso sigue siendo de
  /// la tarjeta de aqui mismo. El servicio solo hace que el telefono suene y
  /// que quede constancia en el panel.
  final TripNotificationService _notif = TripNotificationService.create();
  final NotificationStore _notifStore = NotificationStore.instance;
  int _unreadNotifs = 0;

  StreamSubscription<TripNoticeEvent>? _subNotif;

  /// Ofertas que el sondeo ya entrego, por `trip_id`.
  ///
  /// Se guarda para dos cosas: avisar en el panel solo mientras la oferta siga
  /// viva, y poder abrir la tarjeta correcta si el conductor toca el aviso del
  /// panel con la app en segundo plano.
  final Map<String, TripOffer> _ofertaCache = <String, TripOffer>{};

  final Set<String> _declinedTripIds = <String>{};

  /// Id del chofer al que ya se le aviso que no tiene tipo de vehiculo. Evita
  /// que el aviso salga en cada sondeo, que es cada 4 segundos.
  String? _avisoSinTipoMostrado;

  List<LatLng> _route = [];
  List<LatLng> _routeToPickup = [];

  /// `true` si `_route` viene de un recalculo de desvio, no de OSRM.
  ///
  /// Mientras lo sea, `_refreshRoutes` no puede sobrescribir `_route` con la
  /// ruta original del viaje.
  ///
  /// Antes no existia esta distincion y el pison era constante. Medido en el
  /// recorrido del 14/10: una ruta recalculada de 98 puntos se aplico a las
  /// 08:31:34 y a las 08:31:34 ya estaba la original de 80 puntos. Con el
  /// detector rearmandose a cada pison, ademas, media un desvio que no existia y
  /// volvia a pedir ruta: un bucle de recalculos encadenados.
  ///
  /// Se limpia al cambiar de viaje o de fase, que es cuando la ruta original
  /// vuelve a ser la buena.
  bool _rutaEsRecalculada = false;

  /// `true` si `_routeToPickup` viene de un recalculo de desvio.
  ///
  /// Es la gemela de [_rutaEsRecalculada] para la fase de recogida. Hace falta
  /// porque en esa fase `_refreshRoutes` pide la ruta DESDE la posicion actual
  /// del coche, no desde un origen fijo, asi que devuelve una ruta distinta en
  /// cada llamada y pisaba la recalculada cada 1-2 s. Medido el 14/10: 53
  /// recalculos seguidos, todos revertidos.
  bool _rutaRecogidaEsRecalculada = false;

  double? _toPickupKm;
  double? _toPickupMin;
  double? _tripKm;
  double? _tripMin;
  int _routeReq = 0;
  double _todayEarnings = 0;

  /// Fase del viaje usada en el ultimo encuadre de camara, para no repetir
  /// el zoom en cada tick del GPS.
  String? _faseEncuadre;

  /// Firma del trayecto ya encuadrado (destino + fase + puntos de la ruta).
  /// Si no cambia, no se vuelve a mover la camara.
  String? _trayectoEncuadre;

  /// Rumbo con el que se dibuja la flecha de ubicacion.
  ///
  /// Con el mapa en heading-up tiene que ser SIEMPRE el mismo que usa la camara,
  /// o la flecha y el mapa apuntan en direcciones distintas y el conjunto parece
  /// invertido.
  ///
  /// La fuente unica es el movimiento real del GPS + Kalman: [_nav.rumbo] con
  /// viaje y [_bearingLibre] sin viaje. La geometria de la ruta (OSRM) ya no
  /// interviene, ni siquiera parado: en un semaforo la ruta puede doblar en la
  /// esquina mientras el coche sigue apuntando a la calle actual.
  double? _rumboParaFlecha() {
    if (_nav.hayViajeActivo) {
      // La camara usa `rotacionActual` (el angulo ya interpolado) y antes la
      // flecha usaba `rumbo` (el objetivo). En un giro apuntaban a lados
      // distintos durante casi un segundo. Se usa la MISMA fuente que la
      // camara; con la respuesta de giro nueva la diferencia es imperceptible.
      return _nav.rotacionActual ?? _nav.rumbo ?? _bearingLibre;
    }
    return _bearingLibre;
  }

  /// Estado del viaje en castellano, para el titulo del panel.
  ///
  /// Antes se pintaba `trip.status.toUpperCase()`, o sea el literal interno de la
  /// base de datos en ingles dentro de una interfaz que es toda en espanol.
  /// Un estado desconocido cae al propio valor para no dejar el titulo vacio.
  static String estadoViaje(String status) => switch (status) {
    'accepted' => 'ACEPTADO',
    'driver_on_the_way' => 'EN CAMINO',
    'driver_arrived' => 'EN EL PUNTO',
    'in_progress' => 'EN CURSO',
    'completed' => 'COMPLETADO',
    'cancelled' => 'CANCELADO',
    'expired' => 'EXPIRADO',
    _ => status.toUpperCase(),
  };

  /// Fase de recogida: el chofer aún va hacia el punto de recogida.
  bool get _pickupPhase =>
      _activeTrip != null &&
      (_activeTrip!.status == 'accepted' ||
          _activeTrip!.status == 'driver_on_the_way' ||
          _activeTrip!.status == 'driver_arrived');

  /// Fase de traslado: el chofer va hacia el destino final.
  bool get _tripPhase =>
      _activeTrip != null && _activeTrip!.status == 'in_progress';

  @override
  void initState() {
    super.initState();

    // Si el refresh token caduca, ApiClient limpia la sesion y avisa aqui.
    ApiClient.alExpirarSesion = _sesionExpirada;

    // Traza de navegacion a fichero. Se abre aqui y no mas tarde porque el
    // problema que se diagnostica (rumbo, rotacion de camara) aparece en los
    // primeros segundos de un viaje, y si el fichero se abriera al empezar la
    // ruta se perderia justo el arranque.
    TrazaFichero.forzado = true;
    TrazaFichero.instancia.abrir();

    // Se crea aqui porque necesita el `TickerProvider` del State.
    _nav = NavigationModeService(vsync: this);

    // Recalculo de ruta por desvio. El `postJson` por defecto va al backend.
    _recalc = RouteRecalculationService();
    _recalc.addListener(_alCambiarEstadoRecalc);
    _subRecalc = _recalc.onRouteChanged.listen(_alRecibirRutaRecalculada);

    // Tipos de vehiculo: se piden una vez para poder pintar las etiquetas de
    // las ofertas y del viaje. Si falla, el servicio usa la lista de respaldo.
    _tiposVehiculo.cargar();

    _loadTodayEarnings();
    unawaited(_refreshUnreadNotifs());
    // Reloj del servidor: el telefono puede ir una hora adelantado (Cuba no
    // retraso la hora en 2026) y eso hacia que un viaje recien aceptado
    // pareciera obsoleto.
    WidgetsBinding.instance.addObserver(this);
    unawaited(widget.api.sincronizarReloj());
    // La tarjeta de ganancias se refresca sola: antes solo cambiaba al
    // completar un viaje o al pulsar el icono, y al volver de otra pantalla
    // seguia mostrando el valor viejo.
    _earningsTimer?.cancel();
    _earningsTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) {
        _loadTodayEarnings();
        // La barra del saldo se ve tambien en pausado, y la comision de un
        // viaje puede aterrizar por el outbox minutos despues: se resincroniza
        // aunque el ticker de ofertas no este corriendo.
        if (_activeTrip == null) unawaited(_refrescarSaldo());
      },
    );
    _initGps();
    _initNotificaciones();
    // Flag para el servicio en segundo plano: con la app visible no debe
    // duplicar con una notificacion el viaje que ya se pinta aqui.
    unawaited(OfertasBackgroundService.marcarPrimerPlano(true));
    _bg.configurar();
    _tipoVehiculoActivo = widget.profile.tipoVehiculo;
    _recalc.configurarVehiculo(_tipoVehiculoActivo);
    _nombreVehiculoActivo = widget.profile.vehicleModel.trim().isEmpty
        ? null
        : widget.profile.vehicleModel.trim();
    // Oferta empujada por el despacho: la app re-polling al instante para
    // levantar la tarjeta con TODOS sus filtros (tipo, rechazados, plazo).
    _ws.onDatos = (canal, datos) {
      final evento = (datos['event'] ?? '').toString();
      if (evento == 'trip_offer') {
        unawaited(_tick());
      } else if (evento == 'trip_force_assigned') {
        // El administrador se lo asigno a mano: no es una oferta, es un viaje
        // ya aceptado. Se monta el panel y el radar deja de sondear.
        unawaited(_abrirViajeAsignado(datos));
      } else if (evento == 'trip_status_updated') {
        // Un paso forzado desde el panel (confirmar, llegar, iniciar, fin o
        // cancelar). Se aplica al instante para que el deslizable cambie de
        // texto sin esperar al sondeo de 4 s.
        unawaited(_aplicarCambioDelPanel(datos));
      }
    };
    // El chofer es el DUEÑO de la ruta: cada trazo nuevo del asistente
    // (fase/recalculo) viaja por WS al cliente activo del viaje.
    _asistente.onRutaNueva = (puntos) {
      final trip = _activeTrip;
      if (trip == null) return;
      _ws.rutaViaje(trip.tripId, puntos);
    };

    // Widgets flotantes del mapa. El controlador carga la referencia de la
    // ultima recarga (SharedPreferences) sin bloquear el primer frame y la
    // sonda de red arranca ya: si el backend no responde, el chofer lo ve.
    _conectividad = ConectividadService()..addListener(_alCambiarRed);
    _conectividad.iniciar();
    unawaited(_flotante.cargar());

    // El saldo decide si se puede aceptar un viaje, asi que se lee al abrir y
    // se refresca con el mismo ritmo que el sondeo de ofertas.
    _refrescarSaldo();

    // El servicio de navegacion arranca antes que el mapa: cuando llegue el
    // primer fix ya tiene el GPS a 1 Hz y el sensor de rumbo activos.
    _nav.iniciar();
    // Cada vez que el servicio recalcula la camara hay que repintar el mapa.
    // Se conecta aqui y no dentro del servicio, porque quien compone el
    // `CameraPosition` es el widget, no la logica.
    _nav.alCambiar(_alCambiarCamara);
    // Unico punto donde el tilt se anima: entrar y salir del modo.
    _nav.alCambiarTilt(_alCambiarTilt);
    // Aviso unico de degradacion por rendimiento.
    _nav.alDegradar(_alDegradarTilt);
    // El detector de desvios cuenta muestras del GPS, asi que se engancha al
    // ritmo del GPS (1 Hz) y no al bucle de camara. Ver [_alFixGps].
    _nav.alFix(_alFixGps);
    // Giroscopio a la cascada de rumbo: se integra a ~50 Hz y se corrige con el
    // GPS. El servicio cancela la suscripcion en su `dispose`.
    _nav.conectarGiroscopio(GiroscopioDispositivo.muestras);
    // Modo libre reactivo: el giroscopio publica el rumbo a ~50 Hz y la camara
    // se actualiza con esa señal, sin esperar al fix del GPS (1 Hz). El GPS
    // sigue entrando al provider como correccion, pero ya no es el disparador
    // de cada giro de la UI.
    _nav.rumboListenable.addListener(_alCambiarRumbo);

    // Demanda dinamica (solo build de prueba): se cargan las preferencias
    // guardadas y se engancha el sondeo al repintado del mapa.
    if (ApiConfig.choferPrueba) _cargarPreferenciasDemanda();

    // Vista previa del panel: viaje ficticio para verlo sin oferta real.
    if (_panelDemo) _activeTrip = _viajeDemo();

    // Viaje en curso a mitad de carrera: si la app se reinicia con uno vivo
    // en el backend, se recupera aqui para que el panel vuelva a aparecer.
    _restaurarViajeActivo();
    unawaited(_sincronizarCierresPendientes());
    _syncPendientesTimer?.cancel();
    _syncPendientesTimer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => unawaited(_sincronizarCierresPendientes()),
    );

    // OTA: consulta inicial. Si `_restaurarViajeActivo` levanta un viaje, el
    // `build` marca `viajeActivo` y el aviso obligatorio no lo interrumpe.
    UpdateService.instance.viajeActivo = _activeTrip != null;
    unawaited(_revisarActualizacion());
  }

  // ---------------- DEMANDA DINAMICA Y MODO NAVEGACION ----------------

  /// Carga las preferencias del interruptor de demanda y del modo
  /// navegacion, y arranca el sondeo si la capa estaba en ON.
  Future<void> _cargarPreferenciasDemanda() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _capaDemandaOn = prefs.getBool(_prefCapaDemanda) ?? false;
        _navegacionActiva = prefs.getBool(_prefNavegacion) ?? true;
      });
      if (_capaDemandaOn) _demanda.activar();
      _demanda.addListener(_alCambiarDemanda);
      // Mapa listo o no, el estado del FAB ya se leyo: si el chofer apago el
      // modo navegacion la ultima vez, arranca igual.
      if (!_navegacionActiva) _congelarCamaraNavegacion();
    } catch (_) {
      // Sin preferencias se usan los valores por defecto (capa OFF,
      // navegacion ON): nunca bloquea el arranque de la app.
    }
  }

  /// Las zonas nuevas del sondeo solo repintan el mapa, no la pantalla.
  void _alCambiarDemanda() {
    if (mounted) _mapTick.value++;
  }

  /// `true` cuando el interruptor debe pintarse: build de prueba, chofer
  /// libre y sin carta de oferta perdida. Con viaje activo se oculta (la
  /// capa ademas se borra sola del mapa, regla de viaje activo).
  bool get _mostrarInterruptorDemanda =>
      ApiConfig.choferPrueba &&
      _activeTrip == null &&
      _lostOffer == null;

  /// `true` cuando la capa de calor esta realmente pintada en el mapa.
  ///
  /// El interruptor puede estar en ON, pero mientras haya viaje activo la
  /// capa sale del mapa. Al terminar el viaje vuelve sola si el interruptor
  /// siguio en ON; la preferencia se conserva durante el viaje.
  bool get _capaDemandaVisible =>
      _mostrarInterruptorDemanda && _capaDemandaOn;

  /// Cambia el interruptor de la capa de demanda y persiste la preferencia.
  Future<void> _alternarCapaDemanda(bool valor) async {
    setState(() => _capaDemandaOn = valor);
    if (valor) {
      // Primera vez: pide el estado inicial en el acto en vez de esperar al
      // siguiente tick del sondeo.
      _demanda.activar();
      unawaited(_demanda.refrescar());
    } else {
      _demanda.desactivar();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefCapaDemanda, valor);
    } catch (_) {}
    if (mounted) _mapTick.value++;
  }

  /// Arranca/para el sondeo y su regla de viaje activo. Se llama en cada
  /// `build`: las llamadas redundantes son no-ops.
  void _sincronizarDemanda() {
    if (!ApiConfig.choferPrueba) return;
    _demanda.setEnViaje(_activeTrip != null);
    if (_capaDemandaVisible) {
      _demanda.activar();
    } else if (_activeTrip != null) {
      // En viaje la capa se apaga y el sondeo se pausa: no gasta datos.
      _demanda.desactivar();
    }
  }

  // ---------------- MODO NAVEGACION (FAB) ----------------

  /// Congela la camara en su posicion actual: es lo que hace el FAB al
  /// pasar a modo navegacion OFF. Con los valores congelados el widget deja
  /// de aplicar `moveCamera` (los valores no cambian) y los gestos del mapa
  /// quedan libres.
  void _congelarCamaraNavegacion() {
    final conViaje = _activeTrip != null;
    _centroNavegacionOff =
        conViaje ? (_nav.centroActual ?? _driverPos) : _centroLibre;
    _zoomNavegacionOff = conViaje
        ? (_nav.zoomActual ?? ApiConfig.defaultZoom)
        : _zoomLibre;
    _bearingNavegacionOff = conViaje
        ? (_nav.rotacionActual ?? _rumboParaFlecha() ?? 0.0)
        : (_bearingLibre ?? 0.0);
    _tiltNavegacionOff = conViaje ? _nav.tiltActual : CamaraLibre.pitch;
    if (mounted) _mapTick.value++;
  }

  /// Reactiva el seguimiento: la camara vuelve suavemente al chofer y al
  /// zoom 19 de navegacion.
  void _encenderNavegacion() {
    _centroNavegacionOff = null;
    _manualPos = false;
    if (_activeTrip != null) {
      // `recentrar` fija zoom 19 y el tilt de navegacion mientras sigue al
      // coche, que es exactamente lo que pide el modo navegacion.
      _nav.recentrar();
    } else {
      NavCamera.reset();
      // El proximo fix (o el listener de rumbo) recolocan la camara libre al
      // instante; se avanza un tick para que el mapa lo aplique ya.
      if (_nav.tieneFix) {
        _centroLibre = _nav.posicionVisual;
        _zoomLibre = CamaraLibre.zoomParaVelocidad(_nav.velocidadMps * 3.6);
      }
      _aplicarCamaraLibre();
    }
    if (mounted) _mapTick.value++;
  }

  /// Cambia el FAB de modo navegacion y persiste la preferencia.
  Future<void> _alternarNavegacion() async {
    final nuevo = !_navegacionActiva;
    setState(() => _navegacionActiva = nuevo);
    if (nuevo) {
      _encenderNavegacion();
    } else {
      _congelarCamaraNavegacion();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefNavegacion, nuevo);
    } catch (_) {}
  }

  /// Viaje ficticio con el que se previsualiza el panel de viaje en curso.
  ///
  /// Solo lo usa [_panelDemo]. No existe en el backend: los botones del panel
  /// fallarian al pulsarlos, pero el layout es el real, con la misma ruta,
  /// direcciones y precios que un viaje de verdad.
  TripOffer _viajeDemo() => TripOffer(
    tripId: 'demo',
    pickup: LatLng(23.1385, -82.3806),
    dropoff: LatLng(23.1410, -82.3560),
    precioEstimado: 450,
    totalFare: 450,
    distanceKm: 3.4,
    status: 'accepted',
    clientName: 'Cliente demo',
    clientPhone: '5355555555',
    requestAddress: 'Calle 23 e I, Vedado',
    dropoffAddress: 'Paseo del Prado, Centro Habana',
  );

  /// El servicio ha recalculado la camara: repinta la pantalla.
  ///
  /// No se mueve el mapa aqui. `NavigationMapView` lee los valores del servicio
  /// y compone un unico `CameraPosition` con target, zoom, tilt y bearing, y lo
  /// aplica con `moveCamera` solo cuando algo ha cambiado de verdad.
  ///
  /// Antes esta pantalla llamaba a `_mapController.move(...)` con el offset del
  /// 25 % y luego a `rotate(...)` por separado, porque `flutter_map` no permitia
  /// las dos cosas en una llamada. Con maplibre el offset deja de hacer falta:
  /// el `tilt` nativo hace que el motor situe el punto focal en el tercio
  /// inferior, sin desplazar la camara a mano.
  void _alCambiarCamara() {
    if (!mounted) return;
    // Sin viaje, el ticker del servicio suaviza la posicion a ~60 Hz. Aqui se
    // vuelca al estado de la camara libre para que el centro/zoom tambien
    // avancen entre fixes, no solo el giro.
    if (_activeTrip == null) {
      _actualizarCamaraLibre(notificar: false);
    }
    _mapTick.value++;
  }

  /// El giroscopio (o una correccion de geometria) ha publicado un rumbo nuevo.
  ///
  /// Es el disparador del modo libre a ~50 Hz. Se ignora con viaje activo: ahi
  /// manda la camara de `NavigationModeService`.
  void _alCambiarRumbo() {
    if (!mounted || _activeTrip != null) return;
    _aplicarCamaraLibre();
  }

  /// Llega una posicion nueva del GPS (1 Hz) y se la pasa al detector de desvios.
  ///
  /// Va enganchado a [NavigationModeService.alFix] y no a `alCambiar` a
  /// proposito. El detector cuenta "muestras" del GPS para no disparar con un
  /// solo fix malo: tres seguidas fuera de ruta y diez seguido parado. Si se
  /// alimentara desde el bucle de camara, que corre a ~60 Hz, esas tres muestras
  /// se cumplirian en 50 ms y las diez de parado en 170 ms: cualquier ruido del
  /// GPS en una esquina buscaria ruta nueva al backend, y la pausa de los
  /// semaforos no pausaria nada.
  ///
  /// Se le pasan la posicion y la velocidad YA filtradas del servicio de
  /// navegacion, no las del GPS crudo. Medir la distancia contra un fix con 30 m
  /// de error daria desvios falsos en cada esquina, que es justo lo que el
  /// detector debe evitar.
  /// Distancia realmente recorrida del viaje en curso, en km.
  ///
  /// Se acumula con los fixes filtrados de 1 Hz mientras el viaje está
  /// `in_progress`. Al completar se envía como `traveled_km`: el cobro usa lo
  /// que el coche anduvo, no la estimación de OSRM.
  double _viajeKmRecorridos = 0;

  /// Último fix usado para acumular y el viaje al que pertenece.
  LatLng? _ultimoFixRecorrido;
  String? _recorridoTripId;

  /// Distancia (m) entre dos coordenadas, sin depender de utilidades extra.
  double _metrosEntre(LatLng a, LatLng b) {
    const radio = 6371008.8;
    final p1 = a.latitude * math.pi / 180.0;
    final p2 = b.latitude * math.pi / 180.0;
    final dp = (b.latitude - a.latitude) * math.pi / 180.0;
    final dl = (b.longitude - a.longitude) * math.pi / 180.0;
    final h = math.sin(dp / 2) * math.sin(dp / 2) +
        math.cos(p1) * math.cos(p2) * math.sin(dl / 2) * math.sin(dl / 2);
    return 2 * radio * math.asin(math.min(1, math.sqrt(h)));
  }

  /// Suma al recorrido el tramo desde el fix anterior, si es fiable.
  ///
  /// Descarta fixes con precisión peor de 35 m, saltos imposibles (>500 m en
  /// 1 Hz) y temblores de menos de 3 m (parado en un semáforo). Sin esos
  /// filtros el GPS inflaría los kilómetros y el pasajero pagaría de más.
  void _acumularRecorrido() {
    final trip = _activeTrip;
    if (trip == null || trip.status != 'in_progress') {
      _recorridoTripId = null;
      _ultimoFixRecorrido = null;
      _viajeKmRecorridos = 0;
      return;
    }
    if (_recorridoTripId != trip.tripId) {
      // Viaje nuevo: se empieza a contar desde el primer fix de esta fase.
      _recorridoTripId = trip.tripId;
      _ultimoFixRecorrido = null;
      _viajeKmRecorridos = 0;
    }
    if (!_nav.tieneFix) return;
    final precision = _nav.precisionMetros;
    if (precision != null && precision > 35) return;
    final pos = _nav.posicionFiltrada;
    final anterior = _ultimoFixRecorrido;
    if (anterior == null) {
      _ultimoFixRecorrido = pos;
      return;
    }
    final metros = _metrosEntre(anterior, pos);
    _ultimoFixRecorrido = pos;
    if (metros < 3 || metros > 500) return;
    _viajeKmRecorridos += metros / 1000.0;
    unawaited(OfflineTripStore.guardarKm(trip.tripId, _viajeKmRecorridos));
  }

  void _alFixGps() {
    // El recorrido del viaje se mide aquí, con el GPS filtrado, incluso si la
    // cámara no está siguiendo la ruta.
    _acumularRecorrido();
    // Sin viaje: camara de conduccion libre (bearing por movimiento real del
    // GPS, filtro Kalman circular, pitch 45 y zoom dinamico). Con viaje esta
    // rama NO se ejecuta: abajo se conserva la logica de siempre, con el
    // rumbo por la ruta de OSRM.
    if (_activeTrip == null) {
      _aplicarCamaraLibre();
      return;
    }
    if (!_nav.debeSeguir) return;
    // El detector mide DESVÍOS: necesita la posición sin encajar. Si le diéramos
    // la ya proyectada sobre la ruta, la distancia perpendicular sería siempre
    // cero y dejaría de pedir recálculos. Se usa la posición filtrada, que es la
    // misma que dibuja el marcador fuera de ruta.
    _recalc.informarPosicion(_nav.posicionFiltrada, _nav.velocidadMps);
  }

  /// Mueve la camara cuando el chofer circula libre, sin viaje activo.
  ///
  /// Reglas:
  ///
  ///  * Solo corre con `_activeTrip == null`. Con viaje el encuadre lo lleva
  ///    `NavigationModeService` + `NavigationMapView`, sin Kalman ni nada nuevo.
  ///  * El rumbo lo resuelve la cascada del servicio (GPS -> IMU -> calle ->
  ///    ruta), no esta pantalla. Asi el modo libre usa la misma fuente que la
  ///    navegacion y el giro no depende de dos fixes de GPS.
  ///  * La UI ya no anima con `animateCamera` cada segundo. El map-widget aplica
  ///    la camara en cada repintado (`moveCamera`) y esta pantalla solo suaviza
  ///    el rumbo: el giroscopio publica a ~50 Hz, asi que la rotacion es
  ///    continua en vez de un escalon por fix.
  ///
  /// Se pausa mientras hay una oferta en pantalla (`_selectedOffer`), porque en
  /// ese momento `_encuadrarTrayecto` ya encuadra el trayecto a recogida; asi
  /// las dos logicas no se pelean por la camara. Al aceptar el viaje tampoco
  /// corre, y al volver a quedar libre se reanuda sola.
  void _aplicarCamaraLibre() {
    final cambio = _actualizarCamaraLibre();
    if (cambio && mounted) _mapTick.value++;
  }

  /// Vuelca el estado de navegacion a la camara libre.
  ///
  /// Devuelve `true` si algo visible cambio. [notificar] se deja en `false`
  /// cuando el llamador ya va a repintar (el ticker de `_alCambiarCamara`).
  bool _actualizarCamaraLibre({bool notificar = true}) {
    if (_activeTrip != null) return false;
    // Modo navegacion OFF (build de prueba): la camara la maneja el chofer a
    // mano, no se recalcula en cada fix.
    if (ApiConfig.choferPrueba && !_navegacionActiva) return false;
    if (_selectedOffer != null || _manualPos) return false;
    if (!_nav.tieneFix) return false;

    // La camara sigue el punto ANCLADO Y SUAVIZADO, no el fix crudo: si el GPS
    // rebota contra un edificio el mapa no debe girar hacia la manzana, y si el
    // anclaje cambia el coche no debe dar un salto delante del conductor.
    final pos = _nav.posicionVisual;
    final zoom = CamaraLibre.zoomParaVelocidad(_nav.velocidadMps * 3.6);
    final lectura = _nav.lecturaRumbo;
    final objetivo = lectura.rumbo;
    final bearing = objetivo == null
        ? _bearingLibre
        : _suavizarRumboLibre(objetivo);

    final cambio = bearing != _bearingLibre ||
        zoom != _zoomLibre ||
        _metrosEntre(_centroLibre, pos) > 0.05;
    _bearingLibre = bearing;
    _zoomLibre = zoom;
    _centroLibre = pos;

    _registrarLogUi(bearing, lectura.fuente);

    if (notificar && cambio && mounted) _mapTick.value++;
    return cambio;
  }

  /// Suaviza el rumbo de la camara libre en el tiempo real entre repintados.
  ///
  /// La cascada puede saltar de fuente (con histeresis) o corregir un sesgo; el
  /// limitador de 110°/s convierte ese escalon en un barrido, igual que en
  /// navegacion. No se usa `animateCamera`: el mapa ya recibe un valor nuevo en
  /// cada frame y la interpolacion nativa seria otro lazo encima.
  double _suavizarRumboLibre(double objetivo) {
    final ahora = DateTime.now().millisecondsSinceEpoch;
    final ultimo = _ultimoRumboLibreMs;
    _ultimoRumboLibreMs = ahora;

    final anterior = _bearingLibre;
    if (anterior == null || ultimo == null) {
      return normalizarGrados(objetivo);
    }

    final dt = ((ahora - ultimo) / 1000.0).clamp(0.0, 0.1);
    if (dt <= 0) return anterior;

    final delta = deltaCorto(anterior, objetivo);
    final k = 1 - math.exp(-dt / 0.12);
    final maxPaso =
        CamaraLibre.velocidadAngularMaximaGradosPorSegundo * dt;
    final paso = (delta * k).clamp(-maxPaso, maxPaso).toDouble();
    return normalizarGrados(anterior + paso);
  }

  /// Log de la UI del modo libre, limitado a 1/s o al cambio de fuente.
  void _registrarLogUi(double? rumbo, FuenteRumbo fuente) {
    final ahora = DateTime.now().millisecondsSinceEpoch;
    final cambioFuente = fuente != _ultimaFuenteLogUi;
    if (!cambioFuente && ahora - _ultimoLogUiMs < 1000) return;
    _ultimoLogUiMs = ahora;
    _ultimaFuenteLogUi = fuente;
    debugPrint(
      '[NAV] UI tick: rumbo=${rumbo?.toStringAsFixed(0) ?? '?'}, '
      'fuente=${fuente.name}',
    );
  }

  // ---------------- RECALCULO DE RUTA ----------------

  /// El recalculo ha cambiado de estado: se avisa o se retira el aviso.
  ///
  /// El aviso es un SnackBar corto porque es lo unico que hay: un banner
  /// propio taparia el mapa, que es justo lo que el conductor necesita para
  /// seguir avanzando mientras el backend piensa.
  void _alCambiarEstadoRecalc() {
    if (!mounted) return;
    final estado = _recalc.estado;

    switch (estado) {
      case RouteRecalcState.calculating:
        if (_avisandoRecalculo) return;
        _avisandoRecalculo = true;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('Recalculando ruta…'),
              duration: Duration(seconds: 3),
              behavior: SnackBarBehavior.floating,
            ),
          );

      case RouteRecalcState.error:
      case RouteRecalcState.agotado:
        if (!_avisandoRecalculo) return;
        _avisandoRecalculo = false;
        final agotado = estado == RouteRecalcState.agotado;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                agotado
                    ? 'Sin conexión. Se mantiene la ruta anterior.'
                    : 'Sin conexión, ruta no actualizada. Reintentando…',
              ),
              duration: const Duration(seconds: 4),
              behavior: SnackBarBehavior.floating,
            ),
          );

      case RouteRecalcState.idle:
      case RouteRecalcState.success:
        // El aviso se retira solo: la peticion dura 1-3 s, que es lo que dura
        // el SnackBar.
        _avisandoRecalculo = false;
    }
  }

  /// Llego una ruta nueva del backend.
  ///
  /// Solo se sustituye la geometria que se dibuja. Ni se recrea la capa ni se
  /// toca la camara: la lleva `NavigationMapView` en su siguiente repintado, y
  /// moverla aqui pelearia con el servicio de navegacion.
  void _alRecibirRutaRecalculada(OsrmRoute ruta) {
    if (!mounted) return;
    setState(() {
      if (_tripPhase) {
        _route = ruta.points;
        // A partir de aqui `_route` es la ruta buena y OSRM ya no puede
        // sobrescribirla. Ver [_rutaEsRecalculada].
        _rutaEsRecalculada = true;
        _tripKm = ruta.distanceKm;
        _tripMin = ruta.durationMinutes;
      } else {
        _routeToPickup = ruta.points;
        // A partir de aqui OSRM no puede sobrescribirla. Ver
        // [_rutaRecogidaEsRecalculada].
        _rutaRecogidaEsRecalculada = true;
        _toPickupKm = ruta.distanceKm;
        _toPickupMin = ruta.durationMinutes;
      }
    });
    // La ruta recalculada YA esta lista: se manda al cliente AHORA, con esta
    // geometria. Antes se esperaba a que el asistente re-pidiera a OSRM, y si
    // ese pedido fallaba (red) el pasajero se quedaba con la ruta vieja para
    // siempre: solo quedaba el siguiente refresco de 60 s.
    final trip = _activeTrip;
    if (trip != null) {
      _ws.rutaViaje(trip.tripId, ruta.points);
    }
    // El servicio ya tiene la ruta nueva, asi que no vuelve a pedirla.
    _publicarRuta();
    // El asistente tenia la cola de maniobras del trazado viejo: se vacia y se
    // pide la ruta paso a paso desde la posicion actual. Al llegar, el nuevo
    // trazado viaja por WS al cliente (trip_route_updated), refinando el que
    // ya se publico arriba.
    if (_activeTrip != null) {
      unawaited(_asistente.recalcularDesde(_driverPos));
    }
  }

  void _alCambiarTilt(double objetivo) {
    if (!mounted) return;

    // Al salir del modo, la rotacion se vuelve a cero ANTES de que el tilt
    // empiece a bajar. Bajar el tilt no resetea la rotacion por si sola, y
    // bajarlo antes dejaria el mapa girado mientras se va aplastando.
    if (objetivo <= 0.5) {
      NavCamera.reset();
    }
    setState(() {});
  }

  /// Aviso de degradacion por rendimiento, UNA sola vez por cambio.
  ///
  /// El servicio ya garantiza que no repite: avisa solo al cruzar el umbral, no
  /// en cada frame por debajo de 30 fps.
  void _alDegradarTilt(bool degradado) {
    if (!mounted) return;
    setState(() {});
    if (!degradado) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Vista 3D desactivada para ahorrar batería'),
          duration: Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  Future<void> _loadTodayEarnings() async {
    try {
      final e = await widget.api.getTodayEarnings(widget.driverId);
      if (!mounted) return;
      setState(() => _todayEarnings = e.totalEarnings);
    } catch (e) {
      debugPrint('[GANANCIAS] no se pudo refrescar: $e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible = state == AppLifecycleState.resumed;
    unawaited(OfertasBackgroundService.marcarPrimerPlano(visible));
    if (!visible) return;
    // Al volver del segundo plano el reloj pudo cambiar y las ganancias
    // quedaron viejas: se resincroniza y se repinta la tarjeta.
    unawaited(widget.api.sincronizarReloj());
    _loadTodayEarnings();
    // Mientras la app estuvo minimizada pudo entrar una transferencia o
    // aplicarse la comision de un viaje: el saldo de la barra se relee.
    unawaited(_refrescarSaldo());
    // Tambien pudo publicarse una version nueva mientras estaba fuera.
    unawaited(_revisarActualizacion());
    // Si el servicio detecto una asignacion manual mientras la app estaba
    // minimizada, se monta ahora. El WS de la UI pudo perderse el evento si
    // el isolate estaba congelado.
    unawaited(_recuperarAsignacionPendiente());
    unawaited(_sincronizarCierresPendientes());
  }

  /// Consulta la version al backend y, si toca, muestra el aviso bloqueante.
  ///
  /// Un parche se descarga solo (efecto al reabrir). El dialogo de APK solo
  /// aparece si NO hay viaje activo; con viaje en curso queda pendiente y se
  /// evalua de nuevo al pasar a `completed`/`cancelled`/`expired`.
  Future<void> _revisarActualizacion() async {
    final update = UpdateService.instance;
    update.viajeActivo = _activeTrip != null;
    await update.revisar();
    if (!mounted) return;
    if (update.hayActualizacionPendiente) {
      final hoy = DateTime.now();
      final day = '${hoy.year}-${hoy.month.toString().padLeft(2, '0')}-${hoy.day.toString().padLeft(2, '0')}';
      unawaited(_pushLocalNotif(
        id: 'driver_update_$day',
        type: 'update',
        title: 'Actualizacion disponible',
        body: 'Hay una nueva version de RapiTaxi Chofer. Actualizala para tener lo ultimo.',
        once: true,
      ));
    }
    await update.mostrarSiHaceFalta(context);
  }

  @override
  void dispose() {
    unawaited(OfertasBackgroundService.marcarPrimerPlano(false));
    _gpsSub?.cancel();
    _ticker?.cancel();
    _tripPoller?.cancel();
    _earningsTimer?.cancel();
    _syncPendientesTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _offerTimer?.cancel();
    _esperaTimer?.cancel();
    _viajeTimer?.cancel();
    _lostTimer?.cancel();
    _subNotif?.cancel();
    _notif.dispose();
    _nav.rumboListenable.removeListener(_alCambiarRumbo);
    _nav.dispose();
    _mapTick.dispose();

    _tiposVehiculo.dispose();
    _subRecalc?.cancel();
    _recalc.removeListener(_alCambiarEstadoRecalc);
    _recalc.dispose();
    _conectividad
      ..removeListener(_alCambiarRed)
      ..detener()
      ..dispose();
    _flotante.dispose();
    super.dispose();
  }

  // ---------------- SERVIDOR ----------------

  Future<void> _toggleOnline() async {
    if (_busy || _isAccepting) return;
    setState(() => _busy = true);
    try {
      if (_online) {
        await widget.api.setDriverStatus(widget.driverId, 'offline');
        _ticker?.cancel();
        _offerTimer?.cancel();
        // Al dejar de aceptar viajes no puede quedar ningun aviso de oferta
        // en el panel: el conductor ya dijo que no las quiere.
        await _notif.shutdown();
        _ofertaCache.clear();
        // El chofer se desconecta: la pantalla se puede apagar salvo que
        // quede un viaje activo (el wakelock se recalcula abajo).
        unawaited(_bg.detener());
        _ws.detener();
        if (!mounted) return;
        setState(() {
          _online = false;
          _isAccepting = false;
          _selectedOffer = null;
          _lostOffer = null;
          _lostCountdown = 0;
        });
        _sincronizarWakelock();
        _refreshRoutes();
        // El ticker de ofertas se detuvo; la barra de saldo sigue visible en
        // pausado, asi que se lee una vez mas por si quedo un cobro pendiente.
        unawaited(_refrescarSaldo());
      } else {
        // Mi Garaje: no hay que poder "En linea" sin un vehiculo aprobado y
        // activo. El backend igual no entrega ofertas (el sondeo resuelve el
        // tipo en el servidor), pero el chofer lo tiene que saber de entrada
        // y no buscar en el mapa la explicacion.
        final garaje = await widget.api.getMyVehicles();
        DriverVehicle? activo;
        for (final v in garaje) {
          if (v.estado == 'aprobado' && v.esActivo) {
            activo = v;
            break;
          }
        }
        if (activo == null) {
          if (mounted) {
            _showError(
              'Esperando aprobación de vehículo. Añade uno en '
              '"Mi Garaje" o espera la revisión del administrador.',
            );
          }
          return;
        }
        _tipoVehiculoActivo = activo.tipoVehiculo;
        _recalc.configurarVehiculo(_tipoVehiculoActivo);
        _nombreVehiculoActivo = _nombreDeVehiculo(activo);

        await widget.api.setDriverStatus(widget.driverId, 'available');
        await widget.api.setDriverLocation(
          widget.driverId,
          _driverPos.latitude,
          _driverPos.longitude,
        );
        if (!mounted) return;
        // Lista limpia antes de pedir las ofertas nuevas: sin esto quedaban en
        // pantalla tarjetas y avisos de la sesion anterior, que ya no
        // correspondian a ningun viaje vivo.
        _ofertaCache.clear();
        setState(() {
          _online = true;
          _isAccepting = false;
          _selectedOffer = null;
          _lostOffer = null;
          _lostCountdown = 0;
        });
        // Pantalla encendida mientras el chofer esta disponible: un turno de
        // trabajo se pierde a telefonos bloqueados.
        _sincronizarWakelock();
        // Servicio en primer plano: notificacion persistente + relevo del
        // sondeo si la app pasa a segundo plano o se cierra.
        await _bg.arrancar(
          driverId: widget.driverId,
          token: widget.api.token ?? '',
          tipoVehiculo: _tipoVehiculoActivo,
        );
        // WebSocket: posicion + ofertas empujadas.
        _ws.iniciar(driverId: widget.driverId, token: widget.api.token ?? '');
        OfertasBackgroundService.guardarTipo(_tipoVehiculoActivo);
        _startTicker();
        await _tick();
      }
    } catch (e) {
      if (!mounted) return;
      _showError('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---------------- AVISOS DE OFERTA ----------------

  /// Levanta el servicio de avisos y pide permiso para notificar.
  ///
  /// Va en `initState` porque el sondeo arranca enseguida y la oferta tiene que
  /// estar avisada desde la primera, no desde la segunda.
  Future<void> _initNotificaciones() async {
    // Tocar el aviso del panel abre la app y, si la oferta sigue viva, su
    // tarjeta. El servicio solo avisa: la decision es de aqui.
    PlatformNotificationPort.onTap = (tripId) {
      _notif.notifyOpened(tripId);
      _abrirOfertaNotificada(tripId);
    };

    // Notificacion de VIAJE ASIGNADO (no de oferta): se abre directamente su
    // panel. Vale tanto si la app estaba viva como si arranco desde el aviso.
    PlatformNotificationPort.onForceAssigned = (tripId) {
      unawaited(_abrirViajeAsignado(null, tripId: tripId));
    };

    _notif
      ..onExpired = _alExpirarOferta
      ..onTakenByOther = _alTomarOtroOferta
      ..onOverlayReject = _alRechazarDesdeOverlay;

    // Si el panel no acepta el aviso, la tarjeta de la app sigue siendo la que
    // manda. Solo se informa en el log, no se rompe nada.
    _subNotif = _notif.events.listen((e) {
      if (e.kind == TripNoticeKind.showFailed) {
        debugPrint('[NOTIF] ${e.message}: ${e.offer.tripId}');
      }
    });

    try {
      await _notif.init();
      await _notif.requestPermission();
    } catch (e) {
      debugPrint('[NOTIF] no se pudo inicializar los avisos: $e');
    }
    // Arranque en frio desde "¡Viaje Asignado!": el plugin entrega el payload
    // en los detalles de lanzamiento, no por callback.
    final pendiente = PlatformNotificationPort.pendingForceTripId;
    PlatformNotificationPort.pendingForceTripId = null;
    if (pendiente != null && pendiente.isNotEmpty) {
      unawaited(_abrirViajeAsignado(null, tripId: pendiente));
    }
    if (mounted) setState(() {});
  }

  /// El conductor abrio la oferta desde el panel. Se abre su tarjeta si sigue
  /// viva y no hay otra en pantalla.
  void _abrirOfertaNotificada(String tripId) {
    if (!mounted) return;
    if (_selectedOffer != null || _lostOffer != null) return;
    final offer = _ofertaCache[tripId];
    final secs = offer?.offerExpiresInSecs;
    if (offer == null || (secs != null && secs <= 0)) {
      _showError('Esa oferta ya no está disponible');
      return;
    }
    _selectOffer(offer);
  }

  // ---------------- VIAJE ASIGNADO POR EL ADMINISTRADOR ----------------

  /// Vuelve a la pantalla principal. Una asignacion manual es una emergencia:
  /// da igual en que pantalla este el chofer, tiene que ver el viaje.
  void _volverAlHome() {
    if (!mounted) return;
    try {
      _scaffoldKey.currentState?.closeDrawer();
    } catch (_) {}
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.popUntil((r) => r.isFirst);
  }

  /// Abre el viaje que el administrador acaba de asignar.
  ///
  /// Se llama desde dos sitios:
  ///  * el WebSocket de la UI (`datos` trae el viaje completo),
  ///  * el toque de la notificacion en segundo plano (`tripId` solamente).
  ///
  /// En ambos casos se pide el viaje al backend porque es la fuente de verdad
  /// (el chofer puede llevar minutos con la app congelada y el evento traer
  /// datos viejos). Si el HTTP falla y el evento traia el viaje, se usa ese.
  Future<void> _abrirViajeAsignado(
    Map<String, dynamic>? datos, {
    String? tripId,
    bool asignacionRecuperada = false,
  }) async {
    final id = (tripId ?? datos?['trip_id'] ?? '').toString();
    if (!mounted || id.isEmpty) return;

    // Si vino de una notificacion, volver al home es lo primero: el aviso
    // pudo tocarse desde Perfil, Historial o un dialogo abierto.
    if (tripId != null) _volverAlHome();

    if (_activeTrip?.tripId == id) return;
    if (_forzandoTripId == id) return;
    _forzandoTripId = id;
    try {
      TripOffer? viaje;
      try {
        viaje = await widget.api.getTrip(id);
      } catch (_) {
        if (datos != null) viaje = TripOffer.fromJson(datos);
      }
      if (!mounted) return;
      if (viaje == null) {
        _mostrarAviso(
          'No se pudo abrir el viaje asignado. Revisa tu conexión.',
        );
        return;
      }
      // Entre el evento y la consulta el viaje pudo cancelarse o completarse.
      if (!estadosViajeVivos.contains(viaje.status)) {
        await _limpiarMarcadorViaje();
        await OfertasBackgroundService.limpiarViajeAsignado();
        if (debeAvisarViajeInactivo(
          asignacionRecuperada: asignacionRecuperada,
        )) {
          _mostrarAviso('Ese viaje ya no está activo');
        }
        return;
      }
      // El evento llega sin que el chofer toque nada: tambien se vuelve al
      // home para que el panel quede a la vista.
      if (datos != null) _volverAlHome();
      await _montarViajeAsignado(viaje);
    } finally {
      _forzandoTripId = null;
    }
  }

  /// Monta el panel del viaje asignado: mismo circuito que aceptar una oferta,
  /// pero sin POST (el viaje ya esta `accepted` en el backend) y deteniendo el
  /// radar de ofertas.
  Future<void> _montarViajeAsignado(TripOffer viaje) async {
    if (!mounted) return;

    // Radar apagado: sin ticker no hay sondeos ni ofertas nuevas mientras el
    // chofer esta ocupado. `_alPerderElViaje` lo vuelve a arrancar.
    _ticker?.cancel();
    _ticker = null;
    _offerTimer?.cancel();
    _lostTimer?.cancel();

    // Retirar cualquier oferta pendiente: ya no aplica, el chofer tiene viaje.
    for (final id in _ofertaCache.keys.toList()) {
      await _notif.resolveTrip(id);
    }
    _ofertaCache.clear();
    _declinedTripIds.clear();
    try {
      await PlatformNotificationPort.cancelForceAssigned(viaje.tripId);
    } catch (_) {}
    await OfertasBackgroundService.limpiarViajeAsignado();

    if (!mounted) return;
    setState(() {
      _activeTrip = viaje;
      _selectedOffer = null;
      _lostOffer = null;
      _lostCountdown = 0;
      _isAccepting = false;
      _aceptandoTripId = null;
      _loading = false;
      _error = null;
      _route = [];
      _routeToPickup = [];
      _rutaEsRecalculada = false;
      _rutaRecogidaEsRecalculada = false;
    });

    // Viaje nuevo: la ruta cacheada era de otro trayecto.
    OsrmService.olvidarCache();
    await _guardarMarcadorViaje(viaje);
    _startTripPoller();
    _cancelacion.cargar(driverId: widget.driverId);
    unawaited(
      _asistente.iniciar(
        tripId: viaje.tripId,
        fase: 'recogida',
        origen: _driverPos,
        destino: viaje.pickup ?? viaje.dropoff ?? _driverPos,
        tipoVehiculo: _tipoVehiculoActivo,
      ),
    );
    _refreshRoutes();
    _mostrarAviso('Viaje asignado por el administrador');
  }

  /// Recupera la asignacion que el servicio de segundo plano detecto mientras
  /// la app estaba minimizada o con el isolate congelado.
  Future<void> _recuperarAsignacionPendiente() async {
    if (!mounted || _activeTrip != null) return;
    final id = await OfertasBackgroundService.leerViajeAsignado();
    if (id == null || id.isEmpty || !mounted) return;
    await OfertasBackgroundService.limpiarViajeAsignado();
    // Si el viaje ya cerró mientras la app estaba en segundo plano, no hay
    // nada que contar: el chofer no tocó ninguna notificación ni pidió viaje.
    await _abrirViajeAsignado(
      null,
      tripId: id,
      asignacionRecuperada: true,
    );
  }

  /// La oferta se agoto sin respuesta. Se cierra la tarjeta y se vuelve al
  /// mapa: expirar NO es perder una carrera contra otro chofer.
  void _alExpirarOferta(TripOffer offer) {
    if (!mounted) return;
    // Solo la oferta que el chofer tiene en pantalla justifica cerrar algo.
    if (_selectedOffer?.tripId != offer.tripId) return;
    unawaited(_notif.handleTripExpired(offer.tripId));
    unawaited(_pushLocalNotif(
      id: 'offer_expired_${offer.tripId}',
      type: 'offer_expired',
      title: 'Solicitud vencida',
      body: 'La solicitud de viaje vencio. No se acepto a tiempo.',
      data: {'tripId': offer.tripId},
      once: true,
    ));
    _cerrarOfertaExpirada(offer);
    _mostrarAviso('La oferta a ${_destino(offer)} expiro sin respuesta');
  }
  /// Cierra la tarjeta de una oferta vencida SIN marcarla como perdida.
  ///
  /// La tarjeta roja de "Aceptado por otro chofer" es para la carrera de
  /// aceptacion (el chofer toca "Aceptar" y otro gano). Una oferta que se
  /// agoto sola no la gano nadie: mostrar ese cartel y bloquear el boton era
  /// el fallo reportado. Aqui solo se limpia el estado y vuelve el mapa.
  void _cerrarOfertaExpirada(TripOffer offer) {
    _offerTimer?.cancel();
    _lostTimer?.cancel();
    if (!mounted) return;
    setState(() {
      if (_selectedOffer?.tripId == offer.tripId) _selectedOffer = null;
      if (_lostOffer?.tripId == offer.tripId) {
        _lostOffer = null;
        _lostCountdown = 0;
      }
      _offerCountdown = 0;
      _offerDeadlineAt = null;
    });
    _refreshRoutes();
    // Si hay más ofertas en cola, mostrar la siguiente sin esperar al ticker.
    unawaited(_tick());
  }

  /// Otro conductor se llevo el viaje. Para este chofer ya no existe.
  void _alTomarOtroOferta(TripOffer offer) {
    if (!mounted) return;
    // Guardado de la carrera de aceptacion: el propio chofer tambien puede
    // llegar aqui si su viaje desaparece del sondeo en plena toma. Su viaje
    // no esta "perdido", y mostrarlo como tal es exactamente el fallo reportado.
    if (_aceptandoTripId == offer.tripId ||
        _activeTrip?.tripId == offer.tripId) {
      return;
    }
    // Solo la oferta que el chofer esta viendo produce la tarjeta roja. Otra
    // oferta de la cache que se lleve alguien no debe cerrar la actual.
    if (_selectedOffer?.tripId != offer.tripId &&
        _lostOffer?.tripId != offer.tripId) {
      return;
    }
    _markOfferLost(offer);
    _mostrarAviso('Otro conductor aceptó el viaje a ${_destino(offer)}');
  }

  /// Una oferta dejo de venir en el sondeo. Se consulta su estado para no
  /// confundir una toma de otro conductor con una cancelacion.
  ///
  /// Si el estado no se puede leer, se retira el aviso en silencio: dar un
  /// veredicto que no se puede sostener seria peor que no decir nada.
  Future<_FinOferta> _retirarAvisoSiDesaparecio(String tripId) async {
    // Si el viaje es nuestro (aceptacion en vuelo o ya en curso), que haya
    // dejado de salir en el sondeo NO es que "otro conductor lo tomó" (es
    // justo lo contrario). Sin este guardado, el chofer que ganaba el viaje
    // recibia la carta de "Aceptado por otro chofer" sobre su propia carrera.
    if (tripId == _aceptandoTripId || tripId == _activeTrip?.tripId) {
      await _notif.handleOfferGone(tripId);
      return _FinOferta.esMia;
    }

    TripOffer? offer;
    var lecturaFallida = false;
    try {
      offer = await widget.api.getTrip(tripId);
    } catch (_) {
      offer = null;
      lecturaFallida = true;
    }

    if (lecturaFallida || offer == null) {
      // Sin estado real no se da un veredicto. Antes, un fallo de red se
      // convertia en "la oferta expiro" (o en "otro conductor" si la lectura
      // venia incompleta), dos mensajes que no se podian sostener.
      await _notif.handleOfferGone(tripId);
      return _FinOferta.desconocida;
    }

    final status = offer.status;
    if (status == 'accepted' ||
        status == 'driver_on_the_way' ||
        status == 'in_progress' ||
        status == 'driver_assigned') {
      // Un 'accepted' con nuestro driver_id es un viaje ganado por nosotros,
      // no un viaje perdido. (El guardado de arriba ya cubre el caso comun;
      // este cubre cualquier otra secuencia en que el sondeo llegue antes.)
      final propietario = offer.tripDriverId;
      if (propietario != null && propietario == widget.driverId) {
        await _notif.handleOfferGone(tripId);
        return _FinOferta.esMia;
      }
      await _notif.handleTripTakenByOther(tripId);
      unawaited(_pushLocalNotif(
        id: 'offer_taken_$tripId',
        type: 'offer_taken',
        title: 'Viaje tomado por otro chofer',
        body: 'Otro chofer aceptó el viaje primero.',
        data: {'tripId': tripId},
        once: true,
      ));
      return _FinOferta.tomadaPorOtro;
    }
    if (status == 'cancelled' || status == 'rejected') {
      await _notif.handleTripCancelled(tripId);
      return _FinOferta.cancelada;
    }
    await _notif.handleTripExpired(tripId);
    unawaited(_pushLocalNotif(
      id: 'offer_expired_$tripId',
      type: 'offer_expired',
      title: 'Solicitud vencida',
      body: 'La solicitud de viaje venció. No se aceptó a tiempo.',
      data: {'tripId': tripId},
      once: true,
    ));
    return _FinOferta.expirada;
  }

  /// Destino legible de una oferta, para los avisos.
  String _destino(TripOffer offer) {
    final d = offer.dropoffAddress;
    if (d != null && d.trim().isNotEmpty) return d.trim();
    return 'otro destino';
  }

  /// Aviso efimero en la parte de abajo. Se usa en lugar de los avisos de
  /// error porque no son fallos: son el desenlace normal de una oferta.
  void _mostrarAviso(String texto) {
    if (!mounted) return;
    final mq = ScaffoldMessenger.maybeOf(context);
    if (mq == null) return;
    mq.hideCurrentSnackBar();
    mq.showSnackBar(SnackBar(content: Text(texto)));
  }

  /// Dos tipos de vehiculo son el mismo solo si coinciden EXACTAMENTE.
  ///
  /// La comparacion va sobre el valor normalizado (sin tildes, sin espacios y
  /// en minusculas) porque la base guarda 'básico' con tilde y la app escribe
  /// 'basico'. Sin normalizar, un chofer basico descartaria sus propias ofertas.
  ///
  /// Si alguno de los dos se desconoce devuelve false: no se puede afirmar que
  /// dos desconocidos coincidan. Preferimos taparnos una oferta a ofrecer un
  /// viaje de moto a un chofer de taxi.
  bool _mismoTipo(String? a, String? b) {
    final na = _normTipo(a);
    final nb = _normTipo(b);
    if (na == null || nb == null) return false;
    return na == nb;
  }

  String? _normTipo(String? valor) {
    if (valor == null) return null;
    final texto = valor.trim();
    if (texto.isEmpty) return null;
    return texto.toLowerCase();
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 4), (_) => _tick());
  }

  /// Mantiene al día los dos contadores del viaje con el reloj del servidor:
  /// la cortesía mientras el pasajero no sube y el tiempo de trayecto cuando
  /// ya va en marcha. El teléfono puede ir desfasado; lo que se cobra lo decide
  /// el backend al cerrar.
  void _mantenerRelojes([TripOffer? viaje]) {
    final estado = (viaje ?? _activeTrip)?.status;

    if (estado != 'driver_arrived') {
      _esperaTimer?.cancel();
      _esperaTimer = null;
    } else if (!(_esperaTimer?.isActive ?? false)) {
      _esperaTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || _activeTrip?.status != 'driver_arrived') {
          _esperaTimer?.cancel();
          _esperaTimer = null;
          return;
        }
        setState(() {});
      });
    }

    if (estado != 'in_progress') {
      _viajeTimer?.cancel();
      _viajeTimer = null;
    } else if (!(_viajeTimer?.isActive ?? false)) {
      _viajeTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || _activeTrip?.status != 'in_progress') {
          _viajeTimer?.cancel();
          _viajeTimer = null;
          return;
        }
        setState(() {});
      });
    }
  }

  Future<void> _tick() async {
    // En vista previa ([_panelDemo]) no se piden ofertas: el viaje ficticio
    // se ve sin que una tarjeta real lo tape ni el sondeo lo quite.
    if (_panelDemo) return;
    // Pausado no se sondea nada: las ofertas solo existen "En linea".
    if (!_online) return;
    // Latido para el servicio en primer plano: este sondeo (4 s) mantiene
    // fresco el indicador. Si deja de correr, el servicio asume que el
    // proceso se congel o se cerro y toma el relevo del sondeo.
    unawaited(OfertasBackgroundService.latido());
    if (_online && _activeTrip != null) return;

    // El saldo se repinta con el mismo ritmo que las ofertas: asi el boton
    // "Aceptar" se bloquea en cuanto el fondo se pone en rojo, sin que el
    // chofer tenga que recargar para desbloquearlo.
    _refrescarSaldo();

    try {
      // Mi Garaje: el tipo ahora es estado (vehiculo activo del garaje). El
      // backend lo comprueba igual con la base, esta es solo la puerta de
      // entrada.
      final tipoChofer = _tipoVehiculoActivo;

      // Sin tipo declarado no se sondea nada. El backend ya devuelve una lista
      // vacia en ese caso, pero no se le pregunta: si el filtro del servidor
      // llegara a fallar, este chofer veria ofertas de vehiculos que no son el
      // suyo y no tendria forma de saber por que.
      if (tipoChofer == null) {
        if (_avisoSinTipoMostrado != widget.profile.id) {
          _avisoSinTipoMostrado = widget.profile.id;
          _mostrarAviso(
            'No tienes un vehículo activo en Mi Garaje, por eso no te llegan '
            'ofertas. Añade uno o espera la aprobación del administrador.',
          );
        }
        return;
      }

      final list = await widget.api.getNearbyRequestedTrips(
        _driverPos.latitude,
        _driverPos.longitude,
        driverId: widget.driverId,
        // El backend filtra por esto: solo llegan ofertas del mismo tipo de
        // vehiculo que declara el chofer.
        vehicleType: tipoChofer,
      );
      if (!mounted) return;
      final now = DateTime.now().toUtc();

      // SEGUNDA BARRERA. El backend ya filtra, pero el filtro tambien se
      // comprueba aqui: si el tipo viaja mal, o el backend cambia, o llega una
      // oferta por otra via (una notificacion push, una recuperacion del estado), este
      // chofer no debe ver un viaje que no puede hacer. Moto con moto, triciclo
      // con triciclo, basico con basico, confort con confort. Sin excepciones.
      final deOtroTipo = list
          .where((o) => !_mismoTipo(o.vehicleType, tipoChofer))
          .toList();
      if (deOtroTipo.isNotEmpty) {
        debugPrint(
          '[OFERTA] DESCARTADAS por tipo: '
          '${deOtroTipo.map((o) => "${o.tripId}:${o.vehicleType}").join(", ")} '
          '(el chofer es $tipoChofer)',
        );
      }

      final propias = list
          .where((o) => _mismoTipo(o.vehicleType, tipoChofer))
          .toList();

      for (final o in propias) {
        final dl = _offerDeadlineRaw(o);
        debugPrint(
          '[OFERTA] trip=${o.tripId} tipo=${o.vehicleType} '
          'pickup=${o.pickup} '
          'deadline=${dl?.toIso8601String()} ahora=${now.toIso8601String()} '
          'vence=${dl == null ? "sin-plazo" : dl.isAfter(now)}',
        );
      }
      debugPrint(
        '[OFERTA] recibidas=${list.length} propias=${propias.length} '
        'online=$_online '
        'activeTrip=${_activeTrip?.tripId} lost=${_lostOffer?.tripId} '
        'selected=${_selectedOffer?.tripId}',
      );
      final offers = propias.where((o) {
        if (o.pickup == null) return false;
        if (_declinedTripIds.contains(o.tripId)) return false;
        // `offer_expires_in_secs` lo calcula el servidor. Si ya es 0 la oferta
        // vencio: no se pinta ni se deja aceptar. Comparar solo el deadline
        // dejaba pasar estas porque se recalculaba con `DateTime.now()` y
        // quedaba unos milisegundos por delante del `now` del sondeo.
        final secs = o.offerExpiresInSecs;
        if (secs != null && secs <= 0) {
          debugPrint('[OFERTA] descartada por vencida: ${o.tripId}');
          return false;
        }
        final deadline = _offerDeadlineRaw(o);
        return deadline == null || deadline.isAfter(now);
      }).toList();
      debugPrint(
        '[OFERTA] filtradas=${offers.length} '
        'ids=${offers.map((o) => o.tripId).toList()}',
      );

      // Una oferta que el backend ya no devuelve puede estar tomada por otro
      // conductor, cancelada o simplemente vencida. El sondeo no dice cual, y
      // avisar "otro conductor" de un viaje cancelado seria una falta de
      // respeto, asi que se consulta el estado real antes de acusar a nadie.
      // Las rechazadas por el propio chofer se excluyen: ya se sabe por que
      // desaparecieron y no deben producir ningun aviso.
      final desaparecidas = _ofertaCache.keys
          .where(
            (id) =>
                !offers.any((o) => o.tripId == id) &&
                !_declinedTripIds.contains(id),
          )
          .toList();
      final desenlaces = <String, _FinOferta>{};
      for (final id in desaparecidas) {
        _ofertaCache.remove(id);
        desenlaces[id] = await _retirarAvisoSiDesaparecio(id);
      }

      final selected = _selectedOffer;
      final stillThere =
          selected != null && offers.any((o) => o.tripId == selected.tripId);
      if (selected != null && !stillThere) {
        // La oferta salio del sondeo. Solo una derrota real contra otro chofer
        // pinta la tarjeta roja; expirada o cancelada se cierran en silencio.
        // `_retirarAvisoSiDesaparecio` ya consulto el estado real y aviso al
        // panel; para "otro chofer" su callback deja la tarjeta correcta.
        final fin = desenlaces[selected.tripId];
        if (fin == _FinOferta.tomadaPorOtro) {
          _markOfferLost(selected);
        } else if (fin == _FinOferta.expirada || fin == _FinOferta.cancelada) {
          setState(() => _selectedOffer = null);
        }
        // `esMia` (aceptacion en vuelo) y `desconocida` (fallo de red) se
        // dejan como estan: la cuenta atras local o la aceptacion en curso
        // resuelven el caso sin inventar un veredicto.
      }

      // La tarjeta interna es la interfaz principal de la oferta: se abre en
      // cuanto el sondeo la ve. El aviso del panel es solo el complemento que
      // hace que el telefono suene y quede constancia si no esta mirando.
      for (final o in offers) {
        _ofertaCache[o.tripId] = o;
      }
      _ofertaCache.removeWhere((id, _) => !offers.any((o) => o.tripId == id));

      for (final o in offers) {
        await _notif.showTripRequest(o);
      }

      if (_selectedOffer == null && _lostOffer == null && offers.isNotEmpty) {
        _selectOffer(offers.first);
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  void _setDriverPos(
    LatLng p, {
    double? rumbo,
    double? velocidadKmh,
    double? precisionMetros,
  }) {
    // Filtro adaptativo con la precision del fix. Devuelve la posicion real
    // suavizada, sin encajar: es la que se publica al backend y al pasajero.
    final suave = _filtroGps.filtrar(
      p,
      accuracyMetros: precisionMetros,
      velocidadKmh: velocidadKmh,
    );
    final velocidad = velocidadKmh ?? _filtroGps.velocidadKmh;

    // Con ruta de viaje se encaja sobre la polilínea calculada por calles. Sin
    // ruta (chofer libre, o viaje al que aún no llegó el trazado) se dibuja el
    // punto anclado a la vía más cercana que trae Supabase. En ambos casos se
    // encaja la posición YA filtrada, nunca el GPS crudo: encajar el ruido del
    // sensor es lo que metía el coche en las manzanas al girar.
    final sinRuta = _activeTrip == null || _rutaParaMatching.isEmpty;
    final ajuste = sinRuta
        ? null
        : _mapMatching.ajustar(
            suave,
            rumbo: rumbo ?? _nav.rumbo,
            precisionMetros: precisionMetros,
            velocidadKmh: velocidad,
          );
    final anclada = _nav.posicionAnclada;
    final anclajeValido =
        sinRuta && LocationService.distanceBetween(suave, anclada) <= 80.0;
    final marcador = ajuste?.posicion ?? (anclajeValido ? anclada : suave);

    setState(() => _driverPos = marcador);
    // Con el chofer libre la camara sigue este mismo punto anclado; se guarda
    // aqui para que el primer pintado ya salga centrado sin esperar al 1 Hz.
    if (_activeTrip == null && !_manualPos) _centroLibre = marcador;
    _publicarRuta();
    // Al backend y al pasajero va la posicion REAL filtrada, no la encajada:
    // enviar un punto proyectado falsearia donde esta el coche de verdad.
    final publicada = suave;
    // Ultima posicion que conoce el servicio en primer plano: si tiene que
    // relevar el sondeo (app cerrada), usa este punto.
    unawaited(
      OfertasBackgroundService.guardarUltimaPosicion(
        publicada.latitude,
        publicada.longitude,
      ),
    );
    // El asistente aprende la posicion y avanza pasos por radio de 30 m.
    _asistente.conPosicion(publicada, velocidadKmh: velocidad);
    // Y via WebSocket (push) al pasajero del viaje activo.
    _ws.posicion(
      publicada.latitude,
      publicada.longitude,
      rumbo,
      speed: velocidad,
    );
    if (_online) {
      // El rumbo viaja con la posicion: el cliente lo usa para orientar la
      // camara 3D hacia adelante, como la vista del chofer. Solo con rumbo
      // DE VERDAD (sensor o GPS con bandera),nunca un 0 inventado. La
      // velocidad decide el zoom dinamico del cliente.
      widget.api
          .setDriverLocation(
            widget.driverId,
            publicada.latitude,
            publicada.longitude,
            bearing: rumbo,
            speed: velocidad,
          )
          .catchError((_) {});
    }

    // Cadencia minima entre refrescos de ruta.
    //
    // El modo flota entrega cada 10 s o cada 20 m, lo que llegue antes. A 30 km/h
    // son 20 m en 2,4 s, y `_refreshRoutes` se llevaba por delante una peticion
    // a OSRM cada dos segundos y medio sin que la ruta cambiase: el destino no
    // se mueve y el trazado tampoco.
    //
    // El detector de desvios no se resiente: va por su propio canal a 1 Hz, con
    // la posicion y la velocidad ya filtradas. 10 s es ademas el intervalo que el
    // modo flota ya usaba para el latido al backend, con lo que la ruta queda
    // sincronizada con el.
    final ahora = DateTime.now();
    final ultimo = _ultimoRefreshRuta;
    if (ultimo != null &&
        ahora.difference(ultimo).inMilliseconds <
            _intervaloRefreshRuta.inMilliseconds) {
      return;
    }
    _ultimoRefreshRuta = ahora;
    _refreshRoutes();
  }

  /// Minimo entre dos `_refreshRoutes` lanzados desde [_setDriverPos].
  static const Duration _intervaloRefreshRuta = Duration(seconds: 10);

  /// Cuando se lanzo el ultimo `_refreshRoutes` desde [_setDriverPos].
  ///
  /// Reloj de pared y no monotono a proposito: compara dos instantes de la misma
  /// serie, y un salto de hora del movil solo hace que se refresque antes o
  /// despues, nunca que se bloquee el refresco para siempre.
  DateTime? _ultimoRefreshRuta;

  // ---------------- GPS ----------------

  /// Pide permiso, muestra la posicion real y la mantiene actualizada.
  Future<void> _initGps() async {
    final state = await LocationService.ensurePermission();
    if (!mounted) return;

    if (state != LocationPermissionState.granted) {
      setState(() => _gpsState = state);
      // Sin GPS se puede seguir usando la app, pero avisamos de que la
      // posicion no sera la real.
      return;
    }

    // Posicion guardada por el sistema: aparece al instante y luego se
    // sustituye por la del GPS cuando este responde.
    _filtroGps.reiniciar();
    final last = await LocationService.lastKnown();
    if (last != null && mounted) {
      setState(() => _gpsState = LocationPermissionState.granted);
      _setDriverPos(last);
      // El zoom alto de aqui ya no se aplica: con la camara gestionada por
      // `NavigationMapView`, la unica forma de fijarlo seria un
      // `CameraUpdate` suelto, que se pelearia con el siguiente tic del GPS.
      // La vista arranca con el zoom de la fase, que ya es de calle.
    }

    final first = await LocationService.current();
    if (first != null && mounted) {
      setState(() => _gpsState = LocationPermissionState.granted);
      _setDriverPos(first);
      _activarCamaraDeFase();
    } else if (mounted) {
      setState(() => _gpsState = LocationPermissionState.granted);
    }

    _gpsSub?.cancel();

    // Dos flujos con ritmos distintos y papeles distintos:
    //
    //  * `watch()` es el modo FLOTA (10 s / 20 m). Solo actualiza la posicion
    //    que se dibuja y la que ve el backend. Es el que manda cuando el
    //    vehiculo esta parado o sin viaje.
    //  * `watchNavegacion()` (1 Hz + sensor de rumbo) lo consume el servicio de
    //    navegacion, que es quien mueve la camara.
    //
    // Se escuchan los dos porque el modo flota no se puede dejar de usar: al
    // cerrarse la app es el que mantiene la posicion al dia.
    _gpsSub = LocationService.watch().listen((fix) {
      if (!mounted) return;
      // La posicion movida a mano tiene prioridad sobre el GPS.
      if (_manualPos) return;
      setState(() => _gpsState = LocationPermissionState.granted);
      // `fix.rumbo` ya combina sensor y GPS (ver `GeoFix`). Mientras el coche
      // va despacio o esta parado el rumbo no vale nada: mejor no enviarlo y
      // que el cliente conserve el ultimo valido.
      final rumbo = ((fix.velocidadKmhSiHay ?? 0) > 3.0 && fix.rumbo != null)
          ? fix.rumbo
          : null;
      // El rumbo que se publica al cliente (WS y /drivers/location) es el
      // mismo que orienta el mapa: GPS + Kalman. Con viaje lo mantiene
      // [_nav]; sin viaje, [_bearingLibre]. Ya no se usa la geometria de la
      // ruta: en un cruce el trazado puede apuntar a otra calle.
      final rumboFiltrado = _activeTrip != null ? _nav.rumbo : _bearingLibre;
      _setDriverPos(
        fix.position,
        rumbo: rumboFiltrado ?? rumbo,
        velocidadKmh: fix.velocidadKmhSiHay,
        precisionMetros: fix.accuracy,
      );
    });
  }

  /// Pone la camara en el modo que toca segun la fase del viaje.
  ///
  /// Sin viaje: norte arriba, sin tilt, sin heading-up. La camara libre la lleva
  /// [_aplicarCamaraLibre] y se apaga el servicio de navegacion.
  void _activarCamaraDeFase() {
    final fase = _faseCamara;
    if (fase == null) {
      _nav.apagar();
      final ctl = _controlador;
      if (ctl != null) NavCamera.aplicarFase(ctl, _driverPos, status: null);
      _recalc.detener();
      return;
    }
    // Se pasa la posicion real del GPS: el servicio la usa como punto de partida
    // en vez del punto fijo por defecto, que hacia que el mapa y la flecha
    // aparecieran en el centro de La Habana al arrancar un viaje.
    //
    // `rumboInicial` siembra el filtro con el ultimo rumbo libre para que el
    // mapa no salte al norte mientras llegan dos fixes con desplazamiento.
    _nav.activar(
      fase,
      posicionConocida: _driverPos,
      rumboInicial: _bearingLibre,
    );
  }

  /// Vuelve a pedir el permiso y recentra el mapa en la posicion real.
  Future<void> _enableGps() async {
    final state = await LocationService.ensurePermission();
    if (!mounted) return;
    setState(() {
      _gpsState = state;
    });
    if (state == LocationPermissionState.granted) {
      _manualPos = false;
      _filtroGps.reiniciar();
      final p = await LocationService.current();
      if (p != null && mounted) {
        setState(() => _driverPos = p);
        NavCamera.reset();
        final ctl = _controlador;
        if (ctl != null) NavCamera.centrar(ctl, p);
        _setDriverPos(p);
        // Si hay viaje, el modo navegacion recupera el control de la camara.
        if (_faseCamara != null) {
          // `recentrar` ademas fija zoom 19 y tilt 55 mientras siga parado, que
          // es lo que quiere quien pulsa esto: ver la calle de cerca, inclinada.
          _nav.recentrar();
        }
      }
    }
  }

  /// Vuelve a seguir el GPS despues de haber movido el pin a mano.
  void _followGpsAgain() {
    setState(() {
      _manualPos = false;
      _gpsState = LocationPermissionState.granted;
    });
    _centrarEnMi();
  }

  /// Centra el mapa en la posicion del chofer, inclinado.
  ///
  /// Es lo que hace el boton de "mi ubicacion". Tres cosas a la vez:
  ///
  ///  * Vuelve a la posicion real del GPS, deshaciendo cualquier pin movido a
  ///    mano.
  ///  * Recupera el modo navegacion si habia un viaje, que es lo que devuelve
  ///    el seguimiento con rumbo y velocidad.
  ///  * Aplica la inclinacion, que es lo que se le pide al boton.
  ///
  /// El tilt se aplica con `NavCamera.centrar`, no con el del servicio, porque
  /// el servicio solo inclina si [ApiConfig.velocidadMinimaTilt] se supera y
  /// uno va a pulsar esto parado en casi todos los casos. Sin esto, el boton
  /// devolvia la vista a 2D.
  void _centrarEnMi() async {
    final p = await LocationService.current();
    if (!mounted) return;

    setState(() {
      _manualPos = false;
      _gpsState = LocationPermissionState.granted;
      if (p != null) {
        _driverPos = p;
      }
    });
    if (p == null) {
      return;
    }

    NavCamera.reset();
    final ctl = _controlador;
    if (ctl != null) {
      NavCamera.centrar(
        ctl,
        p,
        // `seguir: true` conserva el rumbo en vez de volver al norte arriba:
        // recentrar no significa desorientarse.
        seguir: true,
        tilt: _tiltAlRecentrar,
      );
    }

    // Si hay viaje, el servicio recupera el control y su tilt adaptativo pasa
    // a mandar por encima de este.
    if (_faseCamara != null) {
      _nav.recentrar();
    } else if (mounted) {
      setState(() {});
    }
  }

  /// Inclinacion que aplica el boton de recentrar, en grados.
  ///
  /// El mismo valor con el que entra el mapa al activarse la navegacion, para
  /// que el boton no cambie el aspecto de la vista.
  double get _tiltAlRecentrar => ApiConfig.tiltEntradaNavegacion;

  /// Calcula con OSRM la ruta por carretera conductor->recogida y
  /// recogida->destino, tanto para la oferta seleccionada como para el
  /// viaje activo.
  Future<void> _refreshRoutes() async {
    final req = ++_routeReq;

    LatLng? pickup;
    LatLng? dropoff;
    final active = _activeTrip;
    if (active != null && active.pickup != null) {
      pickup = active.pickup;
      dropoff = active.dropoff;
    } else {
      final offer = _selectedOffer;
      if (offer != null && offer.pickup != null) {
        pickup = offer.pickup;
        dropoff = offer.dropoff;
      }
    }

    if (pickup == null) {
      if (!mounted || req != _routeReq) return;
      setState(() {
        _routeToPickup = const [];
        _toPickupKm = null;
        _toPickupMin = null;
        _tripKm = null;
        _tripMin = null;
      });
      _publicarRuta();
      return;
    }

    // Con una oferta seleccionada se calculan las dos rutas (resumen del
    // modal); durante la carrera activa solo la correspondiente al tramo en
    // curso:
    //   - fase de recogida ('accepted'/'driver_arrived') ? ruta de recogida.
    //   - fase de traslado ('in_progress') ? ruta hacia el destino.
    final inTripPhase = active != null && active.status == 'in_progress';

    // Si la ruta buena es una recalculada por un desvio, no se pregunta nada.
    //
    // La comprobacion va ANTES del await, no despues. Preguntar y luego
    // descartar tiraba el trabajo: `_refreshRoutes` entra por cada fix del modo
    // flota (cada 10 s o cada 20 m, lo que llegue antes: a 30 km/h, 2,4 s) y por
    // el sondeo del viaje cada 4 s. En la fase de recogida el origen es la
    // posicion en vivo del coche, con lo que la cache exacta de `OsrmService`
    // nunca acierta y cada llamada es una peticion real al backend. Medido: 180
    // rechazos en 5 min 30, todos de peticiones cuyo resultado se iba a la
    // basura.
    //
    // Aqui solo queda pendiente mantener al dia el encuadre y el detector, que
    // van por su cuenta y no necesitan la ruta de OSRM.
    if (inTripPhase ? _rutaEsRecalculada : _rutaRecogidaEsRecalculada) {
      _vecesRutaProtegida++;
      if (_vecesRutaProtegida == 1 || _vecesRutaProtegida % 60 == 0) {
        TrazaFichero.instancia.escribir(
          '[RUTA] recalculada vigente: no se '
          'pregunta a OSRM ($_vecesRutaProtegida veces)',
        );
      }
      _encuadrarTrayecto(pickup: pickup, dropoff: inTripPhase ? dropoff : null);
      _arrancarRecalc(inTripPhase ? dropoff : pickup, inTripPhase);
      _publicarRuta();
      return;
    }

    final OsrmRoute? toPickup;
    final OsrmRoute? toDropoff;
    if (inTripPhase) {
      toPickup = null;
      toDropoff = dropoff != null
          ? await OsrmService.route(pickup, dropoff,
              vehicleType: _tipoVehiculoActivo)
          : null;
    } else {
      toPickup = await OsrmService.route(_driverPos, pickup,
          vehicleType: _tipoVehiculoActivo);
      toDropoff = null;
    }
    if (!mounted || req != _routeReq) return;
    setState(() {
      // Sin ruta recalculada, la de OSRM es la buena y se aplica entera.
      // Si OSRM falla de forma transitoria (red), se conserva la ultima ruta
      // valida: dejar `_route` vacia hacia que el marcador perdiera la
      // geometria y saltara entre modos.
      if (inTripPhase) {
        if (toDropoff != null) {
          _route = toDropoff.points;
          _tripKm = toDropoff.distanceKm;
          _tripMin = toDropoff.durationMinutes;
        }
      } else {
        if (toPickup != null) {
          _routeToPickup = toPickup.points;
          _toPickupKm = toPickup.distanceKm;
          _toPickupMin = toPickup.durationMinutes;
        }
      }
    });
    // Sin geometria de calles no se dibuja nada: una recta entre extremos
    // puede atravesar edificios y confundir al chofer. El detalle del fallo ya
    // lo loguea `OsrmService.route`.
    if (inTripPhase && toDropoff == null && dropoff != null) {
      debugPrint('[OSRM] FALLA - sin linea al destino');
    } else if (!inTripPhase && toPickup == null) {
      debugPrint('[OSRM] FALLA - sin linea a la recogida');
    }
    _encuadrarTrayecto(pickup: pickup, dropoff: inTripPhase ? dropoff : null);

    // El recalculo de desvio solo tiene sentido con una ruta que seguir y un
    // destino. Se arranca DESPUES de fijar `_route`, porque el servicio toma la
    // polilinea tal cual para medir la distancia perpendicular.
    _arrancarRecalc(inTripPhase ? dropoff : pickup, inTripPhase);
    _publicarRuta();
  }

  /// Veces que se ha ahorrado la peticion a OSRM por tener ruta recalculada.
  ///
  /// El arreglo esta dentro de [_refreshRoutes], antes del `await`: por eso ya
  /// no hace falta comparar con lo que traia OSRM, porque ya no se le pregunta.
  /// Antes este numero contaba los rechazos, que era una forma indirecta de
  /// contar las peticiones desperdiciadas; ahora cuenta directamente las
  /// evitadas. Antes hubo 180 rechazos en 5 min 30: si tras el arreglo el
  /// numero crece tambien, lo que se cuenta son las veces que se ha saltado la
  /// peticion, no las perdidas.
  int get vecesRutaProtegida => _vecesRutaProtegida;

  int _vecesRutaProtegida = 0;

  /// Le pasa al servicio de navegacion el trazado que se esta siguiendo.
  ///
  /// El trazado se conserva para la traza de diagnostico y para dibujar la
  /// polilinea, ya NO para orientar el mapa: la camara gira con el rumbo GPS +
  /// Kalman. La ruta dice por donde se va, no hacia donde apunta el coche.
  ///
  /// Se llama cuando cambia la ruta o la posicion, no en cada repintado: el
  /// servicio ya recibe la posicion viva por su propio canal, de [_rutaVisible]
  /// solo le interesa el trazado.
  void _publicarRuta() {
    // Al servicio le van DOS rutas: la que se dibuja (con recta de respaldo) y
    // la de calles reales, que es la que debe encajar su propia posición. Sin
    // el segundo parametro su map-matching se quedaba vacio y el marcador del
    // chofer seguia yendo por los edificios.
    _nav.informarRuta(_rutaVisible, rutaParaMatching: _rutaParaMatching);
    _mapMatching.actualizarRuta(_rutaParaMatching);
  }

  /// Arranca (o reinicia) la deteccion de desvio para el tramo en curso.
  void _arrancarRecalc(LatLng? destino, bool enTraslado) {
    final trazado = enTraslado ? _route : _routeToPickup;
    if (destino == null || trazado.length < 2) {
      _recalc.detener();
      return;
    }
    _recalc.iniciar(ruta: trazado, destino: destino);
  }

  /// Fase del viaje para la que se esta encuadrando el mapa.
  String? get _faseCamara {
    final t = _activeTrip;
    if (t == null) return null;
    if (t.status == 'in_progress') return 'in_progress';
    if (t.status == 'driver_arrived') return 'driver_arrived';
    if (t.status == 'driver_on_the_way') return 'accepted';
    if (t.status == 'accepted') return 'accepted';
    return 'otra';
  }

  /// Encuadre del trayecto: chofer + destino + ruta, con el zoom de la fase.
  ///
  /// Solo reencuadra cuando cambia la fase o el trayecto. El GPS refresca cada
  /// pocos segundos y, si se reencuadrara en cada tick, el mapa se moveria solo
  /// y el chofer no podria mirarlo ni apartarlo.
  ///
  /// Durante la navegacion esto NO hace nada: del seguimiento continuo se
  /// encarga `_nav`, que mueve la camara cada frame. Aqui solo se.actua en los
  /// saltos discretos de fase, que si exigen reencuadre, y al volver del modo
  /// navegacion.
  void _encuadrarTrayecto({LatLng? pickup, LatLng? dropoff}) {
    final fase = _faseCamara;
    if (fase != _faseEncuadre) {
      _faseEncuadre = fase;
      _trayectoEncuadre = null;
      NavCamera.reset();
      if (fase == null) {
        // Sin viaje: la camara vuelve al modo libre. Se olvida el ancla del
        // filtro para no medir el rumbo contra una posicion de hace minutos.
        _nav.apagar();
        _nav.reiniciarRumbo();
        return;
      }
      // Cambio de fase: el servicio de navegacion toma el relevo. Se le pasa la
      // posicion real por el mismo motivo que en [_activarCamaraDeFase] y el
      // ultimo rumbo libre para sembrar el filtro sin salto al norte.
      _nav.activar(
        fase,
        posicionConocida: _driverPos,
        rumboInicial: _bearingLibre,
      );
    }
    final objetivo = dropoff ?? pickup;
    if (objetivo == null) return;

    // la ruta da la forma real del trayecto; si no hay, con los extremos basta
    final puntos = <LatLng>[_driverPos];
    if (objetivo != _driverPos) puntos.add(objetivo);
    List<LatLng> trazado;
    if (_tripPhase && _route.length >= 2) {
      trazado = _route;
    } else if (_pickupPhase && _routeToPickup.length >= 2) {
      trazado = _routeToPickup;
    } else {
      trazado = const [];
    }
    if (trazado.isNotEmpty) puntos.addAll(trazado);
    if (puntos.length < 2) return;

    final firma =
        '${objetivo.latitude.toStringAsFixed(5)},'
        '${objetivo.longitude.toStringAsFixed(5)}|$fase|${trazado.length}';
    if (firma == _trayectoEncuadre) return; // nada nuevo que encuadrar
    _trayectoEncuadre = firma;

    // Mientras la camara sigue al vehiculo no se reencuadra: si se hiciera, el
    // mapa saltaria al trayecto completo y perderia el heading-up. El
    // encuadre completo queda para el boton "ver trayecto".
    if (_nav.debeSeguir) return;

    final ctl = _controlador;
    if (ctl != null) NavCamera.encuadrar(ctl, puntos);
  }

  // ---------------- OFERTA SELECCIONADA ----------------

  /// Asegura el permiso "Mostrar sobre otras apps" al llegar una solicitud.
  ///
  /// Sin este permiso, la oferta puede quedar oculta detras de Waze/Maps u
  /// otras apps. Solo se avisa una vez por sesion para no molestar.
  Future<void> _asegurarOverlayParaOferta() async {
    if (_overlayAvisado || !mounted) return;
    bool puede = false;
    try {
      puede = await LocationService.canDrawOverlays();
    } catch (_) {
      return;
    }
    if (!mounted || puede) return;
    _overlayAvisado = true;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Mostrar sobre otras apps'),
        content: const Text(
          'Para que las solicitudes de viaje aparezcan por encima de otras '
          'apps (por ejemplo Waze o Google Maps), activa "Mostrar sobre otras '
          'apps" para RapiTaxi.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Ahora no'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              unawaited(LocationService.requestOverlayPermission());
            },
            child: const Text('Abrir ajustes'),
          ),
        ],
      ),
    );
  }

  void _selectOffer(TripOffer offer) {
    // Una oferta vencida no se presenta ni se deja aceptar.
    final restantes = offer.offerExpiresInSecs;
    if (restantes != null && restantes <= 0) return;
    _offerTimer?.cancel();
    _lostTimer?.cancel();
    final now = DateTime.now().toUtc();
    final maxSecs = offer.offerExpiresInSecs ?? _offerLimitSecs;
    final deadline =
        _offerDeadlineRaw(offer) ?? now.add(Duration(seconds: maxSecs));
    setState(() {
      _selectedOffer = offer;
      _error = null;
      _lostOffer = null;
      _lostCountdown = 0;
      _offerDeadlineAt = deadline;
      _offerCountdown = deadline.difference(now).inSeconds.clamp(0, maxSecs);
    });
    _startOfferCountdown();
    _refreshRoutes();
    unawaited(_asegurarOverlayParaOferta());
    unawaited(OfertasBackgroundService.mostrarOverlayOferta(
      tripId: offer.tripId,
      pickup: (offer.requestAddress?.trim().isNotEmpty == true)
          ? offer.requestAddress!.trim()
          : 'Dirección pendiente de confirmar',
      dropoff: offer.dropoffAddress?.trim(),
      fare: offer.totalFare?.toStringAsFixed(0),
      currency: offer.currency,
      expiresInSecs: _offerCountdown > 0 ? _offerCountdown : maxSecs,
    ));
    if (offer.tieneCampana) {
      final hoy = DateTime.now();
      final day = '${hoy.year}-${hoy.month.toString().padLeft(2, '0')}-${hoy.day.toString().padLeft(2, '0')}';
      unawaited(_pushLocalNotif(
        id: 'driver_bonus_$day',
        type: 'bonus',
        title: 'Bonificacion disponible',
        body: 'Hay bonificaciones disponibles hoy. Entra y revisa.',
        once: true,
      ));
    }
  }

  DateTime? _offerDeadlineRaw(TripOffer o) {
    // El servidor envia los segundos que le quedan al viaje. Es la unica
    // fuente fiable: si el reloj del dispositivo va adelantado, comparar
    // `requested_at` contra DateTime.now() daria la oferta por vencida
    // nada mas recibirla.
    final secs = o.offerExpiresInSecs;
    if (secs != null) {
      return DateTime.now().toUtc().add(Duration(seconds: secs));
    }
    final raw = o.requestedAt;
    if (raw == null || raw.isEmpty) return null;
    final d = DateTime.tryParse(raw);
    if (d == null) return null;
    final utc = (raw.endsWith('Z') || raw.contains('+'))
        ? d.toUtc()
        : DateTime.utc(
            d.year,
            d.month,
            d.day,
            d.hour,
            d.minute,
            d.second,
            d.millisecond,
          );
    return utc.add(const Duration(seconds: _offerLimitSecs));
  }

  void _startOfferCountdown() {
    _offerTimer?.cancel();
    _offerTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final deadline = _offerDeadlineAt;
      if (deadline == null) return;
      final left = deadline.difference(DateTime.now().toUtc()).inSeconds;
      if (left <= 0) {
        _offerTimer?.cancel();
        final offer = _selectedOffer;
        if (offer != null) {
          // Se agoto el tiempo: la tarjeta se cierra y vuelve el mapa. NO es
          // "Aceptado por otro chofer": ese cartel solo existe si el backend
          // responde 409 al tocar "Aceptar".
          _cerrarOfertaExpirada(offer);
          _mostrarAviso('La oferta a ${_destino(offer)} expiró sin respuesta');
        } else if (mounted) {
          setState(() => _offerCountdown = 0);
        }
      } else if (mounted) {
        setState(() => _offerCountdown = left);
      }
    });
  }

  void _markOfferLost(TripOffer offer) {
    // Si el viaje es nuestro (aceptacion en vuelo o ya en curso) no esta
    // perdido; la carta de "otro chofer" sobre la propia carrera es el fallo
    // que este guardado evita.
    if (_aceptandoTripId == offer.tripId ||
        _activeTrip?.tripId == offer.tripId) {
      return;
    }
    _offerTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _selectedOffer = null;
      if (_lostOffer == null) {
        _lostOffer = offer;
        _lostCountdown = _lostCloseSecs;
      }
    });
    _lostTimer?.cancel();
    _lostTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      final left = _lostCountdown - 1;
      if (left <= 0) {
        t.cancel();
        setState(() {
          _lostOffer = null;
          _lostCountdown = 0;
        });
        _refreshRoutes();
      } else {
        setState(() => _lostCountdown = left);
      }
    });
  }

  void _dismissOffer() {
    _offerTimer?.cancel();
    _lostTimer?.cancel();
    setState(() {
      _selectedOffer = null;
      _lostOffer = null;
      _lostCountdown = 0;
    });
    _refreshRoutes();
  }

  // ---------------- VIAJE ----------------

  /// Restaura el viaje en curso tras un reinicio de la app.
  ///
  /// [_activeTrip] vive solo en memoria: se asignaba al aceptar la oferta y
  /// en el sondeo, de modo que si el proceso murió (reinicio del teléfono,
  /// cierre del sistema, actualización) el panel de "VIAJE EN CURSO"
  /// desaparecía aunque el viaje siguiera vivo en el backend, y el chofer no
  /// tenía manera de recuperarlo. Se consulta el historial del chofer y se
  /// recoge el viaje vivo más reciente; si existe, arranca el mismo circuito
  /// que al aceptar: sondeo, límite de cancelaciones y rutas.
  ///
  /// Cualquier fallo se traga en silencio: sin red no hay nada que
  /// restaurar y el resto de la pantalla sigue siendo usable; al próximo
  /// arranque se reintenta.
  Future<void> _restaurarViajeActivo() async {
    if (_panelDemo || _activeTrip != null) return;
    try {
      final historial = await widget.api.getTripsByDriver(widget.driverId);
      final vivos = historial
          .where((t) => estadosViajeVivos.contains(t.status))
          .toList();
      if (vivos.isEmpty) {
        await _limpiarMarcadorViaje();
        return;
      }
      // El historial puede venir sin orden garantizado: el vivo que importa
      // es el más reciente.
      vivos.sort(
        (a, b) => (b.requestedAt ?? '').compareTo(a.requestedAt ?? ''),
      );
      final rawViaje = await widget.api.getTripRaw(vivos.first.tripId);
      final viaje = TripOffer.fromJson(rawViaje);
      unawaited(OfflineTripStore.guardarViajeRaw(rawViaje));
      if (!mounted || _activeTrip != null) return;
      // Entre consultas el viaje pudo terminar: si ya no está vivo, no se
      // monta el panel de un viaje que el backend dio por cerrado.
      if (!estadosViajeVivos.contains(viaje.status)) {
        await _limpiarMarcadorViaje();
        return;
      }
      // Un 'accepted' que no avanzó en demasiado tiempo es un viaje huérfano
      // (el pasajero se fue, la app de cliente se quedó sin red...): se
      // libera solo, sin tocar las cancelaciones del chofer, y no se
      // restaura. Los estados ya encaminados (`driver_on_the_way`,
      // `driver_arrived`, `in_progress`) se restauran SIEMPRE: el chofer ya
      // confirmó y está en la carrera, que no debe expirar.
      if (viaje.status == 'accepted' && await _esViajeObsoleto(viaje)) {
        try {
          await widget.api.releaseTrip(viaje.tripId);
        } catch (_) {
          // Si el release falla (el viaje ya no existe y el backend responde
          // 400, o la red se cortó) igual se limpia el marcador: aquí no hay
          // nada accionable que restaurar. El chofer vuelve a quedar libre
          // para recibir ofertas.
        }
        await _limpiarMarcadorViaje();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Viaje anterior liberado por inactividad'),
            ),
          );
        }
        return;
      }
      setState(() {
        _activeTrip = viaje;
        _route = [];
        _rutaEsRecalculada = false;
        _rutaRecogidaEsRecalculada = false;
      });
      await _guardarMarcadorViaje(viaje);
      _startTripPoller();
      _cancelacion.cargar(driverId: widget.driverId);
      _refreshRoutes();
    } catch (_) {
      // Sin red: si hay snapshot local del viaje activo se restaura para que
      // el chofer pueda seguir viendolo y cerrarlo sin conexion.
      final raw = await OfflineTripStore.leerViajeRaw();
      if (raw == null || !mounted || _activeTrip != null) return;
      try {
        final viaje = TripOffer.fromJson(raw);
        if (!estadosViajeVivos.contains(viaje.status)) return;
        setState(() {
          _activeTrip = viaje;
          _route = [];
          _rutaEsRecalculada = false;
          _rutaRecogidaEsRecalculada = false;
          _faseEncuadre = null;
        });
        _recorridoTripId = viaje.tripId;
        _viajeKmRecorridos = await OfflineTripStore.leerKm(viaje.tripId);
        _ultimoFixRecorrido = null;
        _startTripPoller();
        _cancelacion.cargar(driverId: widget.driverId);
        _refreshRoutes();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                  'Sin conexion: viaje restaurado desde este telefono'),
            ),
          );
        }
      } catch (_) {}
    }
  }

  /// Guarda el par id + timestamp del viaje en curso.
  ///
  /// No es una copia del viaje (el backend es la fuente de verdad): solo se
  /// usa como regla de intendencia para medir la antigüedad de un 'accepted'
  /// cuando el viaje no trae `requested_at`.
  Future<void> _guardarMarcadorViaje(TripOffer viaje) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefViajeTrip, viaje.tripId);
    await prefs.setString(_prefViajeTs, widget.api.ahoraUtc.toIso8601String());
  }

  Future<void> _limpiarMarcadorViaje() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefViajeTrip);
    await prefs.remove(_prefViajeTs);
    await OfflineTripStore.limpiarViaje();
  }

  /// Dice si un viaje 'accepted' es obsoleto: lleva más de
  /// [_maxAcceptedAgeMinutes] sin avanzar.
  ///
  /// Se prefiere el `requested_at` del backend (reloj del servidor) a fiarse
  /// del reloj del móvil; si el viaje no lo trae, se usa el timestamp que se
  /// guardó al aceptar o restaurar el viaje.
  Future<bool> _esViajeObsoleto(TripOffer viaje) async {
    // `ahoraUtc` aplica el desfase del servidor: el reloj del movil puede ir
    // una hora adelantado y un viaje recien aceptado parecia de 60 minutos.
    final ahora = widget.api.ahoraUtc;
    DateTime? base = _parseTimestampUtc(viaje.requestedAt);
    if (base == null) {
      final ts = (await SharedPreferences.getInstance()).getString(
        _prefViajeTs,
      );
      base = ts == null ? null : DateTime.tryParse(ts);
    }
    if (base == null) return false;
    final antiguedad = ahora.difference(base);
    return antiguedad.inMinutes > _maxAcceptedAgeMinutes;
  }

  /// Convierte un timestamp del backend a UTC.
  ///
  /// `requested_at` sale de Postgres como TIMESTAMP en UTC; el JSON puede
  /// traerlo con sufijo de zona ("...Z" o "+00:00") o sin él. Sin sufijo, Dart
  /// lo interpretaría como hora LOCAL del móvil y la antigüedad se
  /// calcularía mal, así que se fuerza a UTC con el mismo reloj de pared.
  static DateTime? _parseTimestampUtc(String? s) {
    if (s == null) return null;
    final t = DateTime.tryParse(s);
    if (t == null) return null;
    if (s.endsWith('Z') || s.contains('+')) return t.toUtc();
    return DateTime.utc(
      t.year,
      t.month,
      t.day,
      t.hour,
      t.minute,
      t.second,
      t.millisecond,
      t.microsecond,
    );
  }

  /// Un chofer con el fondo en rojo no acepta viajes. El bloqueo de verdad está
  /// en el servidor (`POST /trips/{id}/accept`), porque un reloj desajustado o
  /// un `SharedPreferences` borrado no pueden permitir lo que el backend veta;
  /// esto es solo para avisar antes de que el chofer pierda el viaje.
  bool get _saldoNegativo => (_saldo ?? 0) < 0;

  double? _saldo;
  double? _ultimoSaldoConocido;
  DateTime? _silenciarAumentoSaldoHasta;

  /// Generacion del refresco escalonado del saldo. Cada llamada nueva invalida
  /// los reintentos pendientes de la anterior para no encadenar peticiones.
  int _refrescoSaldoGen = 0;

  /// Vuelca el estado de la sonda en el widget flotante de red.
  void _alCambiarRed() {
    _flotante.actualizarRed(_conectividad.estado);
    if (_conectividad.estado == EstadoRed.buena) {
      unawaited(_sincronizarCierresPendientes());
    }
  }

  Future<void> _refrescarSaldo() async {
    _flotante.marcarActualizandoSaldo(true);
    try {
      final fondo = await widget.api.getDriverFondo(widget.driverId);
      if (!mounted) return;
      final valor = (fondo['fondo'] as num?)?.toDouble();
      // El controlador guarda el monto y detecta la recarga para rellenar el
      // arco; el `_saldo` de la pantalla sigue mandando en el bloqueo de
      // aceptacion y en el menu lateral.
      _flotante.actualizarSaldo(valor);
      final previo = _ultimoSaldoConocido;
      if (valor != null) {
        final ahora = DateTime.now();
        final silenciado = _silenciarAumentoSaldoHasta != null &&
            ahora.isBefore(_silenciarAumentoSaldoHasta!);
        if (previo != null && valor > previo + 0.01 && !silenciado) {
          final delta = valor - previo;
          unawaited(_pushLocalNotif(
            id: 'wallet_in_${ahora.millisecondsSinceEpoch}',
            type: 'wallet_transfer',
            title: 'Billetera actualizada',
            body: 'Recibiste ${delta.toStringAsFixed(2)} CUP en tu billetera.',
          ));
        }
        _ultimoSaldoConocido = valor;
      }
      if (valor != _saldo) setState(() => _saldo = valor);
    } catch (_) {
      // Si el saldo no se puede leer no se bloquea al chofer: el servidor es
      // quien manda y ya dira algo si de verdad no puede trabajar.
    } finally {
      _flotante.marcarActualizandoSaldo(false);
    }
  }

  /// Refresca el saldo varias veces despues de cerrar un viaje.
  ///
  /// La comision puede aplicarse de forma asincrona: cuando
  /// `WALLET_LEGACY_MONGO_WRITES` esta apagado, el worker del outbox hace el
  /// `$inc` sobre el Fondo unos segundos despues de que `POST /complete`
  /// responde. Una sola lectura a los 2 s se quedaba con el saldo viejo y la
  /// barra superior no bajaba hasta que el chofer abria el menu de Fondo.
  ///
  /// Los reintentos no dependen de `_online` (la barra de saldo tambien se ve
  /// en pausado) y se cancelan entre si con [_refrescoSaldoGen], para que un
  /// viaje nuevo no deje una cola de peticiones del anterior.
  void _programarRefrescoSaldo() {
    final gen = ++_refrescoSaldoGen;
    for (final segundos in const [2, 6, 12, 20, 35]) {
      unawaited(Future<void>.delayed(Duration(seconds: segundos), () async {
        if (!mounted || gen != _refrescoSaldoGen) return;
        await _refrescarSaldo();
      }));
    }
  }

  Future<void> _acceptOffer(TripOffer offer) async {
    // Bloqueo inmediato: el segundo toque no llega a mandar otro POST. Se
    // activa antes de cualquier `await`, en el mismo frame del primer toque.
    if (_isAccepting) return;
    _offerTimer?.cancel();
    setState(() {
      _isAccepting = true;
      // La tarjeta se queda visible con el spinner en el boton; no se oculta
      // el panel entero, que daba la sensacion de que no habia pasado nada.
      _selectedOffer = offer;
      _error = null;
    });
    // Marca la toma en vuelo: hasta que la aceptacion termine, el sondeo no
    // debe interpretar la desaparicion del viaje como "otro chofer".
    _aceptandoTripId = offer.tripId;
    try {
      try {
        await widget.api.acceptTrip(offer.tripId, widget.driverId);
      } on ApiException catch (e) {
        // La UI puede decir "activo" y el servidor tener un estado viejo
        // 'offline' (por ejemplo, al alternar entre la app de Play y la de
        // prueba con la misma cuenta). Solo se reafirma 'available' cuando la
        // app local esta activa y no tiene viaje; si el servidor dice
        // 'busy'/'on_trip' no se toca ese estado.
        final servidorOffline =
            e.statusCode == 400 && e.message.toLowerCase().contains('offline');
        if (!servidorOffline || !_online || _activeTrip != null) rethrow;
        debugPrint('[ACEPTAR] servidor offline; reafirmando available');
        await widget.api.setDriverStatus(widget.driverId, 'available');
        await widget.api.acceptTrip(offer.tripId, widget.driverId);
      }
      await widget.api.setDriverStatus(widget.driverId, 'busy');
      final trip = await widget.api.getTrip(offer.tripId);
      if (!mounted) return;
      _ofertaCache.remove(offer.tripId);
      _aceptandoTripId = null;
      await _notif.resolveTrip(offer.tripId);
      if (!mounted) return;
      setState(() {
        _activeTrip = trip;
        _isAccepting = false;
        _selectedOffer = null;
        _loading = false;
        _route = [];
        // Viaje nuevo: cualquier ruta recalculada era del trayecto anterior.
        _rutaEsRecalculada = false;
        _rutaRecogidaEsRecalculada = false;
      });
      // Viaje nuevo: la ruta guardada es del trayecto anterior y no debe
      // reutilizarse (el destino nuevo puede estar a menos de 150 m del viejo).
      OsrmService.olvidarCache();
      // Al aceptar se guarda el marcador (id + ts) con el que medir después
      // la antigüedad de un 'accepted' al reabrir la app.
      await _guardarMarcadorViaje(trip);
      _startTripPoller();
      // El limite de cancelaciones se consulta al empezar un viaje: es
      // cuando empieza a contar, y asi el boton llega con el numero correcto
      // desde el primer segundo.
      _cancelacion.cargar(driverId: widget.driverId);
      // Asistente de ruta paso a paso: PRIMERA fase = ir por la RECOGIDA.
      unawaited(
        _asistente.iniciar(
          tripId: trip.tripId,
          fase: 'recogida',
          origen: _driverPos,
          destino: trip.pickup ?? trip.dropoff ?? _driverPos,
          tipoVehiculo: _tipoVehiculoActivo,
        ),
      );
      _refreshRoutes();
    } catch (e) {
      _aceptandoTripId = null;
      if (!mounted) return;
      // 409 = otro chofer gano la carrera: aqui SI corresponde la tarjeta
      // roja. 410 = la oferta vencio antes del toque: mensaje suave y cierre.
      final motivo = e is ApiException ? e.message.toLowerCase() : '';
      final esOtraToma =
          e is ApiException &&
          e.statusCode == 409 &&
          !motivo.contains('cancelada') &&
          !motivo.contains('completado');
      final expiro = e is ApiException && e.statusCode == 410;
      setState(() {
        _isAccepting = false;
        _selectedOffer = null;
        _loading = false;
      });
      if (esOtraToma) {
        _markOfferLost(offer);
      } else if (expiro) {
        _mostrarAviso('La oferta ha expirado. Espera una nueva solicitud.');
      } else {
        _showError(_mensajeAceptar(e));
      }
      await _tick();
    }
  }

  /// Mensaje legible de un fallo al aceptar, sin el "(HTTP nnn)" pegado.
  String _mensajeAceptar(Object e) {
    if (e is ApiException) {
      if (e.statusCode == 410) {
        return 'La oferta ha expirado. Espera una nueva solicitud.';
      }
      if (e.statusCode == 409 &&
          e.message.toLowerCase().contains('cancelada')) {
        return 'La solicitud fue cancelada por el pasajero.';
      }
      return e.message.replaceAll(RegExp(r'\s*\(HTTP \d+\)$'), '');
    }
    return '$e';
  }

  /// El chofer cerro el overlay nativo: equivale a rechazar la oferta.
  void _alRechazarDesdeOverlay(String tripId) {
    if (_isAccepting) return;
    final offer = _ofertaCache[tripId] ??
        ((_selectedOffer?.tripId == tripId) ? _selectedOffer : null);
    if (offer != null) {
      unawaited(_declineOffer(offer));
      return;
    }
    // Sin la oferta en memoria (p. ej. el overlay se mostro en segundo plano):
    // se marca como rechazada y se cierra el aviso en el acto.
    _declinedTripIds.add(tripId);
    _ofertaCache.remove(tripId);
    unawaited(_notif.resolveTrip(tripId));
    unawaited(widget.api.declineTrip(tripId, widget.driverId));
  }

  Future<void> _declineOffer(TripOffer offer) async {
    if (_isAccepting) return;
    _offerTimer?.cancel();
    // Se marca aqui y no solo en el servidor: el sondeo ocurre cada 4 s y sin
    // esto la tarjeta reapareceria antes de que el backend registre el rechazo.
    _declinedTripIds.add(offer.tripId);
    // Se quita de la cache y del panel en el acto: una oferta rechazada no
    // vuelve a salir ni produce avisos de "expiro" en el siguiente sondeo.
    _ofertaCache.remove(offer.tripId);
    setState(() {
      _loading = true;
      _selectedOffer = null;
      _lostOffer = null;
      _lostCountdown = 0;
    });
    await _notif.resolveTrip(offer.tripId);
    try {
      await widget.api.declineTrip(offer.tripId, widget.driverId);
      if (!mounted) return;
      setState(() => _loading = false);
      _refreshRoutes();
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showError('$e');
    }
    // Sondeo inmediato para mostrar la siguiente oferta sin esperar al ticker.
    await _tick();
  }

  Future<void> _advanceTrip() async {
    final trip = _activeTrip;
    if (trip == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      switch (trip.status) {
        case 'accepted':
          // Confirma el viaje y marca la ubicación real de recogida: desde
          // aquí se cuentan los kilómetros. El viaje queda en `driver_on_the_way`.
          await widget.api.setPickup(
            trip.tripId,
            _driverPos.latitude,
            _driverPos.longitude,
          );
          await widget.api.updateTripStatus(trip.tripId, 'driver_on_the_way');
        case 'driver_on_the_way':
          await widget.api.updateTripStatus(trip.tripId, 'driver_arrived');
        case 'driver_arrived':
          await widget.api.updateTripStatus(trip.tripId, 'in_progress');
        default:
          break;
      }
      final updated = await widget.api.getTrip(trip.tripId);
      if (!mounted) return;
      setState(() {
        _activeTrip = updated;
        _loading = false;
        if (updated.pickup != null) {
          // el chofer acaba de aceptar: encuadra el trayecto con el zoom de
          // esta fase en vez de un zoom fijo
          _encuadrarTrayecto(pickup: updated.pickup);
        }
      });
      _mantenerRelojes(updated);
      // Al pasar a 'in_progress' la ruta de recogida se borra al instante y
      // aparece la ruta hacia el destino. Y el ASISTENTE tambien: reset
      // completo de pasos + nueva ruta hacia el destino final (si no,
      // seguiria dando indicaciones de la ruta de recogida).
      if (updated.status == 'in_progress') {
        unawaited(
          _asistente.iniciar(
            tripId: updated.tripId,
            fase: 'destino',
            origen: _driverPos,
            destino: updated.dropoff ?? _driverPos,
            tipoVehiculo: _tipoVehiculoActivo,
          ),
        );
      }
      await _refreshRoutes();
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showError('$e');
    }
  }

  /// Aplica un cambio de estado hecho desde el panel del administrador.
  ///
  /// El backend publica `trip_status_updated` en el canal personal del chófer:
  ///  * `driver_on_the_way` / `driver_arrived` / `in_progress`: se relee el
  ///    viaje y se repinta el panel, con lo que el deslizable cambia solo.
  ///  * `completed`: se cierra el viaje y se abre el recibo con el desglose
  ///    que viaja en el propio evento (o se pide al backend si no vino).
  ///  * `cancelled` / `expired`: se suelta el viaje y se avisa al chófer.
  Future<void> _aplicarCambioDelPanel(Map<String, dynamic> datos) async {
    final tripId = (datos['trip_id'] ?? '').toString();
    final status = (datos['status'] ?? '').toString();
    if (tripId.isEmpty || status.isEmpty) return;

    if (status == 'completed') {
      final recibo = datos['recibo'];
      await _mostrarReciboDeViaje(
        tripId,
        recibo: recibo is Map ? Map<String, dynamic>.from(recibo) : null,
      );
      return;
    }

    if (status == 'cancelled' || status == 'expired') {
      if (_activeTrip?.tripId == tripId) {
        await _alPerderElViaje(
          status == 'cancelled'
              ? 'El operador canceló el viaje'
              : 'El viaje expiró',
        );
      }
      return;
    }

    if (!estadosViajeVivos.contains(status)) return;
    try {
      final actual = await widget.api.getTrip(tripId);
      if (!mounted) return;
      final mismoViaje = _activeTrip?.tripId == tripId;
      // Si el chófer no tenía montado el viaje (p. ej. reabrió la app a mitad
      // de carrera), el evento también se lo devuelve a la pantalla.
      if (!mismoViaje && _activeTrip != null) return;
      setState(() => _activeTrip = actual);
      _mantenerRelojes(actual);
      if (actual.status == 'in_progress') {
        unawaited(
          _asistente.iniciar(
            tripId: actual.tripId,
            fase: 'destino',
            origen: _driverPos,
            destino: actual.dropoff ?? _driverPos,
            tipoVehiculo: _tipoVehiculoActivo,
          ),
        );
      }
      await _refreshRoutes();
    } catch (_) {
      // Sin red queda el sondeo de 4 s, que hará el mismo cambio.
    }
  }

  /// Muestra el vale de una carrera que cerró el administrador.
  ///
  /// El recibo llega en el evento (`recibo`) con el mismo desglose que devuelve
  /// el cierre normal. Si el socket venía caído, se pide a
  /// `/trips/{id}/receipt` para que el chófer nunca se quede sin su vale.
  /// Unico punto de entrada al recibo del chofer.
  ///
  /// Lo llaman el cierre local, el evento WS `completed` y el sondeo del viaje.
  /// Los tres pueden llegar en el mismo segundo: la guardia `_recibosMostrados`
  /// evita que se abra el dialogo dos veces (que se leia como doble cobro).
  Future<void> _mostrarReciboDeViaje(
    String tripId, {
    Map<String, dynamic>? recibo,
    CompletedTrip? reciboListo,
  }) async {
    if (!_recibosMostrados.add(tripId)) return;

    if (_activeTrip?.tripId == tripId) {
      _declinedTripIds.add(tripId);
      _ofertaCache.remove(tripId);
      await _alPerderElViaje('', mostrarAviso: false);
    }

    CompletedTrip? done = reciboListo;
    if (done == null && recibo != null) {
      try {
        done = CompletedTrip.fromJson(recibo);
      } catch (_) {
        done = null;
      }
    }
    if (done == null) {
      try {
        done = await widget.api.getTripReceipt(tripId);
      } catch (_) {
        done = null;
      }
    }
    if (done == null || !mounted) return;

    await _showCompleted(done);
    await _tick();
    await _loadTodayEarnings();
    await _refrescarSaldo();
    // La comision puede llegar por el outbox despues de este cierre: se
    // reintenta para que la barra de saldo baje sola.
    _programarRefrescoSaldo();
  }

  /// El viaje ya no esta vivo: lo perdimos, lo cancelamos o lo completo otro.
  ///
  /// Es el unico sitio por el que se limpia un viaje en curso, y lo comparten
  /// los tres finales posibles:
  ///
  ///  * El chofer lo cancela desde el boton.
  ///  * El pasajero lo cancela y el backend avisa.
  ///  * El viaje se completa.
  ///
  /// Que sea uno solo importa: cada uno que se le olvide una pieza deja al
  /// chofer con el layout de viaje en curso y sin poder trabajar, que es el peor
  /// fallo que puede tener esto.
  ///
  /// [mostrarAviso] pinta un SnackBar con el motivo. Se puede pasar null para
  /// no molestar, como en la completacion normal.
  Future<void> _alPerderElViaje(
    String motivo, {
    bool mostrarAviso = true,
  }) async {
    if (_activeTrip == null) return;

    _aceptandoTripId = null;
    _tripPoller?.cancel();
    _tripPoller = null;
    _esperaTimer?.cancel();
    _esperaTimer = null;
    _viajeTimer?.cancel();
    _viajeTimer = null;
    _recalc.detener();
    // El asistente de ruta se apaga con el viaje: ni mensajes ni peticiones
    // fantasma al proxy de navegacion.
    _asistente.detener();
    // El modo navegacion se apaga: sin viaje no hay rumbo que seguir ni tilt
    // que mantener. `NavCamera.reset()` olvida la fase y el zoom cacheados; el
    // bearing y el tilt a cero los aplica el siguiente tic del widget, que ya
    // lee el objetivo en 0 al estar apagado el modo.
    _nav.finalizar();
    NavCamera.reset();

    if (!mounted) return;
    setState(() {
      _activeTrip = null;
      _loading = false;
      // La ruta se vacia para que el mapa no siga pintando el trayecto de un
      // viaje que ya no existe.
      _route = [];
      // La ruta recalculada era de este viaje: la siguiente vuelve a venir de OSRM.
      _rutaEsRecalculada = false;
      _rutaRecogidaEsRecalculada = false;
      _routeToPickup = [];
      _tripKm = null;
      _tripMin = null;
      _toPickupKm = null;
      _toPickupMin = null;
      // Nada del viaje anterior puede sobrevivir en la UI: ni la oferta
      // seleccionada, ni la tarjeta de oferta perdida, ni los encuadres.
      _selectedOffer = null;
      _lostOffer = null;
      _faseEncuadre = null;
      _trayectoEncuadre = null;
      _avisandoRecalculo = false;
    });
    _lostTimer?.cancel();
    _lostTimer = null;
    _offerTimer?.cancel();
    _offerTimer = null;
    _filtroGps.reiniciar();
    // Sin viaje en curso ya no hace falta el marcador de antigüedad.
    await _limpiarMarcadorViaje();
    // Si el viaje se monto desde una asignacion manual, el radar quedo
    // detenido. Al cerrarse el viaje vuelve a buscar ofertas.
    if (_online && _ticker == null) _startTicker();

    // El viaje termino (completed/cancelled/expired): recien ahora se puede
    // mostrar el aviso de actualizacion obligatoria si estaba pendiente.
    UpdateService.instance.viajeActivo = false;
    unawaited(_revisarActualizacion());

    // El chofer vuelve a estar disponible para recibir ofertas. Si esto fallara
    // no se interrumpe la limpieza: es peor quedar con un viaje fantasma que no
    // poder trabajar, y el siguiente `setDriverStatus` lo corrige.
    try {
      await widget.api.setDriverStatus(widget.driverId, 'available');
    } catch (_) {
      // Silencioso a proposito, ver arriba.
    }

    if (mostrarAviso && mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(motivo),
            duration: const Duration(seconds: 4),
            behavior: SnackBarBehavior.floating,
          ),
        );
    }
  }

  Future<void> _completeTrip() async {
    final trip = _activeTrip;
    if (trip == null) return;
    // Distancia realmente recorrida. Se captura ANTES de limpiar el viaje,
    // porque [_alPerderElViaje] vacia `_activeTrip` y reinicia el contador.
    final kmRecorridos = _viajeKmRecorridos;
    final idempotencyKey =
        '${trip.tripId}-${DateTime.now().millisecondsSinceEpoch}';
    final completado = widget.api.ahoraUtc;
    _silenciarAumentoSaldoHasta = DateTime.now().add(const Duration(minutes: 2));
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final done = await widget.api.completeTrip(
        trip.tripId,
        dropoffLat: _driverPos.latitude,
        dropoffLng: _driverPos.longitude,
        traveledKm: kmRecorridos > 0.01 ? kmRecorridos : null,
        completedAt: completado.toIso8601String(),
        idempotencyKey: idempotencyKey,
      );
      await widget.api.setDriverStatus(widget.driverId, 'available');
      await widget.api.setDriverLocation(
        widget.driverId,
        _driverPos.latitude,
        _driverPos.longitude,
      );

      // La limpieza pasa por [_alPerderElViaje], el mismo camino que usa la
      // cancelacion. Que sea uno solo evita que a uno se le olvide una pieza y el
      // chofer se quede con el layout de viaje en curso sin poder trabajar.
      await _alPerderElViaje('', mostrarAviso: false);
      // El viaje recien cerrado no puede volver a aparecer como oferta si el
      // backend tarda un tick en reflejar el 'completed'.
      _declinedTripIds.add(trip.tripId);
      _ofertaCache.remove(trip.tripId);
      await OfflineTripStore.limpiarKm(trip.tripId);
      if (!mounted) return;
      // Unico camino al recibo: [_mostrarReciboDeViaje] tiene la guardia
      // `_recibosMostrados`. Antes se abria aqui en directo y, al llegar casi
      // al mismo tiempo el evento WS y el sondeo, aparecia el recibo dos veces.
      final nHoy = await _incrementarViajesHoy();
      final shortId = trip.tripId.length > 6 ? trip.tripId.substring(trip.tripId.length - 6).toUpperCase() : trip.tripId.toUpperCase();
      unawaited(_pushLocalNotif(
        id: 'trip_completed_${trip.tripId}',
        type: 'trip_completed',
        title: 'Viaje completado #$shortId',
        body: 'Completaste el viaje #$shortId. Hoy llevas $nHoy viaje${nHoy == 1 ? '' : 's'}.',
        data: {'tripId': trip.tripId, 'shortId': shortId, 'countToday': nHoy},
        once: true,
      ));
      await _mostrarReciboDeViaje(trip.tripId, reciboListo: done);
      await _tick();
      await _refreshRoutes();
      // Esperar un momento para que la BD confirme el cambio
      await Future.delayed(const Duration(seconds: 2));
      await _loadTodayEarnings();
      await _refrescarSaldo();
      _programarRefrescoSaldo();
    } catch (e) {
      final sinRed = e is ApiException && e.statusCode == null;
      if (sinRed) {
        final cerrado = await _cerrarViajeSinConexion(
          trip: trip,
          kmRecorridos: kmRecorridos,
          completedAtUtc: completado,
          idempotencyKey: idempotencyKey,
        );
        if (cerrado) return;
      }
      if (!mounted) return;
      setState(() => _loading = false);
      _showError('$e');
    }
  }

  /// Cierra el viaje en el movil sin red: calcula el precio definitivo con el
  /// contrato congelado, lo guarda en cola y libera la pantalla al mapa.
  Future<bool> _cerrarViajeSinConexion({
    required TripOffer trip,
    required double kmRecorridos,
    required DateTime completedAtUtc,
    required String idempotencyKey,
  }) async {
    final raw = await OfflineTripStore.leerViajeRaw();
    final contrato = raw?['fare_contract'];
    final receipt = OfflineFareService.calcular(
      contrato: contrato is Map ? Map<String, dynamic>.from(contrato) : null,
      viaje: raw ?? {'trip_id': trip.tripId},
      traveledKm: kmRecorridos,
      completedAtUtc: completedAtUtc,
    );
    if (receipt == null) return false;
    final payload = <String, dynamic>{
      'idempotency_key': idempotencyKey,
      'trip_id': trip.tripId,
      'dropoff_lat': _driverPos.latitude,
      'dropoff_lng': _driverPos.longitude,
      'traveled_km': kmRecorridos,
      'tip': 0.0,
      'completed_at': completedAtUtc.toIso8601String(),
      'receipt': receipt,
    };
    await OfflineTripStore.encolarCierre(payload);
    await _alPerderElViaje('', mostrarAviso: false);
    _declinedTripIds.add(trip.tripId);
    _ofertaCache.remove(trip.tripId);
    await OfflineTripStore.limpiarKm(trip.tripId);
    if (!mounted) return true;
    setState(() => _loading = false);
    final nHoy = await _incrementarViajesHoy();
    final shortId = trip.tripId.length > 6
        ? trip.tripId.substring(trip.tripId.length - 6).toUpperCase()
        : trip.tripId.toUpperCase();
    unawaited(_pushLocalNotif(
      id: 'trip_completed_${trip.tripId}',
      type: 'trip_completed',
      title: 'Viaje completado #$shortId',
      body:
          'Completaste el viaje #$shortId sin conexion. Precio definitivo: '
          '${receipt['total_fare']} CUP. Se sincronizara al volver la red.',
      data: {'tripId': trip.tripId, 'shortId': shortId, 'countToday': nHoy},
      once: true,
    ));
    // El vale muestra el precio definitivo local; al dar OK se libera la
    // pantalla y queda el mapa libre para navegar.
    await _showCompleted(CompletedTrip.fromJson(receipt));
    unawaited(_sincronizarCierresPendientes());
    return true;
  }

  bool _sincronizandoCierres = false;
  Timer? _syncPendientesTimer;

  /// Envia los cierres guardados sin conexion. Idempotente: el backend
  /// devuelve el mismo recibo si un cierre ya se habia sincronizado.
  Future<void> _sincronizarCierresPendientes() async {
    if (_sincronizandoCierres) return;
    _sincronizandoCierres = true;
    try {
      final pendientes = await OfflineTripStore.leerCierres();
      if (pendientes.isEmpty) return;
      var sincronizoAlguno = false;
      for (final c in List<Map<String, dynamic>>.from(pendientes)) {
        final key = c['idempotency_key']?.toString() ?? '';
        final tripId = c['trip_id']?.toString() ?? '';
        if (key.isEmpty || tripId.isEmpty) {
          await OfflineTripStore.quitarCierre(key);
          continue;
        }
        try {
          await widget.api.completeTrip(
            tripId,
            dropoffLat: (c['dropoff_lat'] as num?)?.toDouble() ?? 0.0,
            dropoffLng: (c['dropoff_lng'] as num?)?.toDouble() ?? 0.0,
            tip: (c['tip'] as num?)?.toDouble() ?? 0.0,
            traveledKm: (c['traveled_km'] as num?)?.toDouble(),
            completedAt: c['completed_at']?.toString(),
            idempotencyKey: key,
          );
          await OfflineTripStore.quitarCierre(key);
          sincronizoAlguno = true;
        } catch (e) {
          if (e is ApiException && e.statusCode != null) {
            // Error definitivo del servidor: no reintentar en bucle.
            await OfflineTripStore.quitarCierre(key);
            if (mounted) {
              _showError('No se pudo sincronizar un viaje: $e');
            }
          } else {
            break; // sigue sin red; se reintenta luego
          }
        }
      }
      if (sincronizoAlguno) {
        try {
          await widget.api.setDriverStatus(widget.driverId, 'available');
        } catch (_) {}
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Viaje sincronizado con el servidor'),
            ),
          );
        }
        unawaited(_loadTodayEarnings());
        unawaited(_refrescarSaldo());
      }
    } finally {
      _sincronizandoCierres = false;
    }
  }

  void _startTripPoller() {
    _tripPoller?.cancel();
    _tripPoller = Timer.periodic(
      const Duration(seconds: 4),
      (_) => _pollActiveTrip(),
    );
  }

  // ---------------- COMUNICACI?N CON EL PASAJERO ----------------

  /// Texto predefinido del mensaje de WhatsApp al aceptar la carrera.
  String _mensajeAlPasajero(String? nombre) {
    final saludo = (nombre != null && nombre.isNotEmpty) ? ' $nombre' : '';
    return 'Hola$saludo, soy tu conductor. He aceptado tu viaje. '
        'Estoy en camino.';
  }

  Future<void> _enviarWhatsApp() async {
    final trip = _activeTrip;
    final numero = trip?.clientPhone;
    if (numero == null || numero.trim().isEmpty) {
      _showError('No hay un número de teléfono del pasajero para este viaje.');
      return;
    }
    try {
      await _whatsappService.enviarMensaje(
        numero: numero,
        mensaje: _mensajeAlPasajero(trip?.clientName),
      );
    } on WhatsAppException catch (e) {
      _showError(e.message);
    } catch (e) {
      _showError('$e');
    }
  }

  Future<void> _llamarPorWhatsApp() async {
    final trip = _activeTrip;
    final numero = trip?.clientPhone;
    if (numero == null || numero.trim().isEmpty) {
      _showError('No hay un número de teléfono del pasajero para este viaje.');
      return;
    }
    try {
      await _whatsappService.abrirChatParaLlamada(numero: numero);
    } on WhatsAppException catch (e) {
      _showError(e.message);
    } catch (e) {
      _showError('$e');
    }
  }

  Future<void> _pollActiveTrip() async {
    final trip = _activeTrip;
    if (trip == null) return;
    try {
      // Reporta la posición al backend (que la reenvía a Traccar) mientras el viaje está activo.
      await widget.api.setDriverLocation(
        widget.driverId,
        _driverPos.latitude,
        _driverPos.longitude,
      );

      // Antes de tocar la ruta se consulta el estado del viaje. El sondeo cada
      // 4 s es lo que hace que cuando el PASAJERO cancela desde su app, el
      // chofer se entere y se le quite el layout de viaje en curso, sin tener que
      // reiniciar la suya.
      final rawActual = await widget.api.getTripRaw(trip.tripId);
      final actual = TripOffer.fromJson(rawActual);
      unawaited(OfflineTripStore.guardarViajeRaw(rawActual));
      if (!mounted) return;
      _mantenerRelojes(actual);

      if (!estadosViajeVivos.contains(actual.status)) {
        // Si lo cerró el administrador (o se completó en otro dispositivo),
        // el chófer tiene que ver su recibo aunque el evento WS no llegara.
        if (actual.status == 'completed') {
          await _mostrarReciboDeViaje(actual.tripId);
          return;
        }
        final canceladoPorPasajero =
            actual.status == 'cancelled' &&
            (trip.clientId?.isNotEmpty ?? false);
        await _alPerderElViaje(
          actual.status == 'cancelled'
              ? 'El pasajero canceló el viaje'
              : 'El viaje ya no está activo',
        );
        if (canceladoPorPasajero) {
          unawaited(_ofrecerBloqueoPasajero(trip: trip));
        }
        return;
      }

      // `GET /trips/{id}/route` devuelve las posiciones RECORRIDAS por Traccar
      // (terminan en el coche), no la ruta planificada que necesita el
      // matching: usarla como `_route` hacia que el marcador se clavara en su
      // ultimo vertice hasta el siguiente refresco. La ruta la mantiene
      // `_refreshRoutes` (OSRM/recalculada); aqui solo se refresca.
      await _refreshRoutes();
    } catch (_) {
      // Silencioso: la ruta sigue disponible en el próximo tick.
    }
  }

  // ---------------- DIÁLOGOS ----------------

  /// El pasajero canceló un viaje YA aceptado: se permite bloquearlo para no
  /// volver a emparejarse con el. El motivo es opcional.
  Future<void> _ofrecerBloqueoPasajero({required TripOffer trip}) async {
    final pasajero = trip.clientName ?? 'el pasajero';
    final motivoCtrl = TextEditingController();
    final bloquear = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('¿Bloquear pasajero?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '"$pasajero" canceló el viaje cuando ya lo habías aceptado. '
              'Si lo bloqueas, no volverás a recibir sus solicitudes. '
              'Puedes desbloquearlo desde el menú.',
            ),
            const SizedBox(height: 10),
            TextField(
              controller: motivoCtrl,
              maxLines: 1,
              maxLength: 120,
              decoration: const InputDecoration(hintText: 'Motivo (opcional)'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Ahora no'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Bloquear'),
          ),
        ],
      ),
    );
    final motivo = motivoCtrl.text.trim().isNotEmpty
        ? motivoCtrl.text.trim()
        : 'Pasajero canceló el viaje ya aceptado';
    motivoCtrl.dispose();
    if (bloquear != true) return;
    try {
      await widget.api.bloquearPasajero(
        passengerId: trip.clientId!,
        tripId: trip.tripId,
        motivo: motivo,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('Pasajero bloqueado'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      _showError('$e');
    }
  }

  void _showError(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: Theme.of(context).colorScheme.error,
      ),
    );
  }

  Future<void> _showCompleted(CompletedTrip t) {
    final metodoExc = t.metodoPagoExcedente ?? t.paymentMethod;
    final excedente = t.montoExcedente > 0 ? t.montoExcedente : t.montoCobrado;
    final bono = t.bonoChoferCampana;
    final usoPromo = t.saldoPromocionalUsado > 0;

    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Viaje completado'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _row('Distancia', '${t.distanceKm} km'),
            _row('Duración', _fmtDuration(t.durationSecs)),
            _row('Pago', t.paymentMethod),
            _row('Base', '${t.baseFare.toStringAsFixed(2)} ${t.currency}'),
            _row(
              'Distancia',
              '${t.distanceFare.toStringAsFixed(2)} ${t.currency}',
            ),
            if (t.coeficienteAplicado != null &&
                t.coeficienteAplicado != 1.0 &&
                t.distanceFareSinCoeficiente != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: _row(
                  '  (x${t.coeficienteAplicado!.toStringAsFixed(2)}, sin coeficiente '
                      '${t.distanceFareSinCoeficiente!.toStringAsFixed(2)})',
                  '',
                ),
              ),
            _row('Tiempo', '${t.timeFare.toStringAsFixed(2)} ${t.currency}'),
            if (t.tip > 0)
              _row('Propina', '${t.tip.toStringAsFixed(2)} ${t.currency}'),
            if (t.descuentoCliente > 0)
              _row(
                'Descuento promoción',
                '-${t.descuentoCliente.toStringAsFixed(2)} ${t.currency}',
              ),
            if (t.descuentoReferido > 0)
              _row(
                'Descuento referido',
                '-${t.descuentoReferido.toStringAsFixed(2)} ${t.currency}',
              ),
            if (t.descuentoPrimerViaje > 0)
              _row(
                'Descuento 1er Viaje',
                '-${t.descuentoPrimerViaje.toStringAsFixed(2)} ${t.currency}',
              ),
            if (t.descuentoBonoCliente > 0)
              _row(
                'Descuento bonificación',
                '-${t.descuentoBonoCliente.toStringAsFixed(2)} ${t.currency}',
              ),
            if (t.recargoReintento > 0)
              _row(
                'Recargo reintento',
                '+${t.recargoReintento.toStringAsFixed(2)} ${t.currency}',
              ),
            if (t.recargoTransferencia > 0)
              _row(
                'Recargo transferencia',
                '+${t.recargoTransferencia.toStringAsFixed(2)} ${t.currency}',
              ),
            if ((t.esperaSegs ?? 0) > 0)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: _row(
                  'Esperó ${_fmtDuration(t.esperaSegs!)}'
                      '${(t.excedenteEsperaSegs ?? 0) > 0 ? ', ${_fmtDuration(t.excedenteEsperaSegs!)} facturables' : ', sin costo para el pasajero'}',
                  '',
                ),
              ),
            _row(
              'Comisión ${t.commissionLabel}',
              '-${t.commission.toStringAsFixed(2)} ${t.currency}',
            ),
            if (t.commissionDiscount)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Descuento aplicado: 3er viaje del día con comisión reducida.',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              ),
            const Divider(),
            _row(
              'Total del viaje',
              '${t.totalFare.toStringAsFixed(2)} ${t.currency}',
              bold: true,
            ),
            if (usoPromo && bono > 0)
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 2),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF3CD),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFFF59E0B)),
                  ),
                  child: Text(
                    '¡Bono de Campaña: +${bono.toStringAsFixed(2)} ${t.currency}!',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF92400E),
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 4),
            // Solo hay desglose si el viaje fue mixto (promo + resto). Con un
            // unico metodo, arriba ya se leyo "Pago: <metodo>" y no hace falta
            // repetir importes ni etiquetas que se puedan pegar.
            if (usoPromo) ...[
              _row(
                'Saldo Promocional aplicado',
                '${t.saldoPromocionalUsado.toStringAsFixed(2)} ${t.currency}',
                bold: true,
              ),
              if (excedente > 0)
                _row(
                  'A cobrar por $metodoExc',
                  '${excedente.toStringAsFixed(2)} ${t.currency}',
                  bold: true,
                ),
            ],
            if (t.appliedRule != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Tarifa horaria: ${t.appliedRule}',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  /// El access y el refresh ya no sirven: se apaga el servicio y se vuelve al
  /// Login. Los tokens los borra `ApiClient` antes de llamar aqui.
  void _sesionExpirada() {
    if (!mounted) return;
    if (_online) {
      unawaited(WakelockPlus.disable());
      unawaited(_bg.detener());
      _ws.detener();
    }
    Navigator.of(context).pushNamedAndRemoveUntil('/', (r) => false);
  }

  Future<void> _logout() async {
    // Salir deja de custodiar nada: sin wakelock (la pantalla puede apagarse)
    // y sin servicio en primer plano (la notificacion "Buscando viajes..."
    // no tiene derecho a vivir sin sesion).
    if (_online) {
      unawaited(WakelockPlus.disable());
      unawaited(_bg.detener());
      _ws.detener();
      // Salir en linea deja al chofer "available" en el backend para siempre:
      // gana ofertas sin estar conectado. Se marca offline, sin bloquear el
      // cierre si falla.
      widget.api.setDriverStatus(widget.driverId, 'offline').catchError((_) {});
    }
    await _limpiarMarcadorViaje();
    final prefs = await SharedPreferences.getInstance();
    await TokenStore.instance.limpiar();
    await prefs.remove('driver_id');
    widget.api.token = null;
    if (!mounted) return;
    Navigator.of(context).pushNamedAndRemoveUntil('/', (r) => false);
  }

  String _fmtDuration(int secs) {
    final m = (secs / 60).floor();
    final s = secs % 60;
    return '${m}m ${s}s';
  }

  Widget _row(String label, String value, {bool bold = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontWeight: FontWeight.w500),
          ),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: TextStyle(
              fontWeight: bold ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ),
      ],
    ),
  );

  /// Fila de desglose de pago con separacion fija entre etiqueta e importe.
  ///
  /// Antes eran dos `Text` en un `Row` con `spaceBetween`: en pantallas
  /// estrechas la etiqueta y el importe se tocaban y se leia "billetera360.27".
  /// La etiqueta va en `Expanded` (puede partirse en dos lineas) y el importe
  /// queda siempre separado y alineado a la derecha.
  Widget _filaPago(
    String etiqueta,
    String importe, {
    Color color = const Color(0xFF1F2937),
    bool bold = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              etiqueta,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: Color(0xFF1F2937),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            importe,
            textAlign: TextAlign.end,
            style: TextStyle(
              fontSize: 14,
              fontWeight: bold ? FontWeight.w800 : FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------- UI ----------------

  bool _wakelockActivo = false;

  /// Pantalla encendida mientras el chofer esta en linea O tiene un viaje
  /// activo; se apaga sola al quedar libre y desconectado.
  void _sincronizarWakelock() {
    final debe = _online || _activeTrip != null;
    if (debe == _wakelockActivo) return;
    _wakelockActivo = debe;
    unawaited(debe ? WakelockPlus.enable() : WakelockPlus.disable());
  }

  @override
  Widget build(BuildContext context) {
    _sincronizarWakelock();
    // Demanda dinamica (solo build de prueba): arranca/para el sondeo segun
    // haya viaje activo y como este el interruptor. Redundante = no-op.
    _sincronizarDemanda();
    // Fuente de verdad del viaje activo para el sistema OTA. Se refresca en
    // cada build porque `_activeTrip` cambia desde muchos sitios (aceptar
    // oferta, restaurar, completar, cancelar...).
    UpdateService.instance.viajeActivo = _activeTrip != null;
    // Con el chofer libre la camara la mueve esta pantalla (bearing por
    // movimiento GPS + Kalman). Con viaje manda `NavigationModeService` y este
    // widget recupera su `moveCamera` de siempre.
    final libre = _activeTrip == null;
    // Modo navegacion del FAB (solo build de prueba): false = camara libre
    // de verdad, congelada donde la dejo el chofer.
    final seguimiento = !ApiConfig.choferPrueba || _navegacionActiva;
    // El widget de saldo solo se ve con el chofer disponible. Se sincroniza en
    // cada build porque `_activeTrip` cambia desde muchos sitios.
    _flotante.sincronizarEnViaje(!libre);
    // La camara libre solo corre si ademas no hay oferta en pantalla ni pin
    // movido a mano: en esos casos el mapa lo encuadra `_encuadrarTrayecto`.
    final libreActiva = libre && _selectedOffer == null && !_manualPos;
    // Sin viaje el back sale como siempre. Con viaje vivo se intercepta y se
    // cancela por el camino normal; si se dejara pasar, la app se cerraba y el
    // viaje quedaba colgado en el backend.
    final viajeVivo = !libre && estadosViajeVivos.contains(_activeTrip!.status);
    return PopScope(
      canPop: !viajeVivo,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_salirDelViajeChofer());
      },
      child: Scaffold(
        key: _scaffoldKey,
        drawer: _buildDrawer(),
        // Casi transparente: el vidrio del menu ya difumina el mapa, el resto
        // de la pantalla debe seguir viendose como en el diseno de referencia.
        drawerScrimColor: Colors.transparent,
        body: Stack(
          children: [
            // El mapa ocupa todo el hueco del Stack. La inclinacion y la rotacion las
            // pone `NavigationMapView` con el `tilt` y el `bearing` nativos de
            // MapLibre: no hay `Transform` ni `Matrix4` por en medio, asi que el
            // layout es el natural y la UI no se inclina.
            //
            // Toda la UI flotante de este Stack (menu, GPS, banners, panel
            // inferior) queda como hermana FUERA del mapa.
            Positioned.fill(
              child: ValueListenableBuilder<int>(
                valueListenable: _mapTick,
                builder: (context, _, child) => NavigationMapView(
                  // Sin viaje: pitch fijo 45, bearing por cascada (IMU a ~50
                  // Hz) y zoom dinamico. El widget aplica estos valores con
                  // `moveCamera` en cada repintado; la pantalla solo los suaviza.
                  //
                  // Con el modo navegacion OFF (build de prueba) se pasan los
                  // valores CONGELADOS: como no cambian, `NavigationMapView`
                  // no vuelve a aplicar `moveCamera` y los gestos del mapa
                  // quedan libres.
                  tilt: !seguimiento
                      ? _tiltNavegacionOff
                      : (libre ? CamaraLibre.pitch : _nav.tiltActual),
                  bearing: !seguimiento
                      ? _bearingNavegacionOff
                      : (libre
                          ? (_bearingLibre ?? 0.0)
                          : (_nav.rotacionActual ?? 0.0)),
                  center: !seguimiento
                      ? (_centroNavegacionOff ?? _driverPos)
                      : (libre
                          ? _centroLibre
                          : (_nav.centroActual ?? _driverPos)),
                  zoom: !seguimiento
                      ? _zoomNavegacionOff
                      : (libre
                          ? _zoomLibre
                          : (_nav.zoomActual ?? ApiConfig.defaultZoom)),
                  // Una sola posición dibujada para todos los casos: la del
                  // servicio, ya encajada sobre la calle/ruta y suavizada por
                  // frame. Antes con viaje se pintaba el objetivo sin suavizar y
                  // sin viaje el punto del último anclaje, que se congelaba y
                  // saltaba cada vez que llegaba una respuesta de Supabase.
                  // Lo que se publica al backend y al pasajero sigue siendo la
                  // posición REAL filtrada, no esta.
                  posicionVehiculo:
                      _nav.tieneFix ? _nav.posicionVisual : _driverPos,
                  rumboVehiculo: libreActiva
                      ? (_bearingLibre ?? _rumboParaFlecha())
                      : _rumboParaFlecha(),
                  camaraLibre: libre,
                  ruta: _rutaVisible,
                  rayoRecogida: _rayoRecogida,
                  rayoDestino: _rayoDestino,
                  // Demanda dinamica (solo build de prueba): la capa solo se
                  // pinta con el interruptor en ON y sin viaje activo.
                  zonasDemanda:
                      _capaDemandaVisible ? _demanda.zonas : const <ZonaDemanda>[],
                  capaDemandaVisible: _capaDemandaVisible,
                  onControlador: (c) => _controlador = c,
                ),
              ),
            ),
            // El asistente de ruta paso a paso (Fase 3): arriba y centrado,
            // con SafeArea. Aparece solo con viaje activo y pasos vigentes.
            if (_asistente.activo)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: ListenableBuilder(
                  listenable: _asistente,
                  builder: (context, _) =>
                      AsistenteRutaWidget(estado: _asistente.estado()),
                ),
              ),
            if (_error != null)
              Positioned(
                top: 64,
                left: 8,
                right: 8,
                child: Material(
                  color: Theme.of(context).colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                  child: InkWell(
                    onTap: () => setState(() => _error = null),
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Row(
                        children: [
                          const Icon(Icons.error_outline, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _error!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            // Con viaje activo NO se toca nada: se conservan el GPS, el aviso
            // de red y los paneles de recogida/navegacion tal como estaban.
            if (_activeTrip != null)
              Positioned(
                top: MediaQuery.of(context).padding.top + 24,
                right: 8,
                child: _circularButton(
                  _gpsState != LocationPermissionState.granted || _nav.gpsDebil
                      ? Icons.gps_off
                      : Icons.gps_fixed,
                  tooltip: _gpsState != LocationPermissionState.granted
                      ? 'Activar GPS'
                      : _nav.gpsDebil
                          ? 'GPS débil: posición estimada'
                          : 'Recentrar en mi posición',
                  iconColor: _gpsState == LocationPermissionState.granted &&
                          _nav.gpsDebil
                      ? Colors.orange
                      : null,
                  onTap: _gpsState == LocationPermissionState.granted
                      ? _followGpsAgain
                      : _enableGps,
                ),
              ),
            if (_activeTrip != null)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: EstadoFlotanteOverlay(
                  controller: _flotante,
                  onRefrescarSaldo: _refrescarSaldo,
                  onReintentarRed: _conectividad.reintentar,
                ),
              ),
            if (_activeTrip != null) _buildPanelInferior(),

            // Sin viaje entran los tres layouts nuevos. La barra superior
            // comparte las mismas acciones de siempre: menu, saldo y campana.
            if (_activeTrip == null && _lostOffer == null)
              Positioned(
                top: MediaQuery.of(context).padding.top + 8,
                left: 16,
                right: 16,
                child: TopBar(
                  saldo: _saldo,
                  onMenu: () => _scaffoldKey.currentState?.openDrawer(),
                  onNotifications: () => unawaited(_showNotifications()),
                  onSaldoTap: () => unawaited(_refrescarSaldo()),
                  unreadNotifications: _unreadNotifs,
                ),
              ),
            // Interruptor de la capa de demanda: DEBAJO de la barra de
            // notificaciones (TopBar), alineado a la izquierda para no pisar
            // el boton flotante de GPS (top + 24, right 8). Solo build de
            // prueba y sin viaje activo.
            if (_mostrarInterruptorDemanda)
              Positioned(
                top: MediaQuery.of(context).padding.top + 72,
                left: 16,
                child: _interruptorDemanda(),
              ),
            // FAB de modo navegacion (solo build de prueba): esquina inferior
            // derecha, por encima del resto de controles, sin pisar el
            // interruptor de demanda. Independiente de la capa: el zoom de la
            // navegacion no oculta ni muestra la capa.
            if (_mostrarInterruptorDemanda)
              Positioned(
                right: 16,
                bottom: 264,
                child: _fabModoNavegacion(),
              ),
            if (_activeTrip == null &&
                _lostOffer == null &&
                _selectedOffer == null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _online
                    ? ActiveOverlay(
                        gananciasHoy: _todayEarnings,
                        onDesactivar: _toggleOnline,
                        onUbicacion: _gpsState == LocationPermissionState.granted
                            ? _followGpsAgain
                            : _enableGps,
                        cargando: _busy || _loading,
                      )
                    : BottomSheetPaused(
                        tipoVehiculo: _vehicleTypeLabel(
                          _tipoVehiculoActivo ?? widget.profile.vehicleType,
                        ),
                        modeloVehiculo:
                            _nombreVehiculoActivo ?? widget.profile.vehicleModel,
                        gananciasHoy: _todayEarnings,
                        onActivar: _toggleOnline,
                        cargando: _busy || _loading,
                      ),
              ),
            // En pausado el GPS sigue a mano, encima de la hoja.
            if (_activeTrip == null &&
                _lostOffer == null &&
                _selectedOffer == null &&
                !_online)
              Positioned(
                right: 16,
                bottom: 200,
                child: LocationFab(
                  onTap: _gpsState == LocationPermissionState.granted
                      ? _followGpsAgain
                      : _enableGps,
                ),
              ),
            if (_activeTrip == null &&
                _lostOffer == null &&
                _selectedOffer != null)
              TripRequestOverlay(
                onMenu: () => _scaffoldKey.currentState?.openDrawer(),
                tipoVehiculo: _vehicleTypeLabel(
                  _selectedOffer!.vehicleType,
                ),
                metodoPago: _selectedOffer!.paymentMethod.trim().isEmpty
                    ? 'Efectivo'
                    : _selectedOffer!.paymentMethod,
                precio: _selectedOffer!.precioEstimado,
                distanciaKm: _tripKm ?? _selectedOffer!.distanceKm,
                pasajeros: _selectedOffer!.numPasajes,
                tiempoMin: _tripMin,
                recogidaKm:
                    _toPickupKm ?? _selectedOffer!.distanciaChoferKm,
                direccionRecogida:
                    _selectedOffer!.requestAddress?.trim() ?? '',
                direccionDestino: _destino(_selectedOffer!),
                countdown: _offerCountdown,
                countdownTotal:
                    _selectedOffer!.offerExpiresInSecs ?? _offerLimitSecs,
                aceptando: _isAccepting || _busy,
                ocupado: _loading,
                saldoNegativo: _saldoNegativo,
                onAceptar: () => _acceptOffer(_selectedOffer!),
                onRechazar: () => _declineOffer(_selectedOffer!),
                promocion: _selectedOffer!.tieneCampana
                    ? _buildCampanaOferta(_selectedOffer!)
                    : null,
              ),
            // El desenlace «otro chofer la tomó» mantiene su tarjeta actual.
            if (_activeTrip == null && _lostOffer != null)
              _buildOfferOverlay(),
            // Aviso de red: el saldo ya vive en la barra superior.
            if (_activeTrip == null)
              Positioned(
                top: 0,
                bottom: 0,
                left: 10,
                child: ListenableBuilder(
                  listenable: _flotante,
                  builder: (context, _) {
                    if (!_flotante.redVisible) return const SizedBox.shrink();
                    return Align(
                      alignment: Alignment.centerLeft,
                      child: WidgetRed(
                        estado: _flotante.red,
                        onReintentar: _conectividad.reintentar,
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Interruptor de la capa de calor de demanda (solo build de prueba).
  ///
  /// Pildora compacta alineada a la izquierda, DEBAJO del TopBar. Muestra
  /// tambien el estado del sondeo: si el backend no responde, la capa no se
  /// pinta y la pildora lo dice, para que el chofer no crea que la demanda
  /// es 0 en todas partes.
  Widget _interruptorDemanda() {
    final hayDatos = _demanda.zonas.isNotEmpty;
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(24),
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.22),
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: () => unawaited(_alternarCapaDemanda(!_capaDemandaOn)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Switch(
                value: _capaDemandaOn,
                onChanged: (v) => unawaited(_alternarCapaDemanda(v)),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                activeThumbColor: AppColors.acento,
              ),
              const SizedBox(width: 6),
              Text(
                _capaDemandaOn && _demanda.zonas.isEmpty
                    ? 'Demanda sin datos'
                    : 'Demanda por zona',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: AppColors.tinta.withValues(
                      alpha: hayDatos || _capaDemandaOn ? 1.0 : 0.85),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// FAB de modo navegacion (solo build de prueba).
  ///
  /// ON (por defecto): la camara sigue al chofer con zoom 19 y el zoom out
  /// manual se reajusta al volver la camara. OFF: el mapa deja de seguir y
  /// el chofer puede alejar y arrastrar a su aire. Al reactivar, la camara
  /// vuelve suavemente al chofer y al zoom 19.
  Widget _fabModoNavegacion() {
    return Material(
      color: _navegacionActiva ? AppColors.acento : Colors.white,
      shape: const CircleBorder(),
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.22),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => unawaited(_alternarNavegacion()),
        child: Tooltip(
          message: _navegacionActiva
              ? 'Navegacion activa: toca para liberar el mapa'
              : 'Mapa libre: toca para seguir mi ruta',
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(
              _navegacionActiva
                  ? Icons.navigation_rounded
                  : Icons.navigation_outlined,
              color: _navegacionActiva ? AppColors.tinta : AppColors.secundario,
              size: 22,
            ),
          ),
        ),
      ),
    );
  }

  /// Etiqueta del multiplicador de demanda CONGELADO (solo build de prueba).
  ///
  /// Va en la tarjeta de la oferta entrante y en el detalle del viaje
  /// activo, aunque la capa de calor este oculta durante el viaje: el chofer
  /// siempre ve el multiplicador con el que se pidio el viaje.
  Widget _chipSurge(TripOffer viaje) {
    final mult = viaje.surgeMultiplier;
    if (!ApiConfig.choferPrueba || mult == null) return const SizedBox.shrink();
    final zona = _demanda.nombreDe(viaje.surgeZoneId);
    final texto = zona.isEmpty
        ? 'Demanda ×${mult.toStringAsFixed(2)}'
        : 'Demanda ×${mult.toStringAsFixed(2)} · $zona';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.red.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.red.withValues(alpha: 0.35)),
      ),
      child: Text(
        texto,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: Colors.red.shade700,
        ),
      ),
    );
  }

  Widget _circularButton(
    IconData icon, {
    required VoidCallback onTap,
    String? tooltip,
    Color? iconColor,
  }) {
    return Material(
      color: Colors.white,
      shape: const CircleBorder(),
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.22),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Tooltip(
          message: tooltip ?? '',
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, color: iconColor ?? AppColors.tinta, size: 22),
          ),
        ),
      ),
    );
  }

  Future<int> _incrementarViajesHoy() async {
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now();
    final key =
        'driver_trips_done_${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final n = (prefs.getInt(key) ?? 0) + 1;
    await prefs.setInt(key, n);
    return n;
  }

  Future<void> _refreshUnreadNotifs() async {
    final n = await _notifStore.unreadCount();
    if (!mounted) return;
    setState(() => _unreadNotifs = n);
  }

  Future<void> _pushLocalNotif({
    required String id,
    required String type,
    required String title,
    required String body,
    Map<String, dynamic> data = const <String, dynamic>{},
    bool once = false,
  }) async {
    final item = AppNotificationItem(
      id: id,
      type: type,
      title: title,
      body: body,
      createdAt: DateTime.now(),
      read: false,
      data: data,
    );
    bool added = true;
    if (once) {
      added = await _notifStore.addOnce(item);
    } else {
      await _notifStore.add(item);
    }
    if (added) {
      await _refreshUnreadNotifs();
    }
  }

  Future<void> _showNotifications() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const NotificationsScreen(),
      ),
    );
    await _refreshUnreadNotifs();
  }

  Widget _buildOfferOverlay() {
    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _lostOffer != null ? _dismissOffer : () {},
              child: ColoredBox(color: Colors.black.withValues(alpha: 0.35)),
            ),
          ),
          Center(
            // La tarjeta nunca ocupa mas del 92 % de la pantalla: el cuerpo se
            // desplaza y los botones quedan siempre al pie.
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 400,
                maxHeight: MediaQuery.of(context).size.height * 0.92,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Material(
                  color: const Color(0xFFFFFFFF),
                  borderRadius: BorderRadius.circular(22),
                  elevation: 14,
                  shadowColor: Colors.black38,
                  clipBehavior: Clip.antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
                    child: _lostOffer != null
                        ? _buildLostOfferCard(_lostOffer!)
                        : _buildOfferCard(_selectedOffer!),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOfferCard(TripOffer o) {
    const text = Color(0xFF1F2937);
    const muted = Color(0xFF6B7280);
    const cardBg = Color(0xFFF3F4F6);
    final km = _tripKm ?? o.distanceKm;
    final min = _tripMin;
    final toPickupKm = _toPickupKm ?? o.distanciaChoferKm;
    final toPickupTxt = toPickupKm != null
        ? '${toPickupKm.toStringAsFixed(1)} km'
              '${_toPickupMin != null ? ' · ${_toPickupMin!.ceil()} min' : ''}'
        : '-';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // El cuerpo es lo unico que se desplaza: titular, campana, metricas y
        // ruta. Los botones de Aceptar/Rechazar quedan fijos al pie, de modo
        // que el desglose de la campana no los puede empujar fuera de la
        // pantalla en un telefono pequeno.
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Solicitud de viaje',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: text,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.ambar.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.timer_outlined,
                          size: 14,
                          color: AppColors.ambar,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Acepta en: $_offerCountdown s',
                          style: const TextStyle(
                            color: AppColors.ambar,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                // Multiplicador de demanda congelado (solo build de prueba).
                if (ApiConfig.choferPrueba && o.surgeMultiplier != null)
                  Center(child: _chipSurge(o)),
                if (ApiConfig.choferPrueba && o.surgeMultiplier != null)
                  const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: cardBg,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _vehicleTypeLabel(o.vehicleType).toUpperCase(),
                            style: const TextStyle(
                              color: text,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 4),
                          _chipPago(o.paymentMethod),
                        ],
                      ),
                      const Spacer(),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          const Text(
                            'PRECIO ESTIMADO',
                            style: TextStyle(color: muted, fontSize: 10),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${o.precioEstimado?.toStringAsFixed(0) ?? '-'} CUP',
                            style: const TextStyle(
                              color: text,
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (o.tieneCampana) ...[
                  _buildCampanaOferta(o),
                  const SizedBox(height: 12),
                ],
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _metricCard(
                      'Distancia',
                      km != null ? '${km.toStringAsFixed(1)} km' : '-',
                    ),
                    _metricCard(
                      'Tiempo',
                      min != null ? '${min.toStringAsFixed(1)} min' : '-',
                    ),
                    _metricCard('Pasajeros', '${o.numPasajes}'),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Al cliente',
                      style: TextStyle(
                        color: text,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      toPickupTxt,
                      style: const TextStyle(color: muted, fontSize: 13),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _buildRouteCard(o),
              ],
            ),
          ),
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _isAccepting ? null : () => _declineOffer(o),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  backgroundColor: const Color(0xFFF3F4F6),
                  foregroundColor: const Color(0xFF1F2937),
                  side: const BorderSide(color: Color(0xFFF3F4F6)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                icon: const Icon(Icons.close),
                label: const Text('Rechazar'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.icon(
                // Deshabilitado desde el primer toque hasta que el backend
                // responde: aqui vive el bloqueo real contra el doble POST.
                onPressed: (_busy || _isAccepting || _saldoNegativo)
                    ? null
                    : () => _acceptOffer(o),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  backgroundColor: const Color(0xFF111827),
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: const Color(0xFF9CA3AF),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                icon: _isAccepting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.check),
                label: Text(_isAccepting ? 'Aceptando...' : 'Aceptar'),
              ),
            ),
          ],
        ),
        if (_saldoNegativo)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFFEE2E2),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFFCA5A5)),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.account_balance_wallet_outlined,
                  color: Color(0xFF991B1B),
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Tienes el saldo en rojo. Recarga tu fondo en "Fondo y '
                    'transferencias" antes de aceptar viajes.',
                    style: const TextStyle(
                      color: Color(0xFF991B1B),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// Desglose de pago en la tarjeta del viaje activo.
  ///
  /// Regla de presentacion:
  ///  * Un solo metodo (sin promo): solo `Pago: <metodo>`, sin desgloses.
  ///  * Mixto (promo + resto): promo aplicada y `A cobrar por <metodo>`.
  /// El backend ya manda `saldo_promocional_usado` y `monto_excedente`
  /// calculados con el metodo real, asi que aqui no se recalcula nada.
  /// El `precio_provisional` tambien lo calcula el servidor en cada sondeo;
  /// aqui solo se pinta para que se vea que el tiempo va cambiando el precio.
  Widget _buildDesglosePagoActivo(TripOffer trip) {
    const muted = Color(0xFF6B7280);
    const text = Color(0xFF1F2937);
    const verde = Color(0xFF047857);
    final filas = <Widget>[];
    final promo = trip.saldoPromocionalUsado;
    final excedente = trip.montoExcedente;

    // El precio va DENTRO del unico bloque de pago. Antes habia otro bloque
    // "Precio estimado" justo debajo y el chofer veia dos paneles de
    // facturacion para el mismo viaje (y lo leia como doble cobro).
    filas.add(
      _filaPago(
        'Precio estimado al pedir',
        '${trip.precioEstimado?.toStringAsFixed(2) ?? '---'} CUP',
        color: text,
        bold: true,
      ),
    );

    if (trip.precioProvisional != null) {
      filas.add(
        _filaPago(
          'Con tiempo transcurrido',
          '${trip.precioProvisional!.toStringAsFixed(2)} CUP',
          color: verde,
          bold: true,
        ),
      );
    }

    if (promo > 0) {
      filas.add(
        _filaPago(
          'Saldo Promocional aplicado',
          '${promo.toStringAsFixed(2)} CUP',
          color: verde,
        ),
      );
      if (excedente > 0) {
        final metodo = trip.metodoPagoExcedente ?? trip.paymentMethod;
        filas.add(
          _filaPago(
            'A cobrar por $metodo',
            '${excedente.toStringAsFixed(2)} CUP',
            color: text,
            bold: true,
          ),
        );
      }
    }

    if (promo <= 0) {
      // Un unico metodo: el chofer solo necesita saber como le pagan.
      filas.add(
        Row(
          children: [
            const Icon(Icons.payments_outlined, size: 14, color: muted),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Pago: ${trip.paymentMethod}',
                style: const TextStyle(
                  fontSize: 12,
                  color: text,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFEFF6FF),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFBFDBFE)),
      ),
      child: Column(children: filas),
    );
  }

  /// Desglose de la campana promocional en la oferta del chófer.
  ///
  /// Le dice cuanto cobra en mano (o por transferencia / de la billetera del
  /// cliente), cuanto se le abona en su Fondo por la bolsa promocional y el
  /// bono extra que recibe al cerrar el viaje.
  Widget _buildCampanaOferta(TripOffer o) {
    const text = Color(0xFF1F2937);
    const muted = Color(0xFF6B7280);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFFEFF6FF),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFBFDBFE)),
      ),
      child: Column(
        children: [
          // La promo y el resto van separados, con el metodo real del viaje.
          // Si la bolsa cubre todo, no hay fila de cobro. Nunca se pegan
          // etiqueta e importe: `_filaPago` mete 12 px fijos entre ambos.
          if (o.saldoPromocionalUsado > 0)
            _filaPago(
              'Saldo Promocional aplicado',
              '${o.saldoPromocionalUsado.toStringAsFixed(2)} CUP',
              color: const Color(0xFF047857),
            ),
          if (o.montoRestante > 0)
            _filaPago(
              'A cobrar por ${o.metodoPagoExcedente ?? o.paymentMethod}',
              '${o.montoRestante.toStringAsFixed(2)} CUP',
              color: text,
              bold: true,
            ),
          if (o.bonoChoferCampana > 0) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF3CD),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFF59E0B)),
              ),
              child: Text(
                '¡Bono de Campaña: '
                '+${o.bonoChoferCampana.toStringAsFixed(2)} CUP!',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Color(0xFF92400E),
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              const Icon(Icons.info_outline, size: 13, color: muted),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  'El saldo promocional y el bono se abonan a tu Fondo al '
                  'completar el viaje.',
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metricCard(String label, String value) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: const Color(0xFFF3F4F6),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          children: [
            Text(
              value,
              style: const TextStyle(
                color: Color(0xFF1F2937),
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: const TextStyle(color: Color(0xFF6B7280), fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRouteCard(TripOffer o) {
    const muted = Color(0xFF6B7280);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFF3F4F6),
        borderRadius: BorderRadius.circular(16),
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 24,
              child: Column(
                children: [
                  const Icon(Icons.person, size: 18, color: AppColors.ambar),
                  Expanded(
                    child: Container(width: 2, color: const Color(0xFFD1D5DB)),
                  ),
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CheckeredFlag(
                      color: Colors.black,
                      checks: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (o.pickup != null) ...[
                    const Text(
                      'Recogida',
                      style: TextStyle(color: muted, fontSize: 11),
                    ),
                    const SizedBox(height: 2),
                    _addressLine(o, pickup: true),
                  ],
                  const SizedBox(height: 12),
                  if (o.dropoff != null) ...[
                    const Text(
                      'Destino',
                      style: TextStyle(color: muted, fontSize: 11),
                    ),
                    const SizedBox(height: 2),
                    _addressLine(o, pickup: false),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Línea con la dirección en calles del punto.
  ///
  /// Nunca se muestran coordenadas crudas: si no hay dirección se dice que la
  /// ubicación se eligió en el mapa.
  Widget _addressLine(TripOffer o, {required bool pickup}) {
    const text = Color(0xFF1F2937);
    final p = pickup ? o.pickup : o.dropoff;
    if (p == null) return const SizedBox.shrink();
    final addr = _addressOf(o, pickup: pickup);
    return ScrollableAddress(
      addr ?? 'Ubicación seleccionada en el mapa',
      style: const TextStyle(color: text, fontSize: 13),
    );
  }

  String _addrKey(LatLng p) =>
      '${p.latitude.toStringAsFixed(5)},${p.longitude.toStringAsFixed(5)}';

  /// Dirección legible (nombres de calle) de la recogida o del destino.
  ///
  /// Prioriza la dirección que envió el pasajero al crear el viaje; si el
  /// viaje se creó con un pin en el mapa (sin dirección), geocodifica en
  /// segundo plano y actualiza la pantalla cuando responde.
  String? _addressOf(TripOffer o, {required bool pickup}) {
    final provided = pickup ? o.requestAddress : o.dropoffAddress;
    if (provided != null && provided.trim().isNotEmpty) {
      return provided.trim();
    }
    final p = pickup ? o.pickup : o.dropoff;
    if (p == null) return null;
    final key = _addrKey(p);
    final cached = _addrCache[key];
    if (cached != null) return cached.isEmpty ? null : cached;
    unawaited(_loadAddress(p));
    return null;
  }

  Future<void> _loadAddress(LatLng p) async {
    final key = _addrKey(p);
    if (_addrCache.containsKey(key)) return;
    final dir = await AddressService.de(p);
    if (!mounted) return;
    setState(() => _addrCache[key] = dir.texto);
  }

  Widget _buildLostOfferCard(TripOffer o) {
    const text = Color(0xFF1F2937);
    const muted = Color(0xFF6B7280);
    const alert = Color(0xFFDC2626);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: const Color(0xFFFEE2E2),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              const Icon(Icons.error_outline, color: alert, size: 24),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Aceptado por otro chofer',
                      style: TextStyle(
                        color: alert,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Se borrará en: $_lostCountdown s',
                      style: const TextStyle(color: muted, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _vehicleTypeLabel(o.vehicleType).toUpperCase(),
                  style: const TextStyle(
                    color: text,
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${o.numPasajes} pasajero(s) · ${o.paymentMethod}',
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
              ],
            ),
            Text(
              '${o.precioEstimado?.toStringAsFixed(0) ?? '-'} cup',
              style: const TextStyle(
                color: text,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _dismissOffer,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  backgroundColor: const Color(0xFFF3F4F6),
                  foregroundColor: const Color(0xFF1F2937),
                  side: const BorderSide(color: Color(0xFFF3F4F6)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                icon: const Icon(Icons.close),
                label: const Text('Cerrar'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.icon(
                onPressed: null,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  backgroundColor: const Color(0xFFE5E7EB),
                  foregroundColor: const Color(0xFF9CA3AF),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                icon: const Icon(Icons.check),
                label: const Text('Aceptar'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPanelInferior() {
    // El spinner de carga completa solo sustituye al panel cuando no hay viaje
    // en curso. Con viaje activo el panel se queda (y el `SlideToConfirm` es
    // quien muestra el progreso): si desapareciera, el mapa pegaria un salto
    // de layout en mitad de una accion del chofer.
    if (_loading && _activeTrip == null) {
      return const Positioned(
        left: 8,
        right: 8,
        bottom: 8,
        child: _PanelCard(
          child: Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: CircularProgressIndicator()),
          ),
        ),
      );
    }
    final trip = _activeTrip;
    if (trip != null) {
      // FASE DE RECOGIDA: `accepted` (confirmar viaje) y `driver_on_the_way`
      // (ya va a buscar al cliente) comparten la tarjeta con los datos del
      // pasajero, Llamar/WhatsApp y el deslizable. Al deslizar en
      // `driver_on_the_way` pasa a `driver_arrived` y vuelve el panel de viaje
      // de siempre.
      if (trip.status == 'accepted' || trip.status == 'driver_on_the_way') {
        return _buildRecogidaCard(trip);
      }
      // Panel del viaje en curso: una hoja arrastrable que se abre COLAPSADA
      // (solo destino + precio) y deja el mapa y la flecha de navegacion a la
      // vista. Se despliega con el asa o arrastrando.
      //
      // Va con `Positioned.fill` (no `left/right/bottom` a secas): un
      // `DraggableScrollableSheet` necesita una altura ACOTADA para calcular
      // sus fracciones. Con solo `bottom`, el Stack entrega `maxHeight:
      // infinito` y la hoja degenera (no se pinta y el mapa acumula errores
      // de transformacion). `Positioned.fill` fija top+bottom y la hoja queda
      // con la altura de la pantalla, anclada a su borde inferior.
      return Positioned.fill(
        child: CollapsibleTripPanel(
          tripId: trip.tripId,
          collapsed: _buildTripResumen(trip),
          expanded: _buildActiveTripPanel(),
        ),
      );
    }
    return Positioned(
      left: 8,
      right: 8,
      bottom: 8,
      child: _buildControlPanel(),
    );
  }

  /// Tarjeta de la FASE DE RECOGIDA: `accepted` (confirmar) o
  /// `driver_on_the_way` (ya va a buscar al cliente).
  ///
  /// Se monta en el mismo [CollapsibleTripPanel] que el resto de paneles del
  /// viaje: arrastrando el asa queda el resumen (paso pendiente + cliente) y
  /// el mapa se ve casi entero; desplegada aparece la ficha completa con
  /// Llamar/WhatsApp, el deslizable del paso y el cancelar:
  ///  * `accepted` -> "Confirmar viaje" -> `driver_on_the_way`.
  ///  * `driver_on_the_way` -> "Llegué al punto de recogida" -> `driver_arrived`.
  ///
  /// El `tripId` lleva el sufijo `:recogida` para que este panel no herede el
  /// estado guardado del panel de viaje en curso al cambiar de fase.
  Widget _buildRecogidaCard(TripOffer trip) {
    return Positioned.fill(
      child: CollapsibleTripPanel(
        tripId: '${trip.tripId}:recogida',
        collapsed: _buildRecogidaResumen(trip),
        expanded: _buildRecogidaDetalle(trip),
      ),
    );
  }

  /// Resumen compacto del panel COLAPSADO de la fase de recogida.
  ///
  /// Muestra el paso que toca y, debajo, el cliente con la direccion de
  /// recogida: es lo unico que el chofer necesita de un vistazo.
  Widget _buildRecogidaResumen(TripOffer trip) {
    const muted = Color(0xFF6B7280);
    final confirmando = trip.status == 'accepted';
    final nombre = trip.clientName?.trim();
    final recogida = trip.requestAddress?.trim() ?? '';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: const BoxDecoration(
            color: AppColors.acentoSuave,
            shape: BoxShape.circle,
          ),
          child: const Icon(
            Icons.person_rounded,
            color: AppColors.tinta,
            size: 22,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                confirmando
                    ? 'Confirmar viaje'
                    : 'Llegué al punto de recogida',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppColors.tinta,
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '${(nombre == null || nombre.isEmpty) ? "Cliente" : nombre}'
                ' · ${recogida.isEmpty ? "dirección en el mapa" : recogida}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: muted, fontSize: 12),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Ficha completa del panel DESPLEGADO de la fase de recogida.
  ///
  /// Sin `_PanelCard`: el asa, el material y el fondo los pone
  /// `CollapsibleTripPanel`.
  Widget _buildRecogidaDetalle(TripOffer trip) {
    const muted = Color(0xFF6B7280);
    final confirmando = trip.status == 'accepted';
    final nombre = trip.clientName?.trim();
    final telefono = trip.clientPhone?.trim() ?? '';
    // La direccion de recogida la trae el backend (`request_address`).
    final recogida = trip.requestAddress?.trim() ?? '';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                confirmando ? 'Confirma el viaje' : 'Vas a buscar al cliente',
                style: const TextStyle(
                  color: AppColors.tinta,
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            // Llamar: si no hay numero, el toque avisa igual.
            _accionCliente(
              icon: Icons.call_rounded,
              tooltip: 'Llamar al cliente',
              onTap: () => _llamarCliente(telefono),
            ),
            const SizedBox(width: 8),
            _accionCliente(
              icon: Icons.chat_rounded,
              tooltip: 'WhatsApp al cliente',
              onTap: _enviarWhatsApp,
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: const BoxDecoration(
                color: AppColors.acentoSuave,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.person_rounded,
                color: AppColors.tinta,
                size: 22,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    (nombre == null || nombre.isEmpty) ? 'Cliente' : nombre,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppColors.tinta,
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  ScrollableAddress(
                    'Recogida: ${recogida.isEmpty ? "dirección en el mapa" : recogida}',
                    style: const TextStyle(color: muted, fontSize: 12),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Solicita: ${_vehicleTypeLabel(trip.vehicleType)}'
                    '${telefono.isEmpty ? "" : " · $telefono"}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: muted, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // `accepted` confirma el viaje y arranca la marcha; el siguiente
        // desliz marca la llegada real al punto de recogida.
        SlideToConfirm(
          label: confirmando ? 'Confirmar viaje' : 'Llegué al punto de recogida',
          icon: confirmando
              ? Icons.check_circle_outline_rounded
              : Icons.location_on_rounded,
          color: AppColors.acento,
          foregroundColor: AppColors.tinta,
          loading: _loading,
          onConfirmed: _advanceTrip,
        ),
        const SizedBox(height: 6),
        // Cancelar en `accepted`/`driver_on_the_way` NO consume las 3 del
        // dia: aun no llego al punto (quien falto fue el cliente). Es un
        // TextButton rojo, no otro deslizable, para que no se confunda
        // con el de arriba.
        TextButton.icon(
          onPressed: _loading ? null : () => _cancelarRecogida(trip),
          style: TextButton.styleFrom(
            foregroundColor: Colors.red,
            minimumSize: const Size.fromHeight(36),
          ),
          icon: const Icon(Icons.cancel_outlined, size: 16),
          label: Text(
            confirmando
                ? 'Cancelar viaje'
                : 'Cancelar viaje (cliente no aparece)',
            style: const TextStyle(fontSize: 12),
          ),
        ),
      ],
    );
  }

  /// Boton atras del sistema durante un viaje.
  ///
  /// Antes no habia `PopScope`: el back burbujeaba y minimizaba la app sin
  /// avisar al backend. El viaje seguia `accepted`/`in_progress`, el pasajero
  /// lo veia activo y al reabrir se recuperaba como viaje colgado. Ahora el
  /// back pasa por EXACTAMENTE los mismos dialogos y llamadas que los botones
  /// de cancelar de la UI: no se inventa una cancelacion nueva.
  Future<void> _salirDelViajeChofer() async {
    final trip = _activeTrip;
    if (trip == null || !estadosViajeVivos.contains(trip.status)) return;

    final recogida =
        trip.status == 'accepted' || trip.status == 'driver_on_the_way';
    if (recogida) {
      await _cancelarRecogida(trip);
      return;
    }
    // `driver_arrived` y `in_progress`: confirmacion + motivo + una de las
    // 3 cancelaciones diarias, igual que el boton rojo del panel.
    await _cancelarViaje(trip);
  }

  Future<void> _cancelarRecogida(TripOffer trip) async {
    if (_loading || _isAccepting) return;
    final motivo = await CancelarRecogidaDialog.mostrar(context);
    if (motivo == null || !mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await widget.api.driverCancelTrip(trip.tripId, motivo);
      if (!mounted) return;
      await _notif.resolveTrip(trip.tripId);
      _ofertaCache.remove(trip.tripId);
      _alPerderElViaje('Viaje cancelado');
      _refreshRoutes();
      unawaited(_tick());
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showError('$e'.replaceAll(RegExp(r'\s*\(HTTP \d+\)$'), ''));
    }
  }

  /// Llamada REAL de telefono con `url_launcher` (el chat de WhatsApp ya lo
  /// hace [WhatsAppService]). El numero se deja tal cual lo trae el backend
  /// (con prefijo), se quitan separadores.
  Future<void> _llamarCliente(String telefono) async {
    final limpio = telefono.replaceAll(RegExp(r'[\s\-()]'), '');
    if (limpio.isEmpty) {
      _showError('No hay un número de teléfono del pasajero para este viaje.');
      return;
    }
    try {
      final uri = Uri(scheme: 'tel', path: limpio);
      if (!await launchUrl(uri)) {
        _showError('El teléfono no pudo abrir la app de llamadas.');
      }
    } catch (e) {
      _showError('$e');
    }
  }

  /// Resumen compacto del viaje para el panel COLAPSADO.
  ///
  /// Solo destino y precio, como se pide: lo que el chofer necesita de un
  /// vistazo sin que el panel le tape la flecha de navegacion del mapa.
  Widget _buildTripResumen(TripOffer t) {
    const text = Color(0xFF1F2937);
    const muted = Color(0xFF6B7280);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(
          width: 16,
          height: 16,
          child: CheckeredFlag(color: Colors.black, checks: Colors.white),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Destino',
                style: TextStyle(fontSize: 10, color: muted),
              ),
              _addressLine(t, pickup: false),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              t.precioProvisional != null ? 'Precio ahora' : 'Precio',
              style: const TextStyle(fontSize: 10, color: muted),
            ),
            Text(
              '${(t.precioProvisional ?? t.precioEstimado)?.toStringAsFixed(2) ?? '---'} CUP',
              style: const TextStyle(
                color: text,
                fontSize: 15,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 2),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(_iconoPago(t.paymentMethod), size: 11, color: muted),
                const SizedBox(width: 3),
                Text(
                  t.paymentMethod,
                  style: const TextStyle(fontSize: 10, color: muted),
                ),
              ],
            ),
            // Multiplicador congelado del viaje (solo build de prueba).
            if (ApiConfig.choferPrueba && t.surgeMultiplier != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: _chipSurge(t),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildControlPanel() {
    // Todo sale del vehiculo ACTIVO del garaje, no del perfil con el que se
    // inicio sesion: cambiar de coche en "Mi Garaje" tiene que cambiar aqui
    // en el acto, sin reiniciar la app.
    final tipoLabel = _vehicleTypeLabel(
      _tipoVehiculoActivo ?? widget.profile.vehicleType,
    );
    final nombreActivo = (_nombreVehiculoActivo ?? '').trim();
    final vehicleLabel = nombreActivo.isNotEmpty ? nombreActivo : tipoLabel;
    return _PanelCard(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Row(
                  children: [
                    Container(
                      width: 42,
                      height: 42,
                      decoration: const BoxDecoration(
                        color: AppColors.acentoSuave,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.directions_car_rounded,
                        color: AppColors.tinta,
                        size: 22,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Mi vehículo',
                            style: TextStyle(
                              color: AppColors.secundario,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            tipoLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: AppColors.tinta,
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      const Text(
                        'Ganancias de hoy',
                        style: TextStyle(
                          color: AppColors.secundario,
                          fontSize: 11.5,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Material(
                        color: AppColors.campo,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _loadTodayEarnings,
                          child: const SizedBox(
                            width: 26,
                            height: 26,
                            child: Icon(
                              Icons.refresh_rounded,
                              size: 16,
                              color: AppColors.ambar,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${_todayEarnings.toStringAsFixed(0)} CUP',
                    style: const TextStyle(
                      color: AppColors.tinta,
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppColors.borde),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _online ? 'Aceptando viajes' : 'Viajes pausados',
                        style: const TextStyle(
                          color: AppColors.tinta,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        _online
                            ? 'Listo para recibir solicitudes'
                            : 'No recibirás nuevas solicitudes',
                        style: const TextStyle(
                          color: AppColors.secundario,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: _online,
                  activeTrackColor: AppColors.acento,
                  onChanged: _busy ? null : (_) => _toggleOnline(),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          WarningBox(
            title: vehicleLabel,
            message:
                'Al activar esta opción se te mostrarán en pantalla las solicitudes de viajes.',
          ),
        ],
      ),
    );
  }

  /// Nombre visible de un vehiculo del garaje: marca + modelo; si no hay,
  /// la matricula.
  String _nombreDeVehiculo(DriverVehicle v) {
    final nombre = '${v.marca ?? ''} ${v.modelo ?? ''}'.trim();
    final matricula = (v.matricula ?? '').trim();
    if (nombre.isEmpty) return matricula.isEmpty ? 'Vehículo' : matricula;
    return nombre;
  }

  /// Etiqueta del tipo de vehiculo, desde la configuracion del backend.
  ///
  /// Antes era un `switch` con los cuatro tipos escritos a mano, repetido en
  /// varias pantallas. Si el administrador anadia un tipo nuevo en la tabla
  /// `tariffs` de PostgreSQL, aqui salia el identificador en crudo en vez de la
  /// etiqueta. Ahora delega en [VehicleTypesService], que es la unica fuente.
  String _vehicleTypeLabel(String? type) => _tiposVehiculo.etiquetaDe(type);

  /// Aviso de la espera de cortesía mientras el pasajero no ha subido.
  ///
  /// Solo aparece cuando el viaje está en `driver_arrived`: antes de eso el
  /// chófer va en camino y no hay espera, y después de que sube ya se cobra. El
  /// contador se pinta aquí y no se pide al backend cada segundo porque lo que se
  /// cobra lo decide el servidor al cerrar; esto es solo para que el chófer sepa
  /// qué está viendo y qué se le paga.
  Widget _lineaEspera(TripOffer trip) {
    if (!trip.esperandoPasajero) return const SizedBox.shrink();

    // Reloj del servidor: el contador baja solo cada segundo, pero la espera
    // real y lo que se cobra los decide el backend al iniciar/cerrar el viaje.
    final ahora = widget.api.ahoraUtc;
    final espera = trip.esperaVivaSegs(ahora);
    final restante = trip.cortesiaRestanteSegs(ahora);
    final excede = restante <= 0;
    final gratuito = trip.cortesiaTotalSegs;
    final excedente = trip.excedenteVivo(ahora);
    final colorTexto = excede
        ? const Color(0xFFB91C1C)
        : const Color(0xFF92400E);

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: excede ? const Color(0xFFFEE2E2) : const Color(0xFFFEF3C7),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(Icons.hourglass_top, size: 16, color: colorTexto),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Cortesía: ${_mmss(restante)} de ${_mmss(gratuito)}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: colorTexto,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    excede
                        ? 'Esperando al cliente ${_mmss(espera)}. '
                              'Cortesía agotada: se cobran '
                              '${(excedente / 60).ceil()} min de espera.'
                        : 'Esperando al cliente ${_mmss(espera)}. '
                              'Los primeros ${trip.cortesiaMin ?? 4} min de espera son gratis.',
                    style: TextStyle(fontSize: 11, color: colorTexto),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Solo espera: no se suma al tiempo del viaje.',
                    style: TextStyle(
                      fontSize: 10,
                      color: colorTexto.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Reloj y precio provisional mientras el viaje está en marcha.
  ///
  /// El tiempo se cuenta con el reloj del servidor desde `hora_inicio_viaje`.
  /// El precio lo calcula el backend en cada sondeo con ESE tiempo real, no con
  /// la velocidad media de 30 km/h que se usó al cotizar. Se dice "provisional"
  /// porque el definitivo lo cierra `complete_trip` al pulsar "Completar viaje".
  Widget _lineaTiempoViaje(TripOffer trip) {
    if (trip.status != 'in_progress') return const SizedBox.shrink();

    final transcurrido = trip.tiempoEnViajeSegs(widget.api.ahoraUtc);
    final provisional = trip.precioProvisional ?? trip.precioEstimado;
    final facturable = trip.tiempoFacturableSecs ?? transcurrido;
    const colorTexto = Color(0xFF1E40AF);

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFFDBEAFE),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: const Color(0xFFBFDBFE)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: Icon(Icons.timer_outlined, size: 16, color: colorTexto),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Tiempo en viaje: ${_mmss(transcurrido)}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: colorTexto,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Precio provisional: '
                    '${provisional?.toStringAsFixed(2) ?? '---'} ${trip.currency}',
                    style: const TextStyle(fontSize: 11, color: colorTexto),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Incluye ${_mmss(facturable)} facturables. '
                    'El precio final se cierra al completar el viaje.',
                    style: TextStyle(
                      fontSize: 10,
                      color: colorTexto.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Reloj "m:ss" para el contador de cortesía.
  String _mmss(int segundos) {
    final total = segundos < 0 ? 0 : segundos;
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Widget _buildActiveTripPanel() {
    final trip = _activeTrip!;
    final pickup = trip.pickup;
    final nextStep = switch (trip.status) {
      'accepted' => 'Confirmar viaje',
      'driver_on_the_way' => 'Llegué al punto de recogida',
      'driver_arrived' => 'Iniciar viaje',
      'in_progress' => 'Completar viaje',
      _ => null,
    };
    final enRecogida =
        trip.status == 'accepted' || trip.status == 'driver_on_the_way';
    final enViaje = trip.status == 'in_progress';
    final km = enRecogida ? _toPickupKm : (enViaje ? _tripKm : null);
    final min = enRecogida ? _toPickupMin : (enViaje ? _tripMin : null);
    final etapa = enRecogida
        ? 'A recogida'
        : enViaje
        ? 'Al destino'
        : 'En el punto';
    const muted = Color(0xFF6B7280);
    const text = Color(0xFF1F2937);
    final accionColor = enViaje ? AppColors.exito : AppColors.acento;
    final accionTexto = enViaje ? Colors.white : AppColors.tinta;

    // Sin `_PanelCard`: el asa y el material los pone `CollapsibleTripPanel`.
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ---- Cabecera: estado + etapa del viaje ----
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppColors.ambarFondo,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.ambarBorde),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.route_rounded,
                    size: 14,
                    color: AppColors.ambar,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    estadoViaje(trip.status),
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: AppColors.ambar,
                    ),
                  ),
                ],
              ),
            ),
            const Spacer(),
            if (km != null || min != null)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: AppColors.campo,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      etapa,
                      style: const TextStyle(
                        fontSize: 11,
                        color: muted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (km != null) ...[
                      const SizedBox(width: 6),
                      Text(
                        '${km.toStringAsFixed(1)} km',
                        style: const TextStyle(
                          fontSize: 11,
                          color: text,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                    if (min != null) ...[
                      const SizedBox(width: 4),
                      Text(
                        '· ${min.ceil()} min',
                        style: const TextStyle(
                          fontSize: 11,
                          color: text,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),

        // ---- Pasajero, contacto y extras ----
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          decoration: BoxDecoration(
            color: AppColors.fondo,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.borde),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: const BoxDecoration(
                      color: AppColors.acentoSuave,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.person_rounded,
                      size: 19,
                      color: AppColors.ambar,
                    ),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          trip.clientName ?? 'Pasajero',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: text,
                          ),
                        ),
                        Text(
                          '${trip.numPasajes} ${trip.numPasajes == 1 ? 'pasajero' : 'pasajeros'}',
                          style: const TextStyle(fontSize: 11, color: muted),
                        ),
                      ],
                    ),
                  ),
                  _accionCliente(
                    icon: Icons.chat_bubble_outline_rounded,
                    tooltip: 'Mensaje por WhatsApp',
                    onTap: _enviarWhatsApp,
                  ),
                  const SizedBox(width: 6),
                  _accionCliente(
                    icon: Icons.call_outlined,
                    tooltip: 'Llamar por WhatsApp',
                    onTap: _llamarPorWhatsApp,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  _chipExtra(
                    icon: Icons.people_alt_rounded,
                    label: '${trip.numPasajes}',
                    activo: true,
                  ),
                  const SizedBox(width: 6),
                  _chipExtra(
                    icon: Icons.luggage_rounded,
                    label: 'Equipaje',
                    activo: trip.equipaje,
                  ),
                  const SizedBox(width: 6),
                  _chipExtra(
                    icon: Icons.pets_rounded,
                    label: 'Mascota',
                    activo: trip.mascota,
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // ---- Ruta ----
        if (pickup != null)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 3),
                child: Icon(Icons.circle, size: 10, color: AppColors.exito),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Recogida',
                      style: TextStyle(fontSize: 10, color: muted),
                    ),
                    _addressLine(trip, pickup: true),
                  ],
                ),
              ),
            ],
          ),
        if (trip.dropoff != null) ...[
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 3),
                child: Icon(
                  Icons.flag_rounded,
                  size: 12,
                  color: AppColors.error,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Destino',
                      style: TextStyle(fontSize: 10, color: muted),
                    ),
                    _addressLine(trip, pickup: false),
                  ],
                ),
              ),
            ],
          ),
        ],
        _lineaEspera(trip),
        _lineaTiempoViaje(trip),
        const SizedBox(height: 10),

        // ---- Unico bloque de pago: precio + desglose o metodo ----
        _buildDesglosePagoActivo(trip),
        const SizedBox(height: 10),
        if (nextStep != null)
          SlideToConfirm(
            label: nextStep,
            icon: enViaje
                ? Icons.done_all_rounded
                : (enRecogida
                      ? Icons.location_on_rounded
                      : Icons.play_arrow_rounded),
            color: accionColor,
            foregroundColor: accionTexto,
            loading: _loading,
            onConfirmed: enViaje ? _completeTrip : _advanceTrip,
          )
        else
          Text(
            'Estado: ${trip.status}',
            style: const TextStyle(fontStyle: FontStyle.italic),
          ),

        // Cancelar viaje: debajo de la accion principal y en segundo plano.
        // `driver_arrived` SI gasta una de las 3 del dia (el chofer ya llego y
        // el viaje esta comprometido); cuando no le quedan, el boton se oculta
        // y solo el operador de viajes puede cancelarlo desde el panel.
        const SizedBox(height: 4),
        _buildBotonCancelar(trip),
      ],
    );
  }

  /// Boton redondo y compacto para contactar al pasajero.
  Widget _accionCliente({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 34,
            height: 34,
            child: Icon(icon, size: 18, color: AppColors.ambar),
          ),
        ),
      ),
    );
  }

  /// Icono del metodo con el que el pasajero paga el viaje.
  IconData _iconoPago(String metodo) => switch (metodo) {
    'Billetera' => Icons.account_balance_wallet_outlined,
    'Transferencia' => Icons.swap_horiz_rounded,
    _ => Icons.payments_outlined,
  };

  /// Color del metodo de pago. El ambar se reserva para efectivo, que es el
  /// caso normal; billetera y transferencia se distinguen de un vistazo.
  Color _colorPago(String metodo) => switch (metodo) {
    'Billetera' => const Color(0xFF1A73E8),
    'Transferencia' => const Color(0xFF7B1FA2),
    _ => AppColors.ambar,
  };

  /// Chip compacto con el metodo de pago, para la oferta y el panel del viaje.
  Widget _chipPago(String metodo) {
    final color = _colorPago(metodo);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(_iconoPago(metodo), size: 13, color: color),
          const SizedBox(width: 4),
          Text(
            metodo,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  /// Chip de pasajeros/equipaje/mascota: encendido en acento, apagado en gris.
  Widget _chipExtra({
    required IconData icon,
    required String label,
    required bool activo,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: activo ? AppColors.acentoSuave : AppColors.campo,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: activo ? AppColors.ambarBorde : AppColors.borde,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 13,
            color: activo ? AppColors.ambar : AppColors.deshabilitadoTexto,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: activo ? FontWeight.w700 : FontWeight.w500,
              color: activo ? AppColors.tinta : AppColors.secundario,
            ),
          ),
        ],
      ),
    );
  }

  /// Boton de cancelar el viaje en curso.
  ///
  /// Se oculta entero cuando el limite diario esta alcanzado: un boton gris que
  /// no hace nada confunde mas que no tenerlo, y el chofer ya ve el aviso en el
  /// panel.
  Widget _buildBotonCancelar(TripOffer t) {
    if (!_cancelacion.limiteAlcanzado) {
      return TextButton.icon(
        onPressed: _cancelacion.cancelando ? null : () => _cancelarViaje(t),
        style: TextButton.styleFrom(
          foregroundColor: Theme.of(context).colorScheme.error,
          minimumSize: const Size.fromHeight(40),
        ),
        icon: _cancelacion.cancelando
            // El spinner va dentro del boton para que no cambie el alto del
            // panel mientras se espera al backend.
            ? const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.cancel_outlined, size: 18),
        label: Text(_cancelacion.etiquetaBoton),
      );
    }

    // Limite alcanzado: se explica, no se ofrece una accion imposible.
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.info_outline, size: 16, color: Theme.of(context).hintColor),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            'No puedes cancelar: límite diario alcanzado '
            '(${CancellationService.maximoPorDia}/${CancellationService.maximoPorDia})',
            style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
          ),
        ),
      ],
    );
  }

  /// Flujo completo de cancelar: confirmar, pedir motivo, llamar al backend.
  ///
  /// El orden importa. Primero la confirmacion, porque cancelar sin preguntar no debe
  /// pasar; despues el motivo, que es opcional; y solo entonces se gasta una de
  /// las tres oportunidades del dia.
  Future<void> _cancelarViaje(TripOffer t) async {
    final confirmar = await CancelTripDialog.mostrar(
      context,
      restantes: _cancelacion.restantes,
    );
    if (!confirmar || !mounted) return;

    final motivo = await CancelReasonDialog.mostrar(context);
    if (!mounted) return;

    final resultado = await _cancelacion.cancelarViajeAceptado(
      tripId: t.tripId,
      driverId: widget.driverId,
      motivo: motivo,
    );
    if (!mounted) return;

    switch (resultado) {
      case ResultadoCancelacion.ok:
        // El backend ya cancelo. Se limpia todo por el camino normal de viaje
        // terminado: ruta, modo navegacion y disponibilidad.
        _alPerderElViaje('Viaje cancelado');
      case ResultadoCancelacion.limiteAlcanzado:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Llegaste al límite de 3 cancelaciones de hoy'),
          ),
        );
      case ResultadoCancelacion.viajeNoCancelable:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Ese viaje ya no se puede cancelar')),
        );
      case ResultadoCancelacion.error:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_cancelacion.motivoDelError ?? 'No se pudo cancelar'),
          ),
        );
    }
  }

  Future<void> _shareApp() async {
    // El código viene en el perfil del chofer (`GET /chofer/{id}`). Si el
    // perfil cargado al entrar es anterior al sistema de referidos, se vuelve
    // a pedir: el backend genera el código en esa consulta y lo guarda.
    var codigo = widget.profile.codigoReferido;
    if (codigo == null || codigo.isEmpty) {
      try {
        final perfil = await widget.api.getChofer(widget.driverId);
        codigo = perfil.codigoReferido;
      } catch (_) {
        codigo = null;
      }
    }
    if (!mounted) return;
    if (codigo == null || codigo.isEmpty) {
      _showError(
        'No se pudo obtener tu código de invitación. Inténtalo de nuevo.',
      );
      return;
    }
    // El APK del chofer es universal (32 + 64 bits en un solo archivo): se
    // comparte un unico enlace, sin mencionar variantes de arquitectura. Se
    // reparte la app del CHOFER, no la del pasajero.
    final mensaje =
        '¡Descarga RapiTaxi Chofer aquí! 👉 '
        '${ApiConfig.driverDownloadUrl}.\n\n'
        '¡Únete al equipo de RapiTaxi! Usa mi código $codigo al registrarte y '
        'empieza a ganar. Yo recibiré un bono cuando hagas tu primer viaje.';
    // ignore: deprecated_member_use
    await Share.share(mensaje, subject: 'RapiTaxi Chofer');
  }

  Widget _buildDrawer() {
    // Menu lateral premium "Tema Claro Translucido": el vidrio (blur 22 +
    // blanco 85%) se dibuja sobre el mapa. Cada opcion mantiene EXACTAMENTE
    // el comportamiento que tenia con los ListTile antiguos.
    return MenuLateralChofer(
      api: widget.api,
      driverId: widget.driverId,
      fullName: widget.profile.fullName,
      email: widget.profile.email,
      calificacion: widget.profile.raiting,
      onPerfil: () {
        Navigator.of(context).pop();
        Navigator.of(context)
            .push(
              MaterialPageRoute(
                builder: (_) => DriverProfileScreen(
                  api: widget.api,
                  driverId: widget.driverId,
                  initialProfile: widget.profile,
                ),
              ),
            )
            .then((_) {
              // El perfil pudo cambiar el Fondo o el estado: la tarjeta de
              // ganancias y la barra de saldo se refrescan al volver.
              if (mounted) {
                _loadTodayEarnings();
                unawaited(_refrescarSaldo());
              }
            });
      },
      onHistorial: () {
        Navigator.of(context).pop();
        // El conductor va a ver sus solicitudes: lo que hubiera sin revisar
        // ya lo tiene delante, asi que la insignia puede quedar en cero.
        _notif.resetBadge();
        Navigator.of(context)
            .push(
              MaterialPageRoute(
                builder: (_) => HistoryScreen(
                  api: widget.api,
                  driverId: widget.driverId,
                  fullName: widget.profile.fullName,
                ),
              ),
            )
            .then((_) {
              if (mounted) _loadTodayEarnings();
            });
      },
      onFondo: () {
        Navigator.of(context).pop();
        Navigator.of(context)
            .push(
              MaterialPageRoute(
                builder: (_) => DriverFondoScreen(
                  api: widget.api,
                  driverId: widget.driverId,
                  fullName: widget.profile.fullName,
                ),
              ),
            )
            .then((_) {
              // Dentro de Fondo se pudieron hacer transferencias (o se cobro
              // la comision de un viaje): al volver, la barra superior debe
              // mostrar el Fondo real, no el que tenia al abrir el menu.
              if (mounted) {
                _loadTodayEarnings();
                unawaited(_refrescarSaldo());
              }
            });
      },
      onConfiguracion: () async {
        Navigator.of(context).pop();
        final cuentaEliminada = await Navigator.of(context).push<bool>(
          MaterialPageRoute(
            builder: (_) => DriverSettingsScreen(
              api: widget.api,
              driverId: widget.driverId,
            ),
          ),
        );
        // La cuenta se borro en Configuracion: cerrar la sesion limpia (los
        // servicios, el wakelock y el token) y vuelve al login.
        if (cuentaEliminada == true && mounted) await _logout();
      },
      onGaraje: () async {
        Navigator.of(context).pop();
        final seleccion = await Navigator.of(context).push<DriverVehicle>(
          MaterialPageRoute(
            builder: (_) => GarageScreen(
              api: widget.api,
              driverId: widget.driverId,
              tipoActivo: _tipoVehiculoActivo,
            ),
          ),
        );
        // Un vehiculo distinto activado cambia el tipo que pide el sondeo:
        // se actualiza en caliente, sin reiniciar la app.
        if (seleccion != null && mounted) {
          final cambioTipo = !_mismoTipo(
            _tipoVehiculoActivo,
            seleccion.tipoVehiculo,
          );
          setState(() {
            _tipoVehiculoActivo = seleccion.tipoVehiculo;
            _recalc.configurarVehiculo(_tipoVehiculoActivo);
            _nombreVehiculoActivo = _nombreDeVehiculo(seleccion);
            if (cambioTipo) {
              // Una oferta del tipo anterior no se puede atender con el
              // vehiculo nuevo: se quita ya, sin esperar al siguiente sondeo.
              _selectedOffer = null;
              _lostOffer = null;
              _lostCountdown = 0;
              _ofertaCache.clear();
            }
          });
          unawaited(
            OfertasBackgroundService.guardarTipo(seleccion.tipoVehiculo),
          );
          unawaited(_tick());
        }
      },
      onSoporte: () {
        Navigator.of(context).pop();
        Navigator.of(
          context,
        ).push(MaterialPageRoute(builder: (_) => const SupportScreen()));
      },
      onBloqueados: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => BlockedPassengersScreen(api: widget.api),
          ),
        );
      },
      onBonificaciones: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => BonificacionesScreen(api: widget.api),
          ),
        );
      },
      onCompartir: _shareApp,
      onLogout: _logout,
    );
  }
}

class _PanelCard extends StatelessWidget {
  final Widget child;
  const _PanelCard({required this.child});

  @override
  Widget build(BuildContext context) {
    return GlassSheet(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: child,
    );
  }
}

class CheckeredFlag extends StatelessWidget {
  const CheckeredFlag({super.key, required this.color, required this.checks});

  final Color color;
  final Color checks;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(painter: _CheckeredFlagPainter(color, checks));
  }
}

class _CheckeredFlagPainter extends CustomPainter {
  const _CheckeredFlagPainter(this.color, this.checks);

  final Color color;
  final Color checks;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cell = w * 0.16;
    final poleX = w * 0.5;
    final flagW = cell * 4;
    final left = poleX - flagW / 2;
    final top = h * 0.10;
    final pole = Paint()
      ..color = color
      ..strokeWidth = w * 0.08
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(poleX, h * 0.06), Offset(poleX, h * 0.96), pole);
    for (var r = 0; r < 3; r++) {
      for (var c = 0; c < 4; c++) {
        final black = (r + c).isEven;
        final rect = Rect.fromLTWH(left + c * cell, top + r * cell, cell, cell);
        canvas.drawRect(rect, Paint()..color = black ? checks : color);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CheckeredFlagPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.checks != checks;
}
