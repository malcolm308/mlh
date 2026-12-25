import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

/// Canal oficial de WhatsApp de RapiTaxi.
///
/// Se comparte como enlace universal (`https://`), no como `whatsapp://`, para
/// que funcione igual con WhatsApp instalado (abre la app en la pantalla del
/// canal) o sin el (el navegador muestra la pagina con el boton "Seguir").
const String whatsappChannelUrl =
    'https://whatsapp.com/channel/0029Vb9JG2f5fM5hayk9g12C';

/// Configuración central de la app de cliente.
///
/// Por defecto apunta a los servicios desplegados en Render (backend FastAPI
/// y servidor de tiles Martin). Se puede sobreescribir por línea de comandos
/// con --dart-define, por ejemplo para desarrollo local:
///   flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8000 --dart-define=MARTIN_URL=http://localhost:8010
class ApiConfig {
  ApiConfig._();

  /// URL base del backend FastAPI desplegado en Render.
  static const String baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'https://rapitaxi-api-fws6.onrender.com',
  );

  /// URL base del servidor de tiles Martin (del que se sirve el estilo).
  static const String martinUrl = String.fromEnvironment(
    'MARTIN_URL',
    defaultValue: 'https://mlh-tdyg.onrender.com',
  );

  /// Backend SOLO para el sistema OTA. Vacio = usa [baseUrl].
  ///
  /// Sirve para probar parches contra un FastAPI local (`--dart-define=
  /// OTA_BASE_URL=http://192.168.1.10:8010`) sin mover el login ni los viajes,
  /// que siguen yendo a Render. En produccion se deja vacio.
  static const String otaBaseUrl = String.fromEnvironment('OTA_BASE_URL');

  /// Enlace que se comparte por WhatsApp para instalar la app del pasajero.
  ///
  /// La app se distribuye **solo por Google Play**: apunta directo a la ficha
  /// oficial, sin acortadores ni paginas intermedias. Play elige el APK/ABB
  /// correcto para cada telefono y gestiona las actualizaciones.
  static const String appDownloadUrl =
      'https://play.google.com/store/apps/details'
      '?id=com.taxirapid.taxi_client&pcampaignid=web_share';

  /// Se conserva por compatibilidad con el mensaje antiguo: ya no hay un
  /// enlace aparte de 32 bits, Play sirve la variante adecuada a cada equipo.
  static const String appDownloadUrl32 = appDownloadUrl;

  /// Build destinado a Google Play (`--dart-define=PLAY_STORE_BUILD=true`).
  ///
  /// Play prohibe que una app descargue codigo ejecutable para actualizarse o
  /// que dirija al usuario a instalar APKs externos (politica de Device and
  /// Network Abuse). Con este flag se apaga el OTA propio y las
  /// actualizaciones llegan solo por Play. El APK de Render sigue usando el
  /// OTA de siempre porque el valor por defecto es `false`.
  static const bool playStoreBuild =
      bool.fromEnvironment('PLAY_STORE_BUILD', defaultValue: false);

  /// Función sólo para el APK de prueba del cliente: compartir la ubicación
  /// del viaje. La verificación del teléfono con el bot de Telegram ya es
  /// obligatoria en todos los builds (incluido Google Play) y no depende de
  /// este flag. Se activa con `--dart-define=CLIENTE_PRUEBA=true` en
  /// `scripts/compilar_apks_dev.ps1`.
  static const bool clientePrueba =
      bool.fromEnvironment('CLIENTE_PRUEBA', defaultValue: false);

  /// URL completa del estilo del mapa. Vacio = usa Martin.
  ///
  /// Permite probar un estilo servido por el backend
  /// (`/static/styles/taxi.json`, generado con
  /// `scripts/exportar_estilo_publico.py`) sin redeployar Martin:
  ///   `--dart-define=MAP_STYLE_URL=https://.../static/styles/taxi.json`
  static const String mapStyleUrlOverride =
      String.fromEnvironment('MAP_STYLE_URL');

  /// API Key de MapTiler. Se usa solo para el fallback de geocodificación
  /// (búsqueda de lugares por nombre) en GeocodeService; no para el estilo.
  ///   `--dart-define=MAPTILER_API_KEY=tu_api_key_aqui`
  static const String mapTilerApiKey = String.fromEnvironment('MAPTILER_API_KEY');

  /// Estilo base del mapa: OpenFreeMap Liberty (sin clave, gratis).
  /// Se descarga y se le quitan capas 3D/fill-extrusion para mantener el mapa
  /// plano y reducir carga en el hilo nativo.
  static const String libertyStyleUrl =
      'https://tiles.openfreemap.org/styles/liberty';

  /// URL del estilo del mapa.
  ///
  /// Por defecto usa OpenFreeMap Liberty sin 3D. Se puede sobreescribir con
  /// `--dart-define=MAP_STYLE_URL=...` o, en desarrollo local, con Martin:
  ///   `--dart-define=MARTIN_URL=http://10.0.2.2:8010`
  static String get mapStyleUrl {
    if (mapStyleUrlOverride.isNotEmpty) return mapStyleUrlOverride;
    return libertyStyleUrl;
  }

  /// Devuelve el estilo listo para pasar a MapLibre como `styleString`.
  ///
  /// Descarga Liberty, elimina cualquier capa `fill-extrusion` (mapa plano,
  /// sin 3D) y devuelve el JSON. Si falla, cae al URL del estilo.
  static Future<String> resolverEstiloMapa() async {
    final url = mapStyleUrl;
    try {
      final respuesta = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      if (respuesta.statusCode != 200) return url;
      final estilo = jsonDecode(respuesta.body) as Map<String, dynamic>;
      final capas = (estilo['layers'] as List? ?? const <dynamic>[])
          .where((capa) => (capa as Map)['type'] != 'fill-extrusion')
          .toList();
      estilo['layers'] = capas;
      return jsonEncode(estilo);
    } catch (_) {
      return url;
    }
  }

  // ---------------- Endpoints del backend ----------------

  /// Tiempo máximo que se espera a OSRM (via el proxy del backend) antes de
  /// caer al fallback en línea recta. El proxy sale del backend a OSRM, y desde
  /// una red móvil normal puede tardar más que el backend propio: 30 s dejan
  /// margen sin condenar al pasajero a esperar demasiado.
  static const Duration osrmTimeout = Duration(seconds: 30);

  /// Ruta por carretera calculada por el backend (proxy contra OSRM,
  /// `routers/routing.py`, que monta el prefix `/api/routing`).
  ///
  /// La ruta inicial también va por aquí, no directo al servidor público de
  /// OSRM: desde Cuba ese host es inestable y el fallo dejaba el mapa en línea
  /// recta. Es el mismo canal fiable que ya usa el recalculo de desvíos.
  static String recalculate() => '$baseUrl/api/routing/recalculate';

  /// Cancelación de un viaje por el pasajero.
  static String cancelTrip(String tripId) => '$baseUrl/trips/$tripId/cancel';

  /// Cambio de estado (online/offline) de un chofer.
  static String driverStatus(String driverId) =>
      '$baseUrl/drivers/$driverId/status';

  /// Health check del backend.
  static String health() => '$baseUrl/health';

  /// Endpoint OTA: decide si toca parche, APK completo o nada.
  ///
  /// Usa [otaBaseUrl] si esta definido (pruebas contra un servidor local).
  static String appVersion() =>
      '${otaBaseUrl.isEmpty ? baseUrl : otaBaseUrl}/app/version';

  /// Todas las tarifas configuradas (GET /api/tariffs del backend).
  static Uri tariffs() => Uri.parse('$baseUrl/api/tariffs');

  /// Tarifa de un tipo de vehiculo concreto (GET /api/tariffs/{vehicle_type}).
  static Uri tariffByType(String vehicleType) =>
      Uri.parse('$baseUrl/api/tariffs/${Uri.encodeComponent(vehicleType)}');

  /// Reglas de precio por horario (GET /api/pricing-rules).
  static Uri pricingRules() => Uri.parse('$baseUrl/api/pricing-rules');

  /// Reglas horarias de un tipo de vehiculo concreto
  /// (GET /api/pricing-rules/{vehicle_type}).
  static Uri pricingRulesByType(String vehicleType) =>
      Uri.parse(
          '$baseUrl/api/pricing-rules/${Uri.encodeComponent(vehicleType)}');

  /// Posición inicial/por defecto del cliente (Centro de La Habana).
  static const LatLng defaultClientLocation = LatLng(23.1136, -82.3666);

  /// Zoom de arranque del mapa: 20 (vista de calle), igual en las dos apps.
  static const double defaultZoom = 20;
  static const int minZoom = 10;
  static const int maxZoom = 22;

  /// Distancia por debajo de la cual se pasa al zoom de calle.
  ///
  /// 500 m. Es el punto en el que al pasajero le empieza a importar mas la
  /// calle exacta que va a ver que el trayecto entero.
  static const double distanciaZoomCerca = 500.0;

  /// Zoom de la vista del cliente: 20 (vista de calle), cerca o lejos.
  static const double zoomVehiculoCerca = 20;

  /// Velocidad (km/h) a partir de la cual la camara 3D se aleja un nivel.
  ///
  /// Misma logica que el modo navegacion del chofer (30 km/h): al acelerar el
  /// pasajero necesita horizonte, no detalle de calle.
  static const double velocidadParaZoomRapido = 30.0;

  /// Zoom de navegacion segun la velocidad del vehiculo.
  ///
  /// Siempre 20: ni la velocidad ni la distancia alejan el mapa. La antigua
  /// salida a 16 por encima de [velocidadParaZoomRapido] se conserva como
  /// constante por compatibilidad, pero el suelo y el techo valen 20.
  static double zoomNavegacion({double? velocidadKmh}) {
    var zoom = zoomVehiculoCerca;
    if (velocidadKmh != null && velocidadKmh >= velocidadParaZoomRapido) {
      zoom -= 1;
    }
    return zoom.clamp(20.0, 20.0);
  }

  /// Zoom segun la distancia al objetivo.
  ///
  /// Siempre 20: la distancia ya no aleja el mapa. Tabla unica, compartida por
  /// las dos apps para que el pasajero y el chofer vean el mismo encuadre.
  static double zoomPorDistancia(double metros) => 20;

  /// Área cubierta por la malla local de calles (La Habana).
  ///
  /// Ya NO limita búsquedas ni viajes: el buscador tiene respaldos que cubren
  /// todo el país y el pasajero puede pedir un viaje desde/hacia otra
  /// provincia. Se conserva para el anclaje a la calle cuando el punto sí cae
  /// dentro de la malla importada.
  static const double mapSouth = 22.89768;
  static const double mapNorth = 23.30190;
  static const double mapWest = -82.60071;
  static const double mapEast = -82.19971;

  /// `viewbox` de Nominatim (oeste, norte, este, sur) con el área del mapa.
  static String get mapViewBox =>
      '$mapWest,$mapNorth,$mapEast,$mapSouth';

  /// `true` si el punto está dentro del área cartografiada del mapa.
  static bool inMapArea(LatLng p) =>
      p.latitude >= mapSouth &&
      p.latitude <= mapNorth &&
      p.longitude >= mapWest &&
      p.longitude <= mapEast;
}
