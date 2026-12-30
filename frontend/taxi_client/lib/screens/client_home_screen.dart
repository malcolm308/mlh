import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api_config.dart';
import '../models/models.dart';
import '../models/tariff.dart';
import '../services/active_trip_store.dart';
import '../services/address_service.dart';
import '../services/api_client.dart';
import '../services/api_service.dart';
import '../services/geocode_service.dart';
import '../services/location_service.dart';
import '../services/osrm_service.dart';
import '../services/token_store.dart';
import '../services/update_service.dart';
import '../utils/hora_cuba.dart';
import '../notifications/notification_store.dart';
import '../notifications/notifications_screen.dart';
import '../theme/app_theme.dart';
import '../widgets/client_map_view.dart';
import '../widgets/location_picker/confirm_sheet.dart';
import '../widgets/location_picker/locate_fab.dart';
import '../widgets/location_picker/map_background.dart';
import '../widgets/location_picker/picker_top_bar.dart';
import '../widgets/location_picker/position_marker.dart';
import '../widgets/location_picker/suggestions_dropdown.dart';
import '../widgets/menu_lateral_cliente.dart';
import '../widgets/ui/glass_sheet.dart';
import '../widgets/ui/pill_button.dart';
import '../widgets/ui/scrollable_address.dart';
import '../widgets/vehicle_selector_sheet.dart';
import 'blocked_drivers_screen.dart';
import 'client_fondo_screen.dart';
import 'favorite_locations_screen.dart';
import 'history_screen.dart';
import 'perfil_screen.dart';
import 'promociones_screen.dart';
import 'support_screen.dart';
import 'trip_screen.dart';

class ClientHomeScreen extends StatefulWidget {
  final ApiService api;
  final ClientProfile profile;
  final String clientId;

  const ClientHomeScreen({
    super.key,
    required this.api,
    required this.profile,
    required this.clientId,
  });

  @override
  State<ClientHomeScreen> createState() => _ClientHomeScreenState();
}

// Estados estrictos del flujo de solicitud de viaje
enum ClientState {
  selectingRoute,    // Paso 1: Mapa + buscadores + botón "Confirmar ruta"
  selectingVehicle,  // Paso 2: Panel de vehículos abierto (única forma de solicitar)
  waitingForDriver,  // Viaje solicitado, mostrando carga
}

class _ClientHomeScreenState extends State<ClientHomeScreen>
    with WidgetsBindingObserver {
  static bool _promoDialogShown = false;
  final ClientMapController _mapController = ClientMapController();

  /// Permite disparar el pulso del rayo flotante cuando el mapa se detiene.
  final GlobalKey<PositionMarkerState> _rayoKey =
      GlobalKey<PositionMarkerState>();

  /// Clave del Scaffold para abrir el menu desde el boton flotante.
  ///
  /// El boton vive en el `Stack` del propio `build`, o sea ENCIMA del
  /// `Scaffold`: `Scaffold.of(context)` con ese contexto no encuentra ningun
  /// Scaffold y la llamada explota en silencio (por eso el menu solo abria
  /// deslizando). Con la clave el drawer se abre igual que en la app del
  /// chofer.
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  LatLng _myLoc = ApiConfig.defaultClientLocation;
  LatLng? _pickup;
  LatLng? _dropoff;

  // Estado del flujo controlado por enum
  ClientState _currentState = ClientState.selectingRoute;

  /// Hay una pantalla de viaje (TripScreen) abierta. Mientras sea true el
  /// aviso de actualizacion obligatoria NO puede tapar la pantalla.
  bool _viajeEnPantalla = false;

  // Variables de datos del viaje
  String _vehicleType = '';
  bool _loading = false;
  String? _error;
  List<LatLng> _route = [];
  double? _routeKm;
  double? _routeMin;
  bool _routing = false;
  int _routeReq = 0;
  double? _backendFare;
  bool _estFareBusy = false;
  bool _estFareError = false;
  int _estReq = 0;

  /// Desglose de la última estimación
  Map<String, dynamic>? _detalleFare;

  /// Si el desglose está abierto
  bool _verDetalle = false;

  /// Minutos de espera de cortesía
  int? _cortesiaMin;
  String? _pickupAddr;
  String? _dropoffAddr;
  final TextEditingController _searchController = TextEditingController();
  final Map<String, String> _reverseCache = {};
  List<GeoPlace> _suggestions = const [];
  String? _searchError;
  String? _searchHelp;
  bool _searching = false;
  Timer? _searchDebounce;

  // ---- Flujo de selección por centro del mapa (rayo fijo) ----
  //
  // El pasajero NO toca pines: mueve el mapa bajo el rayo. Tras 2 s quieto se
  // geocodifica el centro y el panel muestra la dirección. Primero se confirma
  // la recogida y después el destino; hasta confirmar el destino no se traza
  // ninguna ruta.
  bool _pickupConfirmado = false;

  /// Destino ya elegido que se conserva al pulsar "Editar" en el recap.
  ///
  /// El flujo normal limpia el destino al volver a la recogida; estos dos
  /// campos son solo el puente para que al reconfirmar la recogida el pasajero
  /// recupere lo que ya habia escrito/elegido como destino.
  LatLng? _destinoRecordado;
  String? _destinoAddrRecordado;

  /// Centro geocodificado y su dirección. `null` mientras no hay respuesta.
  LatLng? _centroMapa;
  String? _centroAddr;

  /// Punto cuyo nombre se mostró tal cual y que NO debe reemplazarse por la
  /// geocodificación inversa.
  ///
  /// Se fija cuando el pasajero elige un lugar (resultado del buscador, o un
  /// POI reconocido bajo el rayo). Si luego se geocodificara el centro, "Hotel
  /// Nacional" pasaría a ser "Calle 23" y el pasajero perdería el lugar que
  /// acababa de elegir. Se limpia en cuanto el mapa se mueve a otro punto.
  LatLng? _poiFijado;

  /// Nombre propio del lugar elegido en el buscador ("Hotel Nacional").
  /// Se guarda aparte de [_centroAddr] para poder recomponer
  /// "Nombre, calle, barrio" (o municipio si no hay barrio) cuando llega la dirección inversa.
  String? _poiNombre;

  /// La geocodificación inversa del centro está en vuelo.
  bool _buscandoCentro = false;

  /// No se pudo resolver una dirección de calle: se usará la coordenada.
  String? _centroError;

  /// Token de la última petición de geocodificación del centro.
  int _centroReq = 0;

  /// Espera de 2 s sin mover la cámara antes de pedir la dirección.
  Timer? _centroTimer;

  /// Foco del buscador. Sirve para saber si el pasajero esta ESCRIBIENDO:
  /// mientras el campo tiene foco y texto, la geocodificacion inversa del pin
  /// no debe sobrescribir lo tecleado (era la otra via por la que el cursor
  /// saltaba a lo loco).
  final FocusNode _searchFocus = FocusNode();

  /// Ancla del desplegable de sugerencias: el campo es el "leader" y la
  /// ventana flotante lo sigue aunque el panel o el teclado se muevan.
  final LayerLink _searchLink = LayerLink();

  /// Ventana flotante de sugerencias. Vive en el Overlay (por encima de todo)
  /// para NO empujar el campo ni el resto del panel: se superpone.
  OverlayEntry? _suggestionsOverlay;

  /// Ancho real del campo, medido en el build, para que el desplegable tenga
  /// exactamente el mismo ancho.
  double _searchFieldWidth = 320;

  // Datos del panel de vehículos (solo existen cuando _currentState == selectingVehicle)
  List<VehicleOption> _vehicles = [];
  VehicleOption? _selectedVehicle;
  String? _etaText;
  String _paymentMethod = 'Efectivo';

  /// Saldo vigente del Fondo del pasajero, consultado al cotizar el viaje.
  double _walletBalance = 0;
  double _promoBalance = 0;
  bool _promoActive = false;

  /// Recargo por pago con transferencia externa (0.10 = 10%, lo fija el
  /// panel). El backend es quien calcula el monto final.
  double _transferSurchargeRate = 0.10;

  /// Datos del pasajero para esta solicitud: cuántos viajan, si llevan
  /// equipaje y si llevan mascota. Se envían al backend con el viaje.
  int _numPasajes = 1;
  bool _equipaje = false;
  bool _mascota = false;

  /// Resetea TODO el estado y vuelve a Paso 1 (selectingRoute)
  void _resetTripState() {
    // Se toma antes del `setState` porque este limpia `_centroMapa`.
    final centro = _centroActual();
    // Invalida respuestas en vuelo (ruta / tarifa) de la seleccion anterior.
    _routeReq++;
    _estReq++;
    setState(() {
      _currentState = ClientState.selectingRoute;
      
      // Coordenadas y direcciones
      _pickup = centro;
      _dropoff = null;
      _pickupAddr = null;
      _dropoffAddr = null;
      _pickupTouched = false;

      // Flujo por centro del mapa
      _pickupConfirmado = false;
      _destinoRecordado = null;
      _destinoAddrRecordado = null;
      _centroMapa = null;
      _centroAddr = null;
      _centroError = null;
      _buscandoCentro = false;
      _poiFijado = null;
      _poiNombre = null;

      // Vehículo
      _vehicleType = '';
      _selectedVehicle = null;
      _vehicles = const [];
      _etaText = null;
      _paymentMethod = 'Efectivo';

      // Pasajeros / equipaje / mascota
      _numPasajes = 1;
      _equipaje = false;
      _mascota = false;

      // Cotización
      _backendFare = null;
      _detalleFare = null;
      _estFareBusy = false;
      _estFareError = false;

      // Ruta
      _route = const [];
      _routeKm = null;
      _routeMin = null;
      _routing = false;

      // UI
      _verDetalle = false;
      _loading = false;

      // Errores
      _error = null;
      _searchError = null;
      _searchHelp = null;
      _suggestions = const [];
    });
    _centroTimer?.cancel();
    _cerrarOverlaySugerencias();
    // Vuelta al paso 1: el rayo vuelve a apuntar a lo que haya en el centro.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_geocodificarCentro());
    });
  }

  /// Estado del GPS del dispositivo.
  LocationPermissionState? _gpsState;
  StreamSubscription<LatLng>? _gpsSub;

  /// Momento del ultimo fix recibido. El vigilante lo usa para detectar que el
  /// canal nativo dejo de emitir (pantalla bloqueada, GPS reiniciado, etc.).
  DateTime? _ultimoFixGps;
  Timer? _gpsWatchdog;

  /// El pasajero movio el pin o eligio un lugar: el GPS ya no pisa el
  /// punto de recogida hasta que pulse "mi ubicacion".
  bool _pickupTouched = false;

  @override
  void initState() {
    super.initState();
    // Si el refresh token caduca, ApiClient limpia la sesion y avisa aqui.
    ApiClient.alExpirarSesion = _sesionExpirada;
    WidgetsBinding.instance.addObserver(this);
    _pickup = _myLoc;
    _promoBalance = widget.profile.saldoPromocional;
    _promoActive = widget.profile.campanaPromocionalActiva;
    _searchFocus.addListener(_onSearchFocusChanged);
    _resolveDefaultAddress();
    _initGps();
    _loadTarifas();
    unawaited(_refreshUnreadNotifs());
    // OTA: al abrir (o al recuperar la sesion y llegar aqui) se consulta la
    // version. Un parche se descarga solo; un APK obligatorio abre el dialogo.
    unawaited(_revisarActualizacion());
    // Mensaje de bienvenida de la campana promocional (una vez por sesion).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_promoDialogShown) return;
      // Sin saldo o sin fecha de vencimiento no hay campana que anunciar.
      // Antes solo se miraba el saldo: con la campana expirada/desactivada la
      // respuesta trae `fecha_expiracion_promocional: null` y el dialogo
      // intentaba formatear una fecha inexistente.
      if (widget.profile.saldoPromocional <= 0) return;
      if (widget.profile.fechaExpiracionPromocional == null) return;
      _promoDialogShown = true;
      unawaited(_mostrarMensajePromo());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_geocodificarCentro());
      if (mounted) unawaited(_restaurarViajeActivo());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _gpsWatchdog?.cancel();
    _gpsSub?.cancel();
    _searchDebounce?.cancel();
    _centroTimer?.cancel();
    _cerrarOverlaySugerencias();
    _searchFocus.removeListener(_onSearchFocusChanged);
    _searchController.dispose();
    _searchFocus.dispose();
    _mapController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_reanudarGps());
      // Al volver del segundo plano pudo publicarse una version nueva.
      unawaited(_revisarActualizacion());
      unawaited(_restaurarViajeActivo());
    }
  }

  // ---------------- GPS ----------------

  /// Pide permiso y usa la posicion real del pasajero como punto de recogida
  /// inicial, manteniendola actualizada mientras se mueve.
  Future<void> _initGps() async {
    final state = await LocationService.ensurePermission();
    if (!mounted) return;
    if (state != LocationPermissionState.granted) {
      setState(() => _gpsState = state);
      return;
    }

    final last = await LocationService.lastKnown();
    if (last != null && mounted) _applyGpsPosition(last, moveMap: true);

    final fix = await LocationService.current();
    if (fix != null && mounted) _applyGpsPosition(fix, moveMap: true);
    if (mounted) setState(() => _gpsState = LocationPermissionState.granted);

    _escucharGps();
  }

  /// Se suscribe al GPS continuo y arma un vigilante.
  ///
  /// El canal nativo puede dejar de emitir sin avisar (el sistema apaga el
  /// proveedor al bloquear la pantalla o al pasar la app a segundo plano), y
  /// antes no habia nada que lo volviera a arrancar: la flecha se quedaba
  /// congelada en la ultima posicion para siempre. El vigilante comprueba que
  /// sigan llegando fixes y, si no, reinicia el listener y pide uno nuevo.
  void _escucharGps() {
    _gpsSub?.cancel();
    _gpsSub = LocationService.watch(
      distanceFilter: 8,
      interval: const Duration(seconds: 5),
    ).listen((p) {
      if (!mounted) return;
      _ultimoFixGps = DateTime.now();
      debugPrint('[GPS] pasajero en ${p.latitude},${p.longitude}');
      _applyGpsPosition(p, moveMap: false);
    });
    _gpsWatchdog?.cancel();
    _gpsWatchdog = Timer.periodic(
      const Duration(seconds: 12),
      (_) => unawaited(_refrescarGpsSiHaceFalta()),
    );
  }

  /// Si no llega un fix en 25 s, reinicia el canal y pide la posicion actual.
  Future<void> _refrescarGpsSiHaceFalta() async {
    if (!mounted || _gpsState != LocationPermissionState.granted) return;
    final ultimo = _ultimoFixGps;
    if (ultimo != null &&
        DateTime.now().difference(ultimo) < const Duration(seconds: 25)) {
      return;
    }
    await LocationService.ensureWatching(
      distanceFilter: 8,
      interval: const Duration(seconds: 5),
    );
    final p = await LocationService.current(timeout: const Duration(seconds: 8));
    if (!mounted || p == null) return;
    _ultimoFixGps = DateTime.now();
    if (LocationService.distanceBetween(_myLoc, p) < 3) return;
    _applyGpsPosition(p, moveMap: false);
  }

  /// Al volver del segundo plano: reengancha el GPS y refresca la posicion.
  Future<void> _reanudarGps() async {
    if (_gpsState != LocationPermissionState.granted) {
      await _initGps();
      return;
    }
    final p = await LocationService.current(timeout: const Duration(seconds: 8));
    if (!mounted) return;
    if (p != null) {
      _ultimoFixGps = DateTime.now();
      _applyGpsPosition(p, moveMap: false);
    }
    _escucharGps();
  }

  void _applyGpsPosition(LatLng p, {required bool moveMap}) {
    setState(() {
      _gpsState = LocationPermissionState.granted;
      _myLoc = p;
      // El punto de recogida sigue al GPS mientras el pasajero no lo haya
      // fijado a mano, haya elegido otra direccion en el buscador o ya lo
      // haya confirmado. Tras confirmar queda CONGELADO.
      if (!_pickupTouched && !_pickupConfirmado) {
        _pickup = p;
        _pickupAddr = null;
      }
    });
    if (moveMap) _mapController.move(p, 15);
  }

  /// Pide permiso si hace falta, toma la posicion real y la impone como punto
  /// de recogida.
  ///
  /// No reutiliza `_applyGpsPosition` a proposito: esa funcion respeta
  /// `_pickupTouched` y no mueve el punto si el pasajero toco el mapa antes.
  /// La flecha debe imponerse siempre: actualiza `_pickup`, mueve el mapa y
  /// escribe en el buscador la direccion inversa del nuevo punto.
  Future<void> _useMyLocation() async {
    var state = _gpsState ?? LocationPermissionState.denied;
    if (state != LocationPermissionState.granted) {
      state = await LocationService.ensurePermission();
      if (!mounted) return;
      setState(() => _gpsState = state);
    }
    if (state != LocationPermissionState.granted) {
      _showLocationError(state);
      return;
    }

    final p =
        await LocationService.current() ?? await LocationService.lastKnown();
    if (!mounted) return;
    if (p == null) {
      _showError('No se pudo obtener la ubicacion. Revisa el GPS del telefono.');
      return;
    }

    setState(() {
      _gpsState = LocationPermissionState.granted;
      _myLoc = p;
      // Antes de confirmar, la recogida sigue al GPS (aunque quien manda es
      // el centro del mapa). Después de confirmar no se toca.
      if (!_pickupConfirmado) _pickup = p;
      _centroMapa = p;
      _centroError = null;
    });
    _ultimoFixGps = DateTime.now();
    // Reengancha el flujo continuo: si el canal nativo se habia quedado
    // dormido, este es el punto donde vuelve a arrancar.
    _escucharGps();
    _moveMapTo(p);
    // Si el mapa ya estaba en ese punto no habrá `onCameraIdle`: la espera de
    // 2 s cubre ese caso.
    _onMapaMovido();
  }

  void _showLocationError(LocationPermissionState state) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(state == LocationPermissionState.serviceDisabled
          ? 'Activa la ubicacion (GPS) del telefono para usar tu posicion.'
          : 'Concede el permiso de ubicacion para usar tu posicion actual.'),
      backgroundColor: Theme.of(context).colorScheme.error,
      action: SnackBarAction(
        label: 'Ajustes',
        textColor: Colors.white,
        onPressed: LocationService.openSettings,
      ),
    ));
  }

  /// Centra el mapa en [p] aunque el controlador aun no este listo (primer
  /// arranque o estilo cargando): reintenta unas cuantas veces.
  void _moveMapTo(LatLng p, {double zoom = 16, int intento = 0}) {
    if (_mapController.listo) {
      _mapController.move(p, zoom);
      return;
    }
    if (intento >= 6) return;
    Future<void>.delayed(const Duration(milliseconds: 250), () {
      if (mounted) _moveMapTo(p, zoom: zoom, intento: intento + 1);
    });
  }

  bool _samePoint(LatLng a, LatLng b) =>
      (a.latitude - b.latitude).abs() < 1e-9 &&
      (a.longitude - b.longitude).abs() < 1e-9;

  /// ¿Dos coordenadas describen el mismo sitio para el usuario?
  ///
  /// La cámara nativa puede devolver el centro redondeado al píxel; un margen
  /// de 3 m evita que el nombre de un POI se descarte por una diferencia
  /// invisible.
  bool _enElMismoSitio(LatLng a, LatLng b) =>
      const Distance().as(LengthUnit.Meter, a, b) < 3;

  static const String _sinDireccion = 'Ubicación seleccionada en el mapa';

  bool _coordValida(LatLng p) =>
      p.latitude.isFinite &&
      p.longitude.isFinite &&
      p.latitude.abs() <= 90 &&
      p.longitude.abs() <= 180;

  /// Punto que marca el rayo: la camara REAL del mapa.
  ///
  /// `_mapController.center` se actualiza con cada `onCameraMove` (por eso el
  /// mapa lleva `trackCameraPosition: true`). Los otros dos son solo respaldo
  /// para el primer frame, antes de que exista el controlador nativo.
  LatLng _centroActual() => _mapController.center ?? _centroMapa ?? _myLoc;

  /// Garantiza que la direccion de un punto este en el estado ANTES de abrir
  /// el BottomSheet. Si el geocodificador inverso aun no respondio, se espera
  /// aqui; si falla, se usa la coordenada para que el destino nunca quede vacio.
  Future<void> _ensureAddress(LatLng point, {required bool pickup}) async {
    final actual = pickup ? _pickupAddr : _dropoffAddr;
    if (actual != null && actual.trim().isNotEmpty) return;

    final key = '${point.latitude.toStringAsFixed(5)},'
        '${point.longitude.toStringAsFixed(5)}';
    final cached = _reverseCache[key];
    String label;
    if (cached != null && cached.trim().isNotEmpty) {
      label = cached;
    } else {
      final dir = await AddressService.de(point);
      label = dir.vacia ? 'Ubicación seleccionada en el mapa' : dir.texto;
      if (!dir.vacia) _reverseCache[key] = dir.texto;
    }
    if (!mounted) return;
    setState(() {
      if (pickup) {
        if (_pickup != null && _samePoint(_pickup!, point)) {
          _pickupAddr = label;
        }
      } else {
        if (_dropoff != null && _samePoint(_dropoff!, point)) {
          _dropoffAddr = label;
        }
      }
    });
  }

  Future<void> _resolveDefaultAddress() async {
    final addr = await AddressService.de(_myLoc);
    // Si mientras se resolvia el pasajero ya confirmo la recogida (o movio el
    // punto), esta respuesta es vieja: no puede pisar la direccion fijada.
    if (!mounted ||
        _pickupConfirmado ||
        _pickupTouched ||
        _pickup == null ||
        !_samePoint(_pickup!, _myLoc)) {
      return;
    }
    setState(() => _pickupAddr = addr.vacia ? null : addr.texto);
  }

  // ---------------- Selección por centro del mapa ----------------

  /// El mapa se ha movido: se reinicia la espera de 2 s.
  ///
  /// No se hace `setState` aquí: `onCameraMove` dispara decenas de veces por
  /// segundo y reconstruir el panel en cada fotograma arruinaría la fluidez.
  /// El panel se actualiza una sola vez, cuando llega la dirección.
  void _onMapaMovido() {
    if (_currentState != ClientState.selectingRoute) return;
    final centro = _centroActual();
    // Si el mapa ya no apunta al lugar fijado, su nombre deja de describir lo
    // que hay bajo el rayo: se vuelve a geocodificar como siempre.
    if (_poiFijado != null && !_enElMismoSitio(_poiFijado!, centro)) {
      _poiFijado = null;
      _poiNombre = null;
    }
    _centroTimer?.cancel();
    // Invalida cualquier geocodificación en vuelo: si el rayo se movió, la
    // respuesta de la posición anterior ya no vale y no debe cambiar el texto.
    _centroReq++;
    _centroTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) unawaited(_geocodificarCentro());
    });
  }

  /// La cámara se detuvo: solo pulso del rayo.
  ///
  /// Aquí NO se geocodifica. `onCameraIdle` llega en cuanto termina el gesto,
  /// así que pedir la dirección aquí cambiaría el texto aunque el pasajero
  /// acabe de moverse. La dirección se pide cuando de verdad han pasado 2 s
  /// sin mover (lo controla `_onMapaMovido`).
  void _onMapaQuieto() {
    _rayoKey.currentState?.pulso();
  }

  /// Texto del punto bajo el rayo.
  ///
  /// Prioridad: lugar fijado por el buscador (nombre + dirección) → POI
  /// dibujado en el mapa → dirección inversa → etiqueta del mapa (calle) →
  /// `null`. El rayo es quien elige; el toque no interviene.
  Future<String?> _resolverTextoCentro(LatLng centro) async {
    final fijado = _poiFijado;
    final nombre = (_poiNombre ?? '').trim();
    if (fijado != null && nombre.isNotEmpty && _enElMismoSitio(fijado, centro)) {
      // Se conserva el nombre del lugar y se le añade la direccion acotada al
      // barrio (o al municipio si no hay barrio).
      final dir = await AddressService.de(centro);
      final compuesto = _componerLugar(nombre, dir.texto);
      if (compuesto.isNotEmpty) return compuesto;
    }
    final mapa = await _mapController.nombresBajoElRayo();
    final poi = mapa.poi?.trim();
    if (poi != null && poi.isNotEmpty) return poi;
    final dir = await AddressService.de(centro);
    if (!dir.vacia) return dir.texto;
    final etiqueta = mapa.etiqueta?.trim();
    if (etiqueta != null && etiqueta.isNotEmpty) return etiqueta;
    return null;
  }

  /// "Nombre del lugar, dirección" sin repetir el nombre si ya está dentro.
  ///
  /// La comparación ignora acentos y mayúsculas: "Hotel Nacional" y
  /// "hotel nacional, calle 21..." no deben producir "Hotel Nacional, hotel
  /// nacional...".
  String _componerLugar(String nombre, String direccion) {
    final n = nombre.trim();
    final d = direccion.trim();
    if (n.isEmpty) return d;
    if (d.isEmpty) return n;
    final nd = _normalizarTexto(n);
    final dd = _normalizarTexto(d);
    if (dd == nd || dd.startsWith('$nd,') || dd.startsWith('$nd ')) return d;
    if (dd.contains(nd)) return d;
    return '$n, $d';
  }

  /// Minúsculas y sin acentos, solo para comparar textos.
  String _normalizarTexto(String texto) {
    const con = 'áàäâãéèëêíìïîóòöôõúùüûñç';
    const sin = 'aaaaaeeeeiiiiooooouuuunc';
    final sb = StringBuffer();
    for (final rune in texto.toLowerCase().runes) {
      final ch = String.fromCharCode(rune);
      final idx = con.indexOf(ch);
      sb.write(idx >= 0 ? sin[idx] : ch);
    }
    return sb.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Geocodifica el centro actual del mapa (donde apunta el rayo).
  Future<void> _geocodificarCentro() async {
    if (_currentState != ClientState.selectingRoute) return;
    final centro = _centroActual();
    // El resultado elegido en el buscador se respeta: geocodificar aquí lo
    // cambiaría por la calle y borraría el nombre del lugar.
    if (_poiFijado != null && _enElMismoSitio(_poiFijado!, centro)) {
      if (_buscandoCentro) setState(() => _buscandoCentro = false);
      return;
    }
    final req = ++_centroReq;
    if (!_buscandoCentro) setState(() => _buscandoCentro = true);

    // El rayo apunta al centro del mapa. Si ahí hay un POI dibujado ("Hotel
    // Nacional", "El Floridita"), ese es el nombre que se muestra. Fuera de La
    // Habana es la única forma de reconocer lugares que el geocodificador
    // inverso no indexa.
    final texto = await _resolverTextoCentro(centro);
    if (!mounted ||
        req != _centroReq ||
        _currentState != ClientState.selectingRoute) {
      return;
    }
    setState(() {
      _buscandoCentro = false;
      _centroMapa = centro;
      _centroAddr = texto ?? _sinDireccion;
      _centroError =
          texto == null ? 'No se pudo obtener la dirección exacta.' : null;
    });
  }

  /// Confirma el centro actual como punto de recogida y pasa a ubicar destino.
  ///
  /// La direccion se CONGELA aqui en `_pickupAddr`: el panel de destino, la
  /// solicitud del viaje y el selector de vehiculo leen siempre ese valor.
  Future<void> _confirmarRecogida() async {
    if (_currentState != ClientState.selectingRoute || _pickupConfirmado) {
      return;
    }
    _centroTimer?.cancel();
    final centro = _centroActual();

    // Si el panel ya muestra la direccion de ESTE centro, se congela tal cual:
    // no se vuelve a geocodificar (una respuesta nueva podria devolver otra
    // variante del nombre y parecer que la recogida "cambio sola").
    final mostrada = (_centroAddr ?? '').trim();
    final coincide = _centroMapa != null && _enElMismoSitio(_centroMapa!, centro);
    final poiPendiente = _poiFijado != null &&
        _enElMismoSitio(_poiFijado!, centro) &&
        (_poiNombre ?? '').trim().isNotEmpty;
    String texto;
    if (mostrada.isNotEmpty && coincide && !poiPendiente) {
      texto = mostrada;
    } else {
      setState(() {
        _buscandoCentro = true;
        _centroError = null;
      });
      final resuelto = await _resolverTextoCentro(centro);
      if (!mounted ||
          _currentState != ClientState.selectingRoute ||
          _pickupConfirmado) {
        return;
      }
      texto = resuelto ?? (mostrada.isNotEmpty ? mostrada : _sinDireccion);
    }

    setState(() {
      _buscandoCentro = false;
      _centroMapa = centro;
      _centroAddr = texto;
      _pickup = centro;
      _pickupAddr = texto; // CONGELADA: ya nadie la sobrescribe
      _pickupTouched = true;
      _pickupConfirmado = true;
      // El destino se elige desde cero, con el mismo centro como punto de
      // partida. No hay ruta ni pines que conservar.
      _dropoff = null;
      _dropoffAddr = null;
      _route = const [];
      _routeKm = null;
      _routeMin = null;
    });

    // Si se llego aqui con "Editar", se recupera el destino que ya estaba
    // ingresado y se centra el mapa en el para no perderlo.
    final destino = _destinoRecordado;
    final destinoAddr = _destinoAddrRecordado;
    _destinoRecordado = null;
    _destinoAddrRecordado = null;
    if (destino != null) {
      final direccion = destinoAddr ?? _sinDireccion;
      setState(() {
        _dropoff = destino;
        _dropoffAddr = direccion;
        _centroMapa = destino;
        _centroAddr = direccion;
        // El destino recordado conserva el nombre con el que se confirmó
        // (p. ej. un POI). Sin esto, el geocodificador en 2 s lo cambiaría por
        // la calle al volver de "Editar".
        _poiFijado =
            direccion.trim().isNotEmpty && direccion != _sinDireccion
                ? destino
                : null;
        _poiNombre = null;
      });
      _moveMapTo(destino, zoom: 16);
    }
  }

  /// Confirma el destino, traza la ruta por calles y abre el selector de
  /// vehículo. Solo se dibuja la línea: nunca pines de inicio/fin.
  Future<void> _confirmarDestino() async {
    if (_currentState != ClientState.selectingRoute || !_pickupConfirmado) {
      return;
    }
    final pickup = _pickup;
    if (pickup == null) return;
    _centroTimer?.cancel();
    final centro = _centroActual();

    // Nunca mandar a OSRM coordenadas invalidas ni el mismo punto dos veces:
    // eso devolvia 0.0 km y una ruta inexistente.
    if (!_coordValida(pickup) || !_coordValida(centro)) {
      _showError('Las coordenadas del viaje no son válidas.');
      return;
    }
    if (const Distance().as(LengthUnit.Meter, pickup, centro) < 10) {
      _showError(
          'El destino está demasiado cerca de la recogida. Mueve el mapa.');
      return;
    }

    setState(() {
      _buscandoCentro = true;
      _centroError = null;
      _routing = true;
      _route = const [];
      _routeKm = null;
      _routeMin = null;
    });
    String texto;
    final fijado = _poiFijado != null &&
        _enElMismoSitio(_poiFijado!, centro) &&
        (_centroAddr ?? '').trim().isNotEmpty;
    if (fijado && (_poiNombre ?? '').trim().isNotEmpty) {
      // Lugar del buscador: nombre + direccion acotada al barrio (o municipio).
      // `_resolverTextoCentro` compone ambas cosas y usa la caché si la
      // dirección ya se resolvió al elegir la sugerencia.
      final resuelto = await _resolverTextoCentro(centro);
      if (!mounted ||
          _currentState != ClientState.selectingRoute ||
          !_pickupConfirmado) {
        return;
      }
      texto = (resuelto ?? _centroAddr!).trim();
    } else if (fijado) {
      // POI/resultado del buscador bajo el rayo: se conserva su nombre.
      texto = _centroAddr!.trim();
    } else {
      final resuelto = await _resolverTextoCentro(centro);
      if (!mounted ||
          _currentState != ClientState.selectingRoute ||
          !_pickupConfirmado) {
        return;
      }
      texto = resuelto ?? _sinDireccion;
    }

    final req = ++_routeReq;
    final r = await OsrmService.route(pickup, centro);
    if (!mounted || req != _routeReq) return;

    // Sin geometria o con distancia 0 no hay viaje: se avisa y se queda en el
    // mapa para reintentar, en vez de abrir el selector con "0.0 km".
    if (r == null || r.points.length < 2 || r.distanceMeters <= 0) {
      setState(() {
        _buscandoCentro = false;
        _routing = false;
        _route = const [];
        _routeKm = null;
        _routeMin = null;
      });
      _showError(
          'No se pudo calcular la ruta. Revisa tu conexión e inténtalo de nuevo.');
      return;
    }

    setState(() {
      _buscandoCentro = false;
      _routing = false;
      _centroMapa = centro;
      _centroAddr = texto;
      _dropoff = centro;
      _dropoffAddr = texto; // CONGELADA para el panel y el selector
      _route = r.points;
      _routeKm = r.distanceKm;
      _routeMin = r.durationMinutes;
    });

    await _loadEstimate();
  }

  /// Vuelta a la fase de recogida desde el recap del destino.
  ///
  /// Conserva el punto de recogida ya confirmado y lo vuelve a poner bajo el
  /// rayo, en vez de dejar el centro en el destino. El destino que el pasajero
  /// ya tenia ingresado se guarda aparte (ver [_editarRecogida]) para
  /// restaurarlo al confirmar la recogida.
  void _volverARecogida({bool conservarDestino = false}) {
    if (_currentState != ClientState.selectingRoute || !_pickupConfirmado) {
      return;
    }
    _centroTimer?.cancel();
    _routeReq++; // invalida rutas/estimaciones en vuelo
    final pickup = _pickup;
    final pickupAddr = (_pickupAddr ?? '').trim();
    setState(() {
      _pickupConfirmado = false;
      if (pickup != null) {
        _pickup = pickup;
        _centroMapa = pickup;
      }
      _centroAddr = pickupAddr.isNotEmpty ? pickupAddr : null;
      _dropoff = null;
      _dropoffAddr = null;
      _route = const [];
      _routeKm = null;
      _routeMin = null;
      _routing = false;
      _buscandoCentro = false;
      _centroError = null;
      // El nombre confirmado de la recogida se conserva aunque venga de un POI.
      _poiFijado =
          pickup != null && pickupAddr.isNotEmpty && pickupAddr != _sinDireccion
              ? pickup
              : null;
      _poiNombre = null;
      // NO se pone `_pickupTouched = false`: el GPS no debe pisar el punto
      // del rayo ni por accidente.
      _pickupTouched = true;
    });
    if (!conservarDestino) {
      _destinoRecordado = null;
      _destinoAddrRecordado = null;
    }
    if (pickup != null) _moveMapTo(pickup, zoom: 16);
    if (pickupAddr.isEmpty) unawaited(_geocodificarCentro());
  }

  /// "Editar" del recap: guarda el destino actual y vuelve a la recogida.
  ///
  /// Solo guarda el destino si el centro esta realmente lejos de la recogida;
  /// al entrar en la fase de destino el centro sigue siendo la recogida y no
  /// tiene sentido recordar ese punto como destino.
  void _editarRecogida() {
    if (_currentState != ClientState.selectingRoute || !_pickupConfirmado) {
      return;
    }
    final pickup = _pickup;
    final candidato = _centroMapa ?? _dropoff;
    final vale = candidato != null &&
        (pickup == null ||
            const Distance().as(LengthUnit.Meter, pickup, candidato) >= 10);
    _destinoRecordado = vale ? candidato : null;
    final addr = (_centroAddr ?? _dropoffAddr ?? '').trim();
    _destinoAddrRecordado = vale && addr.isNotEmpty ? addr : null;

    _searchDebounce?.cancel();
    _searchController.clear();
    _searchFocus.unfocus();
    _cerrarOverlaySugerencias();
    setState(() {
      _suggestions = const [];
      _searching = false;
      _searchError = null;
      _searchHelp = null;
    });
    _volverARecogida(conservarDestino: true);
  }

  /// Muestra/actualiza la ventana flotante de sugerencias debajo del campo.
  ///
  /// No forma parte del `Column` del panel: es una entrada del Overlay, asi
  /// que aparece ENCIMA del contenido y no empuja ni tapa el TextField. La
  /// primera fila ("Usar mi ubicacion actual") se muestra siempre que el campo
  /// tenga el foco, aunque todavia no haya texto.
  void _actualizarOverlaySugerencias() {
    if (!mounted) return;
    if (!_searchFocus.hasFocus) {
      _cerrarOverlaySugerencias();
      return;
    }
    if (_suggestionsOverlay == null) {
      final overlay = Overlay.of(context, rootOverlay: true);
      _suggestionsOverlay = OverlayEntry(builder: _buildOverlaySugerencias);
      overlay.insert(_suggestionsOverlay!);
    } else {
      _suggestionsOverlay!.markNeedsBuild();
    }
  }

  void _cerrarOverlaySugerencias() {
    _suggestionsOverlay?.remove();
    _suggestionsOverlay = null;
  }

  void _onSearchFocusChanged() {
    if (!mounted) return;
    if (_searchFocus.hasFocus) {
      _actualizarOverlaySugerencias();
    } else {
      _cerrarOverlaySugerencias();
    }
  }

  /// Texto de estado que se pinta dentro del dropdown.
  String? get _estadoSugerencias {
    if (_searching) return 'Buscando direcciones...';
    if (_searchHelp != null) return _searchHelp;
    if (_searchError != null) return _searchError;
    return null;
  }

  /// Contenido de la ventana flotante: panel translucido con blur, primera
  /// fila de ubicacion actual y sugerencias apiladas.
  Widget _buildOverlaySugerencias(BuildContext context) {
    // El ancho se toma del propio buscador ya medido (`leaderSize`) y no del
    // callback de layout: asi el desplegable siempre coincide con la caja
    // blanca y no se desborda hacia el borde derecho si el callback llega
    // tarde o con el ancho anterior.
    final anchoBuscador = _searchLink.leaderSize?.width ?? _searchFieldWidth;
    return CompositedTransformFollower(
      link: _searchLink,
      showWhenUnlinked: false,
      targetAnchor: Alignment.bottomLeft,
      followerAnchor: Alignment.topLeft,
      offset: const Offset(0, 6),
      // El dropdown vive en el Overlay raiz, asi que para el TextField del
      // buscador es "fuera". Sin este grupo, `onTapOutside` quitaba el foco en
      // el pointer-down y el overlay se eliminaba antes del tap-up: la fila
      // desaparecia sin ejecutar la seleccion ("el buscador no responde").
      child: TextFieldTapRegion(
        child: SizedBox(
          width: anchoBuscador,
          child: SuggestionsDropdown(
            suggestions: _suggestions,
            status: _estadoSugerencias,
            onUseMyLocation: _usarUbicacionDesdeDropdown,
            onSelect: _onSuggestionSelected,
          ),
        ),
      ),
    );
  }

  /// "Usar mi ubicacion actual" del dropdown: cierra el teclado y delega en la
  /// misma accion que el FAB (permiso + GPS + centro del mapa).
  void _usarUbicacionDesdeDropdown() {
    _searchFocus.unfocus();
    _cerrarOverlaySugerencias();
    unawaited(_useMyLocation());
  }

  void _onSearchChanged(String text) {
    _searchDebounce?.cancel();
    // NO se reasigna `_searchController.text` aqui: el propio TextField ya
    // aplica el texto y su cursor. Reasignarlo colapsa la seleccion al final,
    // que es el bug del cursor al borrar en el medio.
    final trimmed = text.trim();

    // 1) Limpiar siempre: nada de sugerencias "fantasmas" de una busqueda previa.
    setState(() {
      _suggestions = const [];
      _searching = false;
      _searchError = null;
      _searchHelp = null;
    });
    _actualizarOverlaySugerencias();

    if (trimmed.length < 3) return;

    // 2) "entre" incompleto: no se llama al backend, se pide completar.
    if (_tieneEntreIncompleto(trimmed)) {
      setState(() {
        _searchHelp = 'Completa la dirección: calle A entre calle B y calle C';
      });
      return;
    }

    setState(() => _searching = true);
    _searchDebounce = Timer(const Duration(milliseconds: 450), () async {
      try {
        final results = await GeocodeService.search(trimmed, near: _myLoc);
        if (!mounted || _searchController.text.trim() != trimmed) return;
        setState(() {
          _suggestions = results;
          _searching = false;
          _searchError = null;
          if (results.isEmpty) {
            _searchError = 'Dirección no encontrada';
          }
        });
        _actualizarOverlaySugerencias();
      } catch (_) {
        // 3) Fallo de red: mensaje rojo, el buscador no se queda congelado.
        if (!mounted || _searchController.text.trim() != trimmed) return;
        setState(() {
          _suggestions = const [];
          _searching = false;
          _searchError = 'Error de conexión. Intenta de nuevo';
        });
        _actualizarOverlaySugerencias();
      }
    });
  }

  /// True si la direccion usa "entre" pero todavia no trae las dos calles.
  bool _tieneEntreIncompleto(String texto) {
    final partes = texto.split(RegExp(r'\s+'));
    final idx = partes.indexWhere(
        (p) => p.toLowerCase().replaceAll('[^a-z]', '') == 'entre');
    if (idx == -1) return false;
    if (idx == 0) return true;
    final resto = partes.sublist(idx + 1).join(' ').trim();
    if (resto.isEmpty) return true;
    final tieneY = RegExp(r'\by\b', caseSensitive: false).hasMatch(resto) ||
        RegExp(r'\be\b', caseSensitive: false).hasMatch(resto);
    final palabras = resto.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    return !tieneY || palabras < 3;
  }

  void _onSuggestionSelected(GeoPlace place) {
    _searchDebounce?.cancel();
    _cerrarOverlaySugerencias();
    _searchController.clear();
    FocusScope.of(context).unfocus();
    final nombre = (place.shortLabel ?? place.displayName).trim();
    setState(() {
      _suggestions = const [];
      _searching = false;
      _searchError = null;
      _searchHelp = null;
      // El rayo geocodificará este punto en cuanto el mapa se detenga.
      _centroMapa = place.point;
      _centroAddr = nombre.isNotEmpty ? nombre : place.displayName;
      _centroError = null;
      // El resultado elegido manda: no se reemplaza por la calle que devuelva
      // el geocodificador inverso (era lo que borraba "Hotel Habana Libre").
      _poiFijado = place.point;
      _poiNombre = nombre.isNotEmpty ? nombre : null;
    });
    _moveMapTo(place.point, zoom: 16);
    _onMapaMovido();
    // Completa "Nombre, calle, barrio" (o municipio) sin perder el nombre del
    // lugar. Se hace aparte para que el panel muestre el nombre al instante.
    if (_poiNombre != null) {
      unawaited(_completarDireccionDelLugar(place.point, _poiNombre!));
    }
  }

  /// Añade la dirección completa al nombre elegido en el buscador.
  ///
  /// El resultado puede llegar después de que el pasajero confirme: por eso
  /// [_resolverTextoCentro] sabe recomponer el texto de un lugar fijado y
  /// [_confirmarRecogida]/[_confirmarDestino] lo esperan cuando hace falta.
  Future<void> _completarDireccionDelLugar(LatLng punto, String nombre) async {
    final dir = await AddressService.de(punto);
    if (!mounted || dir.vacia || _currentState != ClientState.selectingRoute) {
      return;
    }
    final fijado = _poiFijado;
    if (fijado == null || !_enElMismoSitio(fijado, punto)) return;
    if ((_poiNombre ?? '') != nombre) return;
    final texto = _componerLugar(nombre, dir.texto);
    if (texto.isEmpty) return;
    setState(() {
      _centroMapa = punto;
      _centroAddr = texto;
      _centroError = null;
    });
  }

  /// Boton "X" del buscador: limpia el texto y deja el dropdown abierto con la
  /// fila de ubicacion actual.
  void _limpiarBusqueda() {
    _searchDebounce?.cancel();
    _searchController.clear();
    setState(() {
      _suggestions = const [];
      _searching = false;
      _searchError = null;
      _searchHelp = null;
    });
    _searchFocus.requestFocus();
    _actualizarOverlaySugerencias();
  }

  double? get _estimatedFare => _backendFare;

  Future<void> _loadCortesia() async {
    final minutos = await widget.api.fetchCortesiaMinutos();
    if (!mounted || minutos == null) return;
    setState(() => _cortesiaMin = minutos);
  }

  Future<void> _loadEstimate() async {
    final pickup = _pickup;
    final dropoff = _dropoff;
    if (pickup == null || dropoff == null) return;
    // Solo cargar estimación si estamos en Paso 1
    if (_currentState != ClientState.selectingRoute) return;
    if (!_coordValida(pickup) || !_coordValida(dropoff)) {
      _showError('Las coordenadas del viaje no son válidas.');
      return;
    }
    // Origen y destino deben ser puntos distintos: con el mismo punto el
    // backend devuelve una tarifa minima y el mapa una ruta de 0.0 km.
    if (const Distance().as(LengthUnit.Meter, pickup, dropoff) < 10) {
      _showError('El destino está demasiado cerca de la recogida.');
      return;
    }

    // FIX: el destino debe estar escrito en el estado ANTES de abrir el panel.
    // Si el usuario tocó el mapa, el geocodificador inverso puede seguir en
    // vuelo; sin esta espera el BottomSheet recibía null y mostraba "Destino"
    // en blanco al cancelar y pedir un viaje nuevo.
    await _ensureAddress(pickup, pickup: true);
    await _ensureAddress(dropoff, pickup: false);
    if (!mounted || _currentState != ClientState.selectingRoute) return;

    final req = ++_estReq;
    setState(() => _estFareBusy = true);
    try {
      final res = await widget.api.estimateAll(
        requestLat: pickup.latitude,
        requestLng: pickup.longitude,
        dropoffLat: dropoff.latitude,
        dropoffLng: dropoff.longitude,
        clientId: widget.clientId,
      );
      if (!mounted || req != _estReq) return;
      final vehiclesList = (res['vehicles'] as List)
          .map((v) => VehicleOption.fromApi(Map<String, dynamic>.from(v as Map)))
          .toList();
      if (vehiclesList.isEmpty) {
        setState(() {
          _estFareBusy = false;
          _estFareError = true;
        });
        _showError('No hay vehículos disponibles en este momento.');
        return;
      }
      // Saldo real de la billetera y recargo vigente: el selector de pago los
      // necesita para avisar antes de pedir el viaje.
      final tasaRecargo =
          (res['recargo_transferencia'] as num?)?.toDouble() ?? 0.10;
      double saldo = _walletBalance;
      try {
        final fondo = await widget.api.getClientFondo(widget.clientId);
        saldo = (fondo['fondo'] as num?)?.toDouble() ?? saldo;
      } catch (_) {
        // Sin conexion se conserva el ultimo saldo conocido; el backend
        // vuelve a validar al crear el viaje.
      }
      if (!mounted || req != _estReq) return;

      // Transición a Paso 2: cambiar estado Y abrir panel en un solo setState
      setState(() {
        _currentState = ClientState.selectingVehicle;
        _estFareBusy = false;
        _estFareError = false;
        _vehicles = vehiclesList;
        _etaText = res['eta_text'] as String? ?? '--';
        _paymentMethod = res['payment_method'] as String? ?? 'Efectivo';
        _transferSurchargeRate = tasaRecargo;
        _walletBalance = saldo;
        _selectedVehicle = vehiclesList.first;
      });
      // Abrir el panel DESPUÉS del setState (necesita _vehicles poblado)
      _showVehicleSelector();
    } catch (_) {
      if (!mounted || req != _estReq) return;
      setState(() {
        _estFareBusy = false;
        _estFareError = true;
      });
      _showError('No se pudo calcular la tarifa. Inténtalo de nuevo.');
    }
  }

  void _showVehicleSelector() {
    // Solo abrir si estamos en el estado correcto y hay vehículos
    if (_currentState != ClientState.selectingVehicle) return;
    if (_vehicles.isEmpty || _selectedVehicle == null) return;

    final initialIndex = _vehicles.indexWhere(
        (v) => v.type == _selectedVehicle?.type);

    showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      isDismissible: true,
      enableDrag: false,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _VehicleSelectorStateful(
        pickupAddress: (_pickupAddr ?? '').trim().isNotEmpty
            ? _pickupAddr!
            : _sinDireccion,
        dropoffAddress: (_dropoffAddr ?? '').trim().isNotEmpty
            ? _dropoffAddr!
            : _sinDireccion,
        distanceKm: _routeKm ?? 0,
        durationMin: _routeMin ?? 0,
        etaText: _etaText ?? '--',
        paymentMethod: _paymentMethod,
        walletBalance: _walletBalance,
        promoBalance: _promoBalance,
        promoActive: _promoActive,
        transferSurchargeRate: _transferSurchargeRate,
        vehicles: _vehicles,
        initialSelectedIndex: initialIndex < 0 ? 0 : initialIndex,
        numPasajes: _numPasajes,
        equipaje: _equipaje,
        mascota: _mascota,
        onPasajerosChanged: (v) => setState(() => _numPasajes = v),
        onEquipajeChanged: (v) => setState(() => _equipaje = v),
        onMascotaChanged: (v) => setState(() => _mascota = v),
        onConfirm: (selectedIndex, paymentMethod) {
          setState(() {
            _selectedVehicle = _vehicles[selectedIndex];
            _paymentMethod = paymentMethod;
          });
          Navigator.of(ctx).pop(true);
          _requestTrip();
        },
        onBack: () {
          Navigator.of(ctx).pop(false);
        },
        isLoading: _loading,
        onOpen: () {},
        onClose: () {},
      ),
    ).then((confirmed) {
      if (!mounted) return;
      if (confirmed == true) return; // Confirmó → _requestTrip maneja el estado
      // El usuario cerró el panel sin confirmar → volver a Paso 1
      _resetTripState();
    });
  }

  /// Recupera el viaje activo o el recibo pendiente al abrir el home o volver
  /// del segundo plano. Si no hay red usa el snapshot local; si el cliente
  /// cerro la pantalla sin conexion no lo reabre a la fuerza.
  Future<void> _restaurarViajeActivo() async {
    if (_viajeEnPantalla) return;
    final cache = await ActiveTripStore.leer();
    Map<String, dynamic>? elegido;

    if (cache != null && cache['cliente_cerro_local'] == true) {
      // El pasajero salio de la pantalla sin conexion. Al volver la red se
      // intenta sincronizar: si el chofer ya cerro, se abre el recibo; si el
      // viaje sigue vivo (o no hay red), se ofrece recuperarlo con un aviso.
      final tid = cache['trip_id']?.toString() ?? '';
      try {
        final lista = await widget.api.getTripsByClient(
            widget.clientId, limit: 5);
        final vivos = lista
            .where((t) => ActiveTripStore.esVivo(t.status))
            .toList();
        if (vivos.isEmpty && tid.isNotEmpty) {
          final raw = await widget.api.getTripRaw(tid);
          final estado = raw['status']?.toString() ?? '';
          if (estado == 'completed' || estado == 'cancelled' ||
              estado == 'expired') {
            ActiveTripStore.guardar(raw);
            if (estado == 'completed') {
              await _abrirViajeRestaurado(raw);
            } else {
              await ActiveTripStore.limpiar();
            }
            return;
          }
        }
        if (vivos.isNotEmpty) {
          final raw = await widget.api.getTripRaw(vivos.first.tripId);
          await ActiveTripStore.guardar(raw);
          cache['trip_id'] = raw['trip_id'];
          cache['status'] = raw['status'];
        }
      } catch (_) {}
      if (!mounted) return;
      if (tid.isNotEmpty && ActiveTripStore.esVivo(
          cache['status']?.toString() ?? '')) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Tienes un viaje en curso sin confirmar'),
            duration: const Duration(seconds: 8),
            action: SnackBarAction(
              label: 'Ver viaje',
              onPressed: () => _abrirViajeRestaurado(cache),
            ),
          ),
        );
      }
      return;
    }

    if (cache != null) {
      final statusCache = cache['status']?.toString() ?? '';
      if (ActiveTripStore.esVivo(statusCache) || statusCache == 'completed') {
        elegido = cache;
      }
    }

    try {
      final lista = await widget.api.getTripsByClient(
          widget.clientId, limit: 5);
      final vivos = lista
          .where((t) => ActiveTripStore.esVivo(t.status))
          .toList();
      if (vivos.isNotEmpty) {
        final raw = await widget.api.getTripRaw(vivos.first.tripId);
        elegido = raw;
      } else if (elegido != null &&
          ActiveTripStore.esVivo(elegido['status']?.toString() ?? '')) {
        final tid = elegido['trip_id']?.toString() ?? '';
        if (tid.isNotEmpty) {
          try {
            elegido = await widget.api.getTripRaw(tid);
          } catch (_) {
            // Sin red: se conserva el snapshot local para abrirlo tal cual.
          }
        }
      }
    } catch (_) {
      // Sin conexion: se usa el snapshot local si existe.
    }

    if (elegido == null || !mounted || _viajeEnPantalla) return;
    final tid = elegido['trip_id']?.toString() ?? '';
    if (tid.isEmpty) return;
    if (!ActiveTripStore.esVivo(elegido['status']?.toString() ?? '') &&
        elegido['status']?.toString() != 'completed') {
      await ActiveTripStore.limpiar();
      return;
    }
    await _abrirViajeRestaurado(elegido);
  }

  Future<void> _abrirViajeRestaurado(Map<String, dynamic> raw) async {
    if (_viajeEnPantalla || !mounted) return;
    final tripId = raw['trip_id']?.toString() ?? '';
    if (tripId.isEmpty) return;
    _viajeEnPantalla = true;
    UpdateService.instance.viajeActivo = true;
    await ActiveTripStore.guardar(raw);
    if (!mounted) {
      _viajeEnPantalla = false;
      UpdateService.instance.viajeActivo = false;
      return;
    }
    final estimate =
        double.tryParse(raw['precio_estimado']?.toString() ?? '') ?? 0.0;
    final result = await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TripScreen(
        api: widget.api,
        clientId: widget.clientId,
        tripId: tripId,
        initialEstimate: estimate,
        initialTripJson: raw,
      ),
    ));
    _viajeEnPantalla = false;
    UpdateService.instance.viajeActivo = false;
    if (!mounted) return;
    if (result == 'cancelled' || result == 'completed' || result == null) {
      _resetTripState();
    }
    unawaited(_revisarActualizacion());
  }

  Future<void> _requestTrip({bool isRetry = false}) async {
    final pickup = _pickup;
    final dropoff = _dropoff;
    if (pickup == null || dropoff == null) {
      _showError('Define recogida y destino en el mapa');
      _resetTripState();
      return;
    }
    if (_selectedVehicle == null) {
      _showError('Selecciona un tipo de vehículo');
      _resetTripState();
      return;
    }
    // Transición a estado de carga
    setState(() {
      _currentState = ClientState.waitingForDriver;
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.api.createTrip(
        clientId: widget.clientId,
        requestLat: pickup.latitude,
        requestLng: pickup.longitude,
        dropoffLat: dropoff.latitude,
        dropoffLng: dropoff.longitude,
        vehicleType: _selectedVehicle!.type,
        numPasajes: _numPasajes,
        equipaje: _equipaje,
        mascota: _mascota,
        requestAddress: _pickupAddr ?? _sinDireccion,
        dropoffAddress: _dropoffAddr ?? _sinDireccion,
        paymentMethod: _paymentMethod,
        isRetry: isRetry,
      );
      final tripId = (res['trip_id'] ?? '').toString();
      if (tripId.isEmpty) throw ApiException('No se recibió el trip_id');
      if (!mounted) return;
      // Mientras TripScreen este abierta hay viaje activo: la actualizacion
      // obligatoria no puede interrumpirlo.
      _viajeEnPantalla = true;
      UpdateService.instance.viajeActivo = true;
      // Navegar a TripScreen
      final result = await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => TripScreen(
          api: widget.api,
          clientId: widget.clientId,
          tripId: tripId,
          initialEstimate: (res['precio_estimado'] ?? 0).toDouble(),
        ),
      ));
      _viajeEnPantalla = false;
      UpdateService.instance.viajeActivo = false;
      if (result == 'retry' && mounted) {
        // El viaje expiro sin chofer y el pasajero pulso "Volver a pedir
        // viaje". NO se resetea el estado: _requestTrip reutiliza _pickup,
        // _dropoff, _selectedVehicle y el resto de preferencias, crea un
        // viaje nuevo en `requested` y vuelve a abrir el radar. Se manda
        // `is_retry: true` para que el backend aplique el recargo del 10 %.
        await _requestTrip(isRetry: true);
        return;
      }
      // Si el pasajero cerro el recibo (o el viaje fue cancelado), volver al
      // paso 1. En `completed` el reset ocurre SOLO aqui: la pantalla del
      // recibo se queda abierta hasta que el usuario pulse "Finalizar".
      // `null` significa que TripScreen se cerro sin resultado (X o atras del
      // sistema): tambien hay que limpiar, o la pantalla de destino se queda
      // mostrando "Solicitando viaje..." con la tarifa vacia.
      if (result == 'cancelled' ||
          result == 'completed' ||
          result == null) {
        if (mounted) _resetTripState();
      }
      // El viaje termino: si habia un APK obligatorio pendiente, se avisa
      // ahora (nunca durante el viaje).
      if (mounted) unawaited(_revisarActualizacion());
    } catch (e) {
      _viajeEnPantalla = false;
      UpdateService.instance.viajeActivo = false;
      if (!mounted) return;
      _showError('$e');
      _resetTripState();
      unawaited(_revisarActualizacion());
    }
  }

  /// Consulta la version al backend y, si toca, muestra el aviso bloqueante.
  ///
  /// Un parche se descarga en segundo plano. El dialogo de APK solo aparece
  /// si NO hay viaje activo; si lo hay, queda pendiente para el final.
  Future<void> _revisarActualizacion() async {
    final update = UpdateService.instance;
    update.viajeActivo = _viajeEnPantalla;
    await update.revisar();
    if (!mounted) return;
    if (update.hayActualizacionPendiente) {
      final hoy = DateTime.now();
      final day = '${hoy.year}-${hoy.month.toString().padLeft(2, '0')}-${hoy.day.toString().padLeft(2, '0')}';
      unawaited(_pushLocalNotif(
        id: 'client_update_$day',
        type: 'update',
        title: 'Actualizacion disponible',
        body: 'Hay una nueva version de RapiTaxi. Actualizala para tener lo ultimo.',
        once: true,
      ));
    }
    await update.mostrarSiHaceFalta(context);
  }

  /// El access y el refresh ya no sirven: se vuelve al Login sin dialogo.
  ///
  /// Los tokens los borra `ApiClient` antes de llamar aqui.
  String _formatearFechaPromo(String iso) {
    try {
      return formatearHoraCuba(iso);
    } catch (_) {
      return iso;
    }
  }

  Future<void> _mostrarMensajePromo() async {
    if (!mounted) return;
    final monto = widget.profile.saldoPromocional;
    final expira = widget.profile.fechaExpiracionPromocional;
    final hoy = DateTime.now();
    final day = '${hoy.year}-${hoy.month.toString().padLeft(2, '0')}-${hoy.day.toString().padLeft(2, '0')}';
    unawaited(_pushLocalNotif(
      id: 'client_promo_$day',
      type: 'promo',
      title: 'Promocion disponible',
      body: 'Tienes una promocion disponible hoy. Revisa y aprovechala.',
      once: true,
    ));
    // El titulo lo define el panel web al lanzar la campana. Solo se cae al
    // texto de siempre si el backend todavia no manda `titulo_promo`.
    final tituloBackend = widget.profile.tituloPromo?.trim();
    final titulo = (tituloBackend == null || tituloBackend.isEmpty)
        ? '¡Hoy es sábado y el cuerpo lo sabe! 🕺'
        : tituloBackend;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(titulo),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                'RapiTaxi te regala saldo en tu billetera para tus viajes.'),
            const SizedBox(height: 8),
            Text('Saldo promocional: ${monto.toStringAsFixed(2)} CUP',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            if (expira != null) ...[
              const SizedBox(height: 4),
              Text('Válido hasta: ${_formatearFechaPromo(expira)}'),
            ],
            const SizedBox(height: 8),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Entendido'),
          ),
        ],
      ),
    );
  }

  void _sesionExpirada() {
    if (!mounted) return;
    Navigator.of(context).pushNamedAndRemoveUntil('/', (r) => false);
  }

  Future<void> _logout() async {
    final prefs = await SharedPreferences.getInstance();
    await TokenStore.instance.limpiar();
    await prefs.remove('client_id');
    widget.api.token = null;
    if (!mounted) return;
    Navigator.of(context).pushNamedAndRemoveUntil('/', (r) => false);
  }

  Future<void> _confirmDeleteAccount() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('¿Borrar cuenta?'),
        content: const Text(
          'Esta acción eliminará permanentemente tu cuenta y todos tus datos. '
          'Esta acción no se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Borrar cuenta'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      try {
        await widget.api.deleteAccount();
        if (!mounted) return;
        // Cerrar la sesion COMPLETA: el access/refresh viven en el almacen
        // seguro (flutter_secure_storage), no en SharedPreferences. Si no se
        // limpian, al abrir la app el auto-login intentaba renovar la sesion
        // de la cuenta ya borrada y parecia que no se borro nada.
        await TokenStore.instance.limpiar();
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('client_id');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Cuenta eliminada')),
        );
        Navigator.of(context).pushNamedAndRemoveUntil('/', (r) => false);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            // Legible: el backend responde "Tienes un viaje en curso..." y
            // demas; sin el sufijo tecnico "(HTTP 409)".
            content: Text('No se pudo eliminar: '
                '$e'.replaceAll(RegExp(r'\s*\(HTTP \d+\)$'), '')),
          ),
        );
      }
    }
  }

  void _showError(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: Theme.of(context).colorScheme.error,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // Los botones flotantes NO pueden arrancar en el borde fisico: la app
    // dibuja edge-to-edge y la barra de estado se come el primer centimetro.
    // Con el inset real quedan debajo de la hora/bateria y clickeables (asi
    // lo hace la app del chofer).
    final topPad = MediaQuery.of(context).padding.top;
    final enSeleccion = _currentState == ClientState.selectingRoute;
    final enRecogida = !_pickupConfirmado;

    return Scaffold(
      key: _scaffoldKey,
      drawer: _buildDrawer(),
      // El scrim casi transparente: el vidrio del menu ya difumina el mapa y
      // el resto de la pantalla debe seguir viendose, como en el diseno.
      drawerScrimColor: Colors.transparent,
      body: Stack(
        children: [
          MapBackground(
            child: ClientMapView(
              controller: _mapController,
              initialCenter: _myLoc,
              initialZoom: ApiConfig.defaultZoom,
              minZoom: ApiConfig.minZoom.toDouble(),
              maxZoom: ApiConfig.maxZoom.toDouble(),
              route: _route,
              // Sin pines de origen/destino ni recta provisional: durante la
              // selección solo existe el rayo central, y tras confirmar el
              // destino solo la línea azul de la ruta.
              routeColor: const Color(0xFF007AFF),
              routeHaloColor: const Color(0xE6FFFFFF),
              routeWidth: 4,
              pins: [
                // Punto azul de "mi ubicacion" (GPS). Es pequeno a proposito:
                // antes media 40 px + halo de 70 px y se confundia con un
                // circulo de carga atascado en el centro del mapa.
                MapPin(
                  _myLoc,
                  color: const Color(0xFF007AFF),
                  radius: 7,
                  haloRadius: 16,
                  haloColor: const Color(0x2E007AFF),
                ),
              ],
              // Cada movimiento reinicia la espera de 2 s; al detenerse, el rayo
              // hace un pulso (ver `_onMapaMovido` / `_onMapaQuieto`).
              onCameraMove: _onMapaMovido,
              onCameraIdle: _onMapaQuieto,
            ),
          ),
          // Rayo flotante mientras se elige el punto: la punta marca el
          // centro del mapa y flota suavemente (ver `PositionMarker`).
          if (enSeleccion) PositionMarker(key: _rayoKey),
          if (_error != null)
            Positioned(
              top: topPad + (enSeleccion ? 58 : 64),
              left: 8,
              right: 8,
              child: Material(
                color: scheme.errorContainer,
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
                          child: Text(_error!,
                              maxLines: 2, overflow: TextOverflow.ellipsis),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (enSeleccion) ...[
            // Fase de recogida/destino: barra flotante nueva, hoja compacta y
            // FAB de localizacion. El resto de pantallas conserva el layout
            // anterior intacto.
            Positioned(
              top: topPad + 8,
              left: 8,
              right: 8,
              child: PickerTopBar(
                controller: _searchController,
                focusNode: _searchFocus,
                placeholder: enRecogida
                    ? 'Buscar la calle de recogida...'
                    : 'Buscar la calle del destino...',
                onChanged: _onSearchChanged,
                onClear: _limpiarBusqueda,
                searching: _searching,
                onLogo: () => _scaffoldKey.currentState?.openDrawer(),
                onBell: _showNotifications,
                hasUnreadNotifications: _unreadNotifs > 0,
                searchLink: _searchLink,
                onSearchWidth: (w) => _searchFieldWidth = w,
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 16, bottom: 12),
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: LocateFab(
                        onTap: _useMyLocation,
                      ),
                    ),
                  ),
                  _buildConfirmSheet(),
                ],
              ),
            ),
          ] else ...[
            Positioned(
              top: topPad + 8,
              left: 8,
              child: RoundIconButton(
                icon: Icons.menu_rounded,
                tooltip: 'Menú',
                onTap: () => _scaffoldKey.currentState?.openDrawer(),
              ),
            ),
            Positioned(
              top: topPad + 8,
              right: 8,
              child: Row(
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      RoundIconButton(
                        icon: Icons.notifications_none_rounded,
                        tooltip: 'Notificaciones',
                        onTap: _showNotifications,
                      ),
                      if (_unreadNotifs > 0)
                        const Positioned(
                          right: 6,
                          top: 6,
                          child: IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Color(0xFFD62828),
                                shape: BoxShape.circle,
                              ),
                              child: SizedBox(width: 10, height: 10),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(width: 8),
                  RoundIconButton(
                    icon: _gpsState == LocationPermissionState.granted
                        ? Icons.my_location_rounded
                        : Icons.location_disabled_rounded,
                    tooltip: _gpsState == LocationPermissionState.granted
                        ? 'Mi ubicación'
                        : 'Activar GPS',
                    // Recentra en la posicion real y la usa como recogida. La
                    // funcion pide el permiso si falta, asi que siempre responde.
                    onTap: _useMyLocation,
                  ),
                ],
              ),
            ),
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: _buildBottomPanel(),
            ),
          ],
        ],
      ),
    );
  }

  /// Hoja inferior compacta de la fase de recogida/destino.
  ///
  /// Solo pinta direccion, recap de la recogida (cuando ya esta confirmada) y
  /// el CTA. La logica de confirmar, editar y volver sigue viviendo en la
  /// pantalla; este widget no la duplica.
  Widget _buildConfirmSheet() {
    final enRecogida = !_pickupConfirmado;
    final direccion = (_centroAddr ?? '').trim();
    final recogida = (_pickupAddr ?? '').trim();

    return ConfirmSheet(
      title: enRecogida ? 'Ubica tu recogida' : 'Ubica tu destino',
      address: direccion.isEmpty ? null : direccion,
      emptyLabel: 'Mueve el mapa para elegir el punto',
      loading: _buscandoCentro,
      ctaLabel: enRecogida ? 'Confirmar recogida' : 'Confirmar destino',
      onConfirm: _buscandoCentro
          ? null
          : (enRecogida ? _confirmarRecogida : _confirmarDestino),
      ctaLoading: !enRecogida && (_routing || _estFareBusy),
      recapAddress: !enRecogida && recogida.isNotEmpty ? recogida : null,
      onEdit: !enRecogida ? _editarRecogida : null,
      bottomInset: MediaQuery.of(context).padding.bottom,
    );
  }

  final NotificationStore _notifStore = NotificationStore.instance;
  int _unreadNotifs = 0;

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

  /// Clave de SharedPreferences donde se guarda la última lista de tarifas.
  static const String _tarifasCacheKey = 'cache_tarifas';

  /// Carga las tarifas desde el backend y las cachea en disco.
  ///
  /// Si no hay red, usa la última lista cacheada para que el dropdown nunca se
  /// quede vacío (y nunca ofrezca un tipo de vehículo inexistente).
  //
  // el campo `_tarifas` se elimino: se asignaba y nunca se leia; las tarifas
  // fluyen por el parametro de `_vehicleTypeMarcado`. Si algun dia se necesita
  // en pantalla, se re-deriva del cache `_tarifasCacheKey`.
  Future<void> _loadTarifas() async {
    try {
      final tarifas = await widget.api.getTariffs();
      if (!mounted) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _tarifasCacheKey,
        jsonEncode(tarifas.map((t) => t.toJson()).toList()),
      );
      setState(() {
        _vehicleType = _vehicleTypeMarcado(tarifas);
      });
      unawaited(_loadCortesia());
    } catch (_) {
      if (!mounted) return;
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString(_tarifasCacheKey);
      List<Tariff>? tarifas;
      if (cached != null) {
        try {
          final list = (jsonDecode(cached) as List<dynamic>)
              .whereType<Map<String, dynamic>>()
              .map(Tariff.fromJson)
              .toList();
          if (list.isNotEmpty) tarifas = list;
        } catch (_) {}
      }
      if (!mounted) return;
      if (tarifas != null) {
        // variables locales para que el analyzer promocione el null dentro
        // del closure de `setState` (una variable mutable no se promueve).
        final lista = tarifas;
        setState(() {
          _vehicleType = _vehicleTypeMarcado(lista);
        });
      }
    }
  }

  /// Devuelve el tipo marcado si sigue existiendo en el backend; si no, el
  /// primero de la lista (o '' si la lista está vacía).
  String _vehicleTypeMarcado(List<Tariff> tarifas) {
    if (tarifas.isEmpty) return '';
    final conocidos = tarifas.map((t) => t.vehicleType).toSet();
    return conocidos.contains(_vehicleType)
        ? _vehicleType
        : tarifas.first.vehicleType;
  }

  /// Tipos de vehículo disponibles, tal y como los publica el backend.
  Widget _buildRouteStats(ColorScheme scheme) {
    final fare = _estimatedFare;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
      Row(
      children: [
        Expanded(
          child: _statTile(
            scheme,
            Icons.route_outlined,
            'Distancia',
            _routing ? '...' : '${_routeKm?.toStringAsFixed(1) ?? '--'} km',
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _statTile(
            scheme,
            Icons.timer_outlined,
            'Tiempo',
            _routing ? '...' : '${_routeMin?.ceil() ?? '--'} min',
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _statTile(
            scheme,
            Icons.payments_outlined,
            'Tarifa est.',
            _estFareBusy
                ? '...'
                : (fare != null
                    ? '${fare.toStringAsFixed(0)} CUP'
                    : (_estFareError ? 'Error' : '--')),
          ),
        ),
      ],
      ),
      _botonDetalle,
      _panelDetalle,
      ],
    );
  }

  /// El botón de desglose. Va aparte porque solo tiene sentido cuando hay
  /// desglose que enseñar.
  Widget get _botonDetalle {
    if (_detalleFare == null) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.centerRight,
      child: TextButton.icon(
        onPressed: () =>
            setState(() => _verDetalle = !_verDetalle),
        icon: Icon(_verDetalle ? Icons.expand_less : Icons.expand_more,
            size: 18),
        label: Text(_verDetalle ? 'Ocultar desglose' : 'Ver desglose',
            style: const TextStyle(fontSize: 12)),
      ),
    );
  }

  /// Detalle de la tarifa, si el botón lo tiene abierto.
  Widget get _panelDetalle =>
      _verDetalle ? _detalleTarifa() : const SizedBox.shrink();

  /// Explica por que la tarifa estimada es la que es.
  ///
  /// Con el coeficiente por distancia el precio ya no es "base + km + tiempo" a
  /// ojos del pasajero, y un número que no se explica parece un error. Se
  /// despieza en las tres partes de verdad, sin inventar nada: los datos salen
  /// del backend en el breakdown de la estimación.
  Widget _detalleTarifa() {
    if (_detalleFare == null) return const SizedBox.shrink();
    final d = _detalleFare!;
    final base = (d['base_fare'] as num?)?.toDouble();
    final coef = (d['coeficiente'] as num?)?.toDouble();
    final km = (d['distance_fare'] as num?)?.toDouble();
    final tiempo = (d['time_fare'] as num?)?.toDouble();
    final ahorro = (d['ahorro_por_coeficiente'] as num?)?.toDouble();
    if (base == null || coef == null || km == null || tiempo == null) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F5F7),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _lineaDetalle('Tarifa base', '${base.toStringAsFixed(0)} CUP'),
          _lineaDetalle(
              'Kilometraje (x${coef.toStringAsFixed(2).replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '')})',
              '${km.toStringAsFixed(0)} CUP'),
          _lineaDetalle('Tiempo estimado', '${tiempo.toStringAsFixed(0)} CUP'),
          if ((ahorro ?? 0) > 0)
            _lineaDetalle('Ahorro por carrera corta',
                '-${ahorro!.toStringAsFixed(0)} CUP', color: const Color(0xFF15803D)),
          if (_cortesiaMin != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _cortesiaMin == 0
                    ? 'La espera del chofer se cobra completa.'
                    : 'Espera del chofer: $_cortesiaMin min gratis. '
                        'Lo que pase de ahí se paga.',
                style: const TextStyle(fontSize: 11, color: Color(0xFF6B7280)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _lineaDetalle(String texto, String valor, {Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(texto,
              style: const TextStyle(fontSize: 11, color: Color(0xFF6B7280))),
          Text(valor,
              style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: color ?? const Color(0xFF111827))),
        ],
      ),
    );
  }

  Widget _statTile(
      ColorScheme scheme, IconData icon, String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.borde),
      ),
      child: Column(
        children: [
          Icon(icon, size: 18, color: AppColors.ambar),
          const SizedBox(height: 4),
          Text(
            value,
            style: const TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 14,
              color: AppColors.tinta,
            ),
          ),
          Text(
            label,
            style: const TextStyle(fontSize: 10, color: AppColors.secundario),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomPanel() {
    final nombre = widget.profile.fullName.trim().split(RegExp(r'\s+')).first;
    final enRecogida = !_pickupConfirmado;
    // El boton atras solo existe mientras se esta ubicando el destino en el
    // mapa (Paso 1). Con el panel de vehiculos abierto o esperando chofer la
    // vuelta atras la maneja cada pantalla propia.
    final enDestinoActivo =
        _currentState == ClientState.selectingRoute && !enRecogida;
    final direccion = (_centroAddr ?? '').trim();
    final recogida = (_pickupAddr ?? '').trim();

    return GlassSheet(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Hola, $nombre',
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: AppColors.secundario,
            ),
          ),
          const SizedBox(height: 2),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Boton atras: solo en la fase de DESTINO. Permite volver a la
              // recogida y reubicarla sin empezar todo el viaje de cero
              // (en el selector de vehiculo ya existe "Cambiar ruta").
              if (enDestinoActivo) ...[
                RoundIconButton(
                  icon: Icons.arrow_back_rounded,
                  size: 38,
                  tooltip: 'Cambiar la recogida',
                  onTap: _volverARecogida,
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  enRecogida ? 'Ubica tu recogida' : 'Ubica tu destino',
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    color: AppColors.tinta,
                    height: 1.15,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text(
            'Mueve el mapa: el rayo marca el punto exacto.',
            style: TextStyle(
              fontSize: 12,
              color: AppColors.secundario,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    _searchFieldWidth = constraints.maxWidth;
                    return CompositedTransformTarget(
                      link: _searchLink,
                      child: TextField(
                        controller: _searchController,
                        focusNode: _searchFocus,
                        onChanged: _onSearchChanged,
                        textInputAction: TextInputAction.search,
                        style: const TextStyle(
                          fontSize: 14,
                          color: AppColors.tinta,
                        ),
                        decoration: InputDecoration(
                          prefixIcon:
                              const Icon(Icons.search_rounded, size: 20),
                          hintText: enRecogida
                              ? 'Buscar la calle de recogida...'
                              : 'Buscar la calle del destino...',
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 12,
                          ),
                          suffixIcon: _searching
                              ? const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  ),
                                )
                              : (_searchController.text.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.clear_rounded,
                                          size: 18),
                                      onPressed: () {
                                        _searchDebounce?.cancel();
                                        _cerrarOverlaySugerencias();
                                        _searchController.clear();
                                        setState(() {
                                          _suggestions = const [];
                                          _searching = false;
                                          _searchError = null;
                                          _searchHelp = null;
                                        });
                                      },
                                    )
                                  : null),
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(width: 8),
              // Flecha "mi ubicacion": centra el mapa en la posicion real.
              Material(
                color: AppColors.acento,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: _useMyLocation,
                  child: const SizedBox(
                    width: 46,
                    height: 46,
                    child: Icon(
                      Icons.near_me_rounded,
                      color: AppColors.tinta,
                      size: 20,
                    ),
                  ),
                ),
              ),
            ],
          ),
          // Las sugerencias NO van en este Column: se pintan en una ventana
          // flotante del Overlay (ver `_buildOverlaySugerencias`) para que no
          // empujen el campo ni el resto del panel.
          if (_searchHelp != null)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 4, right: 4),
              child: Text(
                _searchHelp!,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.ambar,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          if (_searchError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 4, right: 4),
              child: Text(
                _searchError!,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.error,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          const SizedBox(height: 10),

          // Dirección del punto al que apunta el rayo. Mientras se resuelve se
          // muestra "Buscando dirección...".
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            decoration: BoxDecoration(
              color: AppColors.campo,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              children: [
                if (_buscandoCentro)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  Icon(
                    enRecogida
                        ? Icons.trip_origin_rounded
                        : Icons.flag_rounded,
                    size: 18,
                    color: _centroError != null
                        ? AppColors.error
                        : (enRecogida ? AppColors.exito : AppColors.ambar),
                  ),
                const SizedBox(width: 10),
                Expanded(
                  child: _buscandoCentro
                      ? Text(
                          'Buscando dirección...',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.25,
                            fontWeight: FontWeight.w600,
                            color: _centroError != null
                                ? AppColors.error
                                : AppColors.tinta,
                          ),
                        )
                      : ScrollableAddress(
                          direccion.isNotEmpty
                              ? direccion
                              : 'Mueve el mapa para elegir el punto',
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.25,
                            fontWeight: FontWeight.w600,
                            color: _centroError != null
                                ? AppColors.error
                                : AppColors.tinta,
                          ),
                        ),
                ),
              ],
            ),
          ),

          // Recogida ya confirmada: se mantiene a la vista mientras se elige
          // el destino.
          if (!enRecogida && recogida.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.arrow_upward_rounded,
                    size: 14, color: AppColors.exito),
                const SizedBox(width: 6),
                Expanded(
                  child: ScrollableAddress(
                    'Recogida: $recogida',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.secundario,
                    ),
                  ),
                ),
              ],
            ),
          ],

          // Métricas reales de la ruta mientras OSRM responde (después el
          // panel de vehículos ocupa la pantalla).
          if (_dropoff != null) ...[
            const SizedBox(height: 12),
            _buildRouteStats(Theme.of(context).colorScheme),
          ],
          const SizedBox(height: 12),

          // Botón grande amarillo: confirma la fase actual del flujo.
          if (_currentState == ClientState.selectingRoute)
            PillButton(
              label: enRecogida ? 'Confirmar recogida' : 'Confirmar destino',
              loading: !enRecogida && (_routing || _estFareBusy),
              loadingLabel: enRecogida ? 'Confirmando...' : 'Trazando ruta...',
              icon: enRecogida
                  ? Icons.check_circle_outline_rounded
                  : Icons.route_rounded,
              height: 56,
              onPressed: _buscandoCentro
                  ? null
                  : (enRecogida ? _confirmarRecogida : _confirmarDestino),
            ),
          // Indicador de carga cuando el viaje esta siendo solicitado.
          if (_currentState == ClientState.waitingForDriver)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text(
                    'Solicitando viaje...',
                    style: TextStyle(
                        fontSize: 14, color: AppColors.secundario),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Abre el canal oficial de WhatsApp en la app externa.
  ///
  /// No se usa `canLaunchUrl`: en Android 11+ la consulta de visibilidad puede
  /// devolver `false` aunque WhatsApp o el navegador existan. Se lanza el intent
  /// directo y el try-catch cubre el caso de que ninguna app pueda abrirlo.
  Future<void> _abrirCanalWhatsApp() async {
    final uri = Uri.parse(whatsappChannelUrl);
    try {
      final abierto =
          await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!abierto) {
        throw Exception('No se pudo abrir el canal de WhatsApp');
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(
          content: Text('No se pudo abrir WhatsApp. Revisa que esté instalado.'),
        ));
    }
  }

  Future<void> _shareApp() async {
    // El código viene en el perfil que se cargó al iniciar sesión. Si la
    // sesión se restauró con un perfil antiguo (sin código), se pide al
    // backend: `/referidos/mi-codigo` también lo crea y lo guarda si la
    // cuenta es anterior al sistema de referidos.
    var codigo = widget.profile.codigoReferido;
    if (codigo == null || codigo.isEmpty) {
      try {
        final j = await widget.api.getMyReferralCode();
        codigo = (j['codigo'] ?? '').toString().trim();
      } catch (_) {
        codigo = null;
      }
    }
    if (!mounted) return;
    if (codigo == null || codigo.isEmpty) {
      _showError('No se pudo obtener tu código de invitación. Inténtalo de nuevo.');
      return;
    }
    // La app del pasajero se distribuye solo por Google Play: un unico enlace
    // oficial, sin APK ni menciones a 32/64 bits (Play sirve la variante que
    // corresponda a cada telefono). La invitacion (codigo de referido) se
    // mantiene al final para no perder el sistema de referidos.
    final mensaje = '¡Descarga RapiTaxi aquí! 👉 ${ApiConfig.appDownloadUrl}. '
        'Usa mi código de invitación $codigo al registrarte y obtén un 10% de '
        'descuento en tu primer viaje.';
    // ignore: deprecated_member_use
    await Share.share(mensaje, subject: 'RapiTaxi');
  }

  Widget _buildDrawer() {
    return MenuLateralCliente(
      profile: widget.profile,
      onPerfil: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => PerfilScreen(
            api: widget.api,
            profile: widget.profile,
            clientId: widget.clientId,
          ),
        ));
      },
      onPromociones: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => PromocionesScreen(api: widget.api),
        ));
      },
      onCanalWhatsApp: () {
        // Cierra el menu antes de salir a WhatsApp para que al volver a la app
        // el pasajero encuentre el mapa, no el drawer abierto.
        Navigator.of(context).pop();
        _abrirCanalWhatsApp();
      },
      onHistorial: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => HistoryScreen(
            api: widget.api,
            clientId: widget.clientId,
          ),
        ));
      },
      onFondo: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => ClientFondoScreen(
            api: widget.api,
            clientId: widget.clientId,
            fullName: widget.profile.fullName,
          ),
        ));
      },
      onFavoritas: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => FavoriteLocationsScreen(
            api: widget.api,
            clientId: widget.clientId,
          ),
        ));
      },
      onBloqueados: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => BlockedDriversScreen(api: widget.api),
        ));
      },
      onCompartir: () {
        _shareApp();
      },
      onAyuda: () {
        Navigator.of(context).pop();
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => SupportScreen(api: widget.api),
        ));
      },
      onCerrarSesion: _logout,
      onBorrarCuenta: () {
        // La confirmacion vive en el propio dialogo del home.
        Navigator.of(context).pop();
        _confirmDeleteAccount();
      },
    );
  }
}

/// Widget stateful que maneja la selección de vehículo internamente.
/// Evita reconstruir el padre y apilar múltiples layouts.
class _VehicleSelectorStateful extends StatefulWidget {
  final String pickupAddress;
  final String dropoffAddress;
  final double distanceKm;
  final double durationMin;
  final String etaText;
  final String paymentMethod;
  final double walletBalance;
  final double promoBalance;
  final bool promoActive;
  final double transferSurchargeRate;
  final List<VehicleOption> vehicles;
  final int initialSelectedIndex;
  final int numPasajes;
  final bool equipaje;
  final bool mascota;
  final ValueChanged<int> onPasajerosChanged;
  final ValueChanged<bool> onEquipajeChanged;
  final ValueChanged<bool> onMascotaChanged;
  final void Function(int selectedIndex, String paymentMethod) onConfirm;
  final VoidCallback onBack;
  final bool isLoading;
  final VoidCallback onOpen;
  final VoidCallback onClose;

  const _VehicleSelectorStateful({
    required this.pickupAddress,
    required this.dropoffAddress,
    required this.distanceKm,
    this.durationMin = 0,
    required this.etaText,
    required this.paymentMethod,
    required this.walletBalance,
    this.promoBalance = 0,
    this.promoActive = false,
    required this.transferSurchargeRate,
    required this.vehicles,
    required this.initialSelectedIndex,
    required this.numPasajes,
    required this.equipaje,
    required this.mascota,
    required this.onPasajerosChanged,
    required this.onEquipajeChanged,
    required this.onMascotaChanged,
    required this.onConfirm,
    required this.onBack,
    required this.isLoading,
    required this.onOpen,
    required this.onClose,
  });

  @override
  State<_VehicleSelectorStateful> createState() => _VehicleSelectorStatefulState();
}

class _VehicleSelectorStatefulState extends State<_VehicleSelectorStateful> {
  late int _selectedIndex;

  // Estado local de la hoja: el modal vive en su propia ruta, asi que el
  // `setState` de la pantalla de fondo no la reconstruye. Sin estos campos los
  // botones de pasajeros/equipaje/mascota se pulsaban pero la UI no cambiaba.
  late int _numPasajes;
  late bool _equipaje;
  late bool _mascota;

  /// Metodo de pago elegido dentro de la hoja. Vive aqui porque el modal es
  /// su propia ruta y el `setState` del home no lo reconstruye.
  late String _paymentMethod;

  @override
  void initState() {
    super.initState();
    _selectedIndex = widget.initialSelectedIndex;
    _numPasajes = widget.numPasajes;
    _equipaje = widget.equipaje;
    _mascota = widget.mascota;
    _paymentMethod = widget.paymentMethod;
    widget.onOpen();
  }

  @override
  void dispose() {
    widget.onClose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return VehicleSelectorSheet(
      pickupAddress: widget.pickupAddress,
      dropoffAddress: widget.dropoffAddress,
      distanceKm: widget.distanceKm,
      durationMin: widget.durationMin,
      etaText: widget.etaText,
      paymentMethod: _paymentMethod,
      walletBalance: widget.walletBalance,
      promoBalance: widget.promoBalance,
      promoActive: widget.promoActive,
      transferSurchargeRate: widget.transferSurchargeRate,
      onPaymentMethodChanged: (metodo) {
        setState(() => _paymentMethod = metodo);
      },
      vehicles: widget.vehicles,
      selectedIndex: _selectedIndex,
      numPasajes: _numPasajes,
      equipaje: _equipaje,
      mascota: _mascota,
      onPasajerosChanged: (v) {
        setState(() => _numPasajes = v);
        widget.onPasajerosChanged(v);
      },
      onEquipajeChanged: (v) {
        setState(() => _equipaje = v);
        widget.onEquipajeChanged(v);
      },
      onMascotaChanged: (v) {
        setState(() => _mascota = v);
        widget.onMascotaChanged(v);
      },
      onVehicleSelected: (index) {
        setState(() {
          _selectedIndex = index;
        });
      },
      onConfirmTrip: () {
        widget.onConfirm(_selectedIndex, _paymentMethod);
      },
      onBack: widget.onBack,
      isLoading: widget.isLoading,
    );
  }
}

