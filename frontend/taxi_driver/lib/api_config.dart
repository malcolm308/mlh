
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

/// Configuracion central de la app de chofer.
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

  /// Enlace corto de descarga del cliente que se comparte por WhatsApp. El
  /// backend lo redirige (302) al APK `arm64-v8a` de `/static`, sin acortadores
  /// externos ni paginas intermedias con publicidad.
  static const String appDownloadUrl = '$baseUrl/c64';

  /// Enlace corto del APK `armeabi-v7a` (32 bits) del cliente para telefonos
  /// antiguos que rechazan el de 64 bits con "paquete no valido" (por ejemplo un
  /// Samsung A02).
  static const String appDownloadUrl32 = '$baseUrl/c32';

  /// APK de la app del CHOFER. Es el que reparte un chofer al invitar a otro
  /// chofer: quien se lo descarga termina en el registro de choferes, no en
  /// el del pasajero.
  ///
  /// El APK del chofer es **universal** (`arm64-v8a` + `armeabi-v7a` en un solo
  /// archivo), así que hay un único enlace: sirve para telefonos de 32 y 64
  /// bits y no hay que elegir variante.
  static const String driverDownloadUrl = '$baseUrl/d64';

  /// Ficha de la app del chofer en Google Play. Es el enlace que abre el
  /// cuadro de actualizacion cuando el build de produccion ya no se distribuye
  /// por OTA, y tambien el que se comparte desde el menu lateral.
  static const String driverPlayUrl =
      'https://play.google.com/store/apps/details?id=com.taxirapid.driver';

  /// Build destinado a Google Play (`--dart-define=PLAY_STORE_BUILD=true`).
  ///
  /// Play prohibe que una app descargue codigo ejecutable para actualizarse o
  /// que dirija al usuario a instalar APKs externos (politica de Device and
  /// Network Abuse). Con este flag se apaga el OTA propio y las
  /// actualizaciones llegan solo por Play. El APK de Render sigue usando el
  /// OTA de siempre porque el valor por defecto es `false`.
  static const bool playStoreBuild =
      bool.fromEnvironment('PLAY_STORE_BUILD', defaultValue: false);

  /// App de chofer de PRUEBA (`--dart-define=CHOFER_PRUEBA=true`).
  ///
  /// Es el mismo proyecto `taxi_driver` compilado con este flag: activa la
  /// UI experimental de demanda dinamica (capa de calor por municipio,
  /// etiquetas de multiplicador, interruptor de la capa y boton de modo
  /// navegacion). La app real del chofer se compila SIN el flag y no lleva
  /// nada de esto.
  static const bool choferPrueba =
      bool.fromEnvironment('CHOFER_PRUEBA', defaultValue: false);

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

  /// Timeout por peticion de ruta al proxy del backend.
  ///
  /// 30 s. El proxy ([recalculate]) sale del backend a OSRM, que esta en otro
  /// pais y desde una red movil normal puede tardar. Con 30 s por intento (y
  /// los reintentos de red del cliente) queda margen de sobra sin bloquear la
  /// interfaz.
  static const Duration osrmTimeout = Duration(seconds: 30);

  /// Ruta por carretera calculada por el backend (proxy contra OSRM,
  /// `routers/routing.py`, que monta el prefix `/api/routing`).
  ///
  /// La ruta inicial tambien va por aqui, no directo al servidor publico de
  /// OSRM: desde Cuba ese host es inestable y el fallo dejaba el mapa en linea
  /// recta. Es el mismo canal fiable que ya usa el recalculo de desvios.
  static String recalculate() => '$baseUrl/api/routing/recalculate';

  /// Cancelacion de un viaje por el pasajero.
  static String cancelTrip(String tripId) => '$baseUrl/trips/$tripId/cancel';

  /// Cambio de estado (online/offline) de un chofer.
  static String driverStatus(String driverId) =>
      '$baseUrl/drivers/$driverId/status';

  /// Demanda dinamica: zonas de La Habana con multiplicador, nivel de
  /// demanda y geometria. Solo la consume el build de prueba
  /// (`CHOFER_PRUEBA=true`); el endpoint exige token de chofer.
  static String demandZones() => '$baseUrl/demand/zones';

  /// Health check del backend.
  static String health() => '$baseUrl/health';

  /// Endpoint OTA: decide si toca parche, APK completo o nada.
  ///
  /// Usa [otaBaseUrl] si esta definido (pruebas contra un servidor local).
  static String appVersion() =>
      '${otaBaseUrl.isEmpty ? baseUrl : otaBaseUrl}/app/version';

  /// Posicion inicial/por defecto del chofer (Centro de La Habana).
  static const LatLng defaultDriverLocation = LatLng(23.1136, -82.3666);

  /// Zoom de arranque del mapa del chofer: 19 (vista de calle).
  static const double defaultZoom = 19;
  /// Zoom minimo que se le pide a la camara.
  ///
  /// 10 es lo que habia antes, pero el MBTiles se genero desde z8 (asi lo
  /// produce planetiler con `--minzoom=8`). Se sube el minimo a 10 para no dejar
  /// al conductor en un zoom donde el extracto casi no tiene detalle; el z8 y z9
  /// existen igual y sirven de relleno mientras se aleja.
  static const int minZoom = 10;

  /// Zoom maximo permitido por el mapa: 22.
  ///
  /// El zoom de trabajo del chofer es 19 (vista de calle). Las teselas del
  /// servidor llegan a z16, asi que z19 es un overzoom de tres niveles: mas
  /// cerca y algo mas blando, que es el compromiso aceptado para la conduccion.
  /// El tope 22 deja margen para el gesto de pinza del usuario sin que MapLibre
  /// recorte el valor.
  static const int maxZoom = 22;

  /// Zooms del "modo navegacion": cada fase del viaje usa el mismo encuadre.
  ///
  /// - [idle] sin viaje: vista de calle a zoom 19, igual que con viaje. El
  ///   chofer pide ver la calle por la que circula tambien cuando esta libre.
  /// - [recogida], [esperando] y [traslado]: vista de calle a zoom 19. Se
  ///   mantiene igual en las tres fases para que el mapa no cambie de escala al
  ///   subir al pasajero.
  ///
  /// z19 es un overzoom sobre las teselas de z16: se ve mas cerca y algo mas
  /// blando, que es el compromiso aceptado para la vista de conduccion.
  /// [maxZoom] sigue en 22 para que MapLibre no recorte el valor.
  static const double zoomIdle = 19;
  static const double zoomRecogida = 19;
  static const double zoomEsperando = 19;
  static const double zoomTraslado = 19;

  /// Suelo de zoom del modo navegacion: 19.
  ///
  /// Ni la velocidad ni la distancia alejan la vista del chofer. La antigua
  /// salida por velocidad se queda sin efecto porque el suelo y el techo valen
  /// lo mismo; se conserva el codigo adaptativo por si en el futuro se permite
  /// alejarse.
  static const double zoomSueloNavegacion = 19;

  /// Techo de zoom del modo navegacion: 19.
  ///
  /// Es el zoom de calle de todas las fases, con y sin viaje. [maxZoom] sigue
  /// mas alto para que MapLibre no recorte el valor pedido.
  static const double zoomTechoNavegacion = 19.0;

  /// Zoom al que recentra el boton de GPS: 19 con viaje.
  ///
  /// Recentrar durante una carrera debe devolver la misma vista de calle que
  /// el seguimiento normal. Sin viaje no se usa: la camara libre tiene su
  /// propia tabla por velocidad y el boton conserva el zoom actual.
  static const double zoomRecentrar = 19.0;

  /// Tilt que se aplica al recentrar, en grados.
  ///
  /// 55, el de ciudad. Recentrar solo mueve la camara: no cambia la velocidad,
  /// asi que el tilt adaptativo se quedaria en 0 por estar parado y el mapa
  /// saldria plano justo cuando el chofer quiere ver la calle de cerca. Forzar
  /// aqui el angulo de ciudad compensa eso.
  ///
  /// Solo se aplica si hay viaje activo: sin trayecto no hay sentido de
  /// conduccion, y una perspective en un mapa sin ruta parece un fallo.
  static const double tiltRecentrar = 55.0;

  /// Velocidad (m/s) a partir de la cual el modo navegacion se ALEJA un nivel
  /// de zoom.
  ///
  /// 8.3 m/s son 30 km/h. Por debajo se mantiene el zoom de la fase.
  static const double velocidadParaZoomRapido = 8.3;

  // ---------------- PARAMETROS DEL MODO NAVEGACION ----------------

  /// Tilt en grados de la vista de conduccion.
  ///
  /// Este es solo el TECHO. El tilt real es adaptativo y se calcula en
  /// [NavigationModeService] segun la velocidad, porque un unico angulo fijo se
  /// ve mal en los dos extremos: a 40 km/h en ciudad una perspectiva de 58
  /// degrees esconde las esquinas, y a 100 km/h un plano de 30 se siente un
  /// mapa plano. Ver [tiltObjetivoParaVelocidad].
  static const double tiltNavegacion = 55.0;

  /// Tilt al que baja la perspectiva cuando el dispositivo va JUSTO de FPS.
  ///
  /// Antes,[ApiConfig.tiltDegradado] (0) aplanaba el mapa entero. En la calle
  /// un Galaxy S10 baja de 30 FPS con facilidad y entonces el mapa, que hasta
  /// un segundo antes estaba inclinado y orientado, se ponia plano y norte-arriba
  /// sin avisar. Era el fallo que mas se notaba: no era que el rumbo llegase mal,
  /// era que el motor se comia la inclinacion por rendimiento.
  ///
  /// Bajar a 45 mantiene la lectura de profundidad y el heading-up; lo que se
  /// sacrifica es el efecto de paralaje, que es la parte cara. Nunca baja a 0
  /// dentro de la navegacion: perder la perspectiva en plena conduccion era
  /// peor que perder unos frames.
  static const double tiltReducidoPorRendimiento = 45.0;

  /// Tilt con el vehiculo inmovil.
  ///
  /// 0. Apoyado en un semaforo, inclinar el mapa solo mete ruido de brujula.
  static const double tiltQuieto = 0.0;

  /// Tilt cuando la perspectiva se degrada por rendimiento.
  ///
  /// 0. El mapa se ve plano y la navegacion sigue funcionando: es preferible
  /// un mapa plano a uno que tironea.
  static const double tiltDegradado = 0.0;


  /// Tilt en ciudad (velocidad baja).
  ///
  /// 55 grados, que es el punto en el que el efecto 3D ya se lee de un vistazo
  /// sin que las calles estrechas de La Habana resulten ilegibles.
  static const double tiltCiudad = 55.0;

  /// Tilt en velocidad de carretera.
  ///
  /// 65 grados. Cuanto mas rapido se va, mas angulo hace falta para llegar a
  /// ver lo que viene: con poca perspectiva el horizonte se queda fuera de
  /// pantalla.
  static const double tiltAutopista = 65.0;

  /// Velocidad (m/s) a partir de la cual se considera carretera y no ciudad.
  ///
  /// 16.7 m/s son 60 km/h.
  static const double velocidadTiltCarretera = 16.7;

  /// Tilt efectivo a partir de la velocidad.
  ///
  /// Interpolacion lineal entre 0 (umbral de ciudad) y [tiltCiudad], y entre
  /// [tiltCiudad] y [tiltAutopista] (umbral de carretera).
  ///
  /// Por debajo de [velocidadMinimaTilt] devuelve [anterior], es decir, el
  /// angulo que ya tenia, en vez de aplanarse a 0. Un mapa que se aplana al
  /// frenar y vuelve a inclinarse al acelerar da dos saltos visibles en cada
  /// semaforo, y mientras esta parado es cuando mas falta hace la
  /// perspectiva: hay que leer la calle y la interseccion que viene.
  ///
  /// El llamante guarda ese valor, porque aqui no hay estado.
  static double tiltObjetivoParaVelocidad(double mps, {double anterior = 0}) {
    if (mps < velocidadMinimaTilt) return anterior;
    if (mps <= velocidadTiltCiudad) {
      final t = (mps - velocidadMinimaTilt) /
          (velocidadTiltCiudad - velocidadMinimaTilt);
      return tiltQuieto + (tiltCiudad - tiltQuieto) * t;
    }
    if (mps >= velocidadTiltCarretera) return tiltAutopista;
    final t = (mps - velocidadTiltCiudad) /
        (velocidadTiltCarretera - velocidadTiltCiudad);
    return tiltCiudad + (tiltAutopista - tiltCiudad) * t;
  }

  /// Tilt con el que ENTRA el mapa al activarse la navegacion, en grados.
  ///
  /// 55, el angulo de ciudad. Antes el mapa arrancaba plano y se inclinaba
  /// solo al primer fix con velocidad, de modo que al recoger un viaje
  /// parado se veia un salto de 0 a 55 grados en plena calle. Entrar ya
  /// inclinado es lo que hace una app de navegacion y ademas es cuando mas
  /// hace falta: quieto en un sitio desconocido, mirando alrededor.
  ///
  /// No se usa [tiltAutopista] porque al arrancar nunca se va a 60 km/h de
  /// golpe, y ese angulo esconde las esquinas de las calles.
  static const double tiltEntradaNavegacion = 55.0;

  /// Velocidad (m/s) a partir de la cual el tilt se mueve.
  ///
  /// 1.4 m/s son 5 km/h. Es el umbral para INICIAR la inclinacion, no para
  /// quitarla: por debajo el mapa conserva el angulo que ya tenia.
  static const double velocidadMinimaTilt = 1.4;

  /// Umbral alto del tramo "ciudad", en m/s (45 km/h).
  static const double velocidadTiltCiudad = 12.5;

  /// Cambio maximo de tilt por segundo, en grados.
  ///
  /// 30 grados/s. Un cambio mas rapido se ve como un tirón, sobre todo al salir
  /// de un semaforo. El objetivo de [tiltObjetivoParaVelocidad] se persigue con
  /// esta rampa en lugar de saltar.
  static const double rampaTiltGradosPorSegundo = 30.0;

  /// Duracion de la animacion del tilt al entrar y al salir del modo.
  ///
  /// 500 ms. Solo se anima en esas transiciones, nunca por tic del GPS.
  static const Duration duracionTilt = Duration(milliseconds: 500);

  /// FPS por debajo del cual se degrada la perspectiva.
  static const int fpsMinimoTilt = 30;

  /// Tiempo que hay que estar por debajo de [fpsMinimoTilt] para degradar.
  ///
  /// 2 s. Evita que un tiron puntual (una llamada, la apertura de otra app)
  /// apague la perspectiva y la vuelva a encender.
  static const Duration antiguedadDegradacion = Duration(seconds: 2);

  /// FPS por encima del cual se recupera la perspectiva.
  ///
  /// 45. Con margen sobre [fpsMinimoTilt]: si el dispositivo esta justo en el
  /// limite, oscilar entre tilt y plano seria peor que quedarse en plano.
  static const int fpsRecuperacionTilt = 45;

  /// Tiempo por encima de [fpsRecuperacionTilt] para recuperar la perspectiva.
  ///
  /// 3 s.
  static const Duration antiguedadRecuperacion = Duration(seconds: 3);


  /// Margen angular (grados) bajo el cual no se toca la rotacion.
  ///
  /// Sin este margen, cada micro-variacion del GPS redibuja los tiles y el
  /// mapa tiembla.
  static const double deadbandRotacion = 0.7;

  // ---------------- RECALCULO DE RUTA POR DESVIO ----------------

/// Muestras consecutivas fuera de umbral que confirman un desvio.
  ///
  /// 3. A 1 Hz son 3 segundos: tiempo de sobra para que un fix erroneo se
  /// desmienta solo, y lo justo para no tardar en corregir cuando el giro se
  /// ha de hecho de verdad.
  static const int desvioMuestrasConsecutivas = 3;

  /// Silencio tras pedir un recalculo, antes de volver a detectar desvio.
  ///
  /// 30 s. El conductor no corrige en el instante: hasta que no haya girado, su
  /// posicion sigue sobre la calle vieja y volver a medir daria un segundo
  /// recalculo nada mas. Con 5 s se encadenaba un recalculo cada tres segundos
  /// con el backend lento; 30 s deja que la maniobra se complete y da margen
  /// para que la ruta nueva llegue y se asiente.
  static const Duration desvioPausaMsTrasRecalculo = Duration(seconds: 30);

  /// Enfriamiento tras recibir una ruta correcta.
  ///
  /// 10 s. Si el recalculo fue bien pero el conductor sigue lejos de la ruta
  /// nueva (destino inalcanzable, obra en la calle) da tiempo a que se
  /// asiente antes de volver a intentarlo.
  static const Duration desvioEnfriamientoMs = Duration(seconds: 10);

  /// Primer intervalo de reintento tras un fallo.
  static const Duration desvioBackoffInicial = Duration(seconds: 5);

  /// Intentos con fallo antes de rendirse.
  ///
  /// 4. Con el backoff del primer intento salen 5, 10, 20 y 40 segundos. Pasado
  /// el cuarto se para: seguir intentando sin parar no aporta nada y el
  /// conductor sigue viendo la ruta anterior.
  static const int desvioIntentosMaximos = 4;

  /// Velocidad (m/s) por debajo de la cual puede entrar la pausa por parado.
  ///
  /// 0.28 m/s son 1 km/h.
  static const double pausaVelocidadBajaMps = 0.28;

  /// Muestras a este ritmo para considerar que el vehiculo esta realmente
  /// parado.
  ///
  /// 10. A 1 Hz son 10 segundos. Frenar en un semaforo no debe pausar nada: solo
  /// una parada de verdad, con el motor al ralenti.
  static const int pausaMuestrasParado = 10;

  /// Velocidad (m/s) por encima de la cual se sale de la pausa.
  ///
  /// 0.83 m/s son 3 km/h. El margen respecto a la entrada evita que el GPS
  /// oscilando en el umbral entre y salga de la pausa varias veces seguidas.
  static const double pausaVelocidadAltaMps = 0.83;

  /// Duracion de las transiciones de camara.
  ///
  /// 500 ms. Es la transicion entre norte arriba y heading-up: al aceptar un
  /// viaje el mapa se inclina y gira hacia la ruta, y al terminar vuelve a
  /// norte. Con 400 ms el giro se notaba como un tirón; a 500 el mapa llega a su
  /// sitio sin que se vea el cambio de un tiron.
  static const Duration duracionTransicion = Duration(milliseconds: 500);

  /// Velocidad (m/s) por debajo de la cual se vuelve al norte arriba.
  ///
  /// 0.7 m/s son ~2.5 km/h. Coincide con el umbral del filtro de rumbo, para
  /// que el mapa no se ponga a girar en un semaforo.
  static const double velocidadMinimaHeading = 0.7;

  /// Velocidad (m/s) a partir de la cual el rumbo sale del GPS y no del sensor.
  ///
  /// 3.5 m/s son ~12 km/h. Es el punto en el que el rumbo sobre el suelo (course
  /// over ground) ya es fiable: por debajo el error de posicion del GPS hace que
  /// dos fixes seguidos den direcciones arbitrarias.
  ///
  /// **Medido y bajada a 2.2 m/s.** Con 3.5 el umbral casi no se alcanzaba en el
  /// trafico de La Habana (en el viaje 22b00b2f la velocidad maxima que saw el
  /// GPS fue de 1.3 m/s), asi que mandaba casi siempre la brújula, que en este
  /// movil va desviada unos 85 grados. Sacando el rumbo real del propio
  /// recorrido del backend, el coche iba al este (113 grados de media) mientras
  /// el sensor decia 28. Con 2.2 m/s (~8 km/h) el GPS ya discrimina de sobra:
  /// entre fixes hay 8 m de separacion minima, y a 2.2 m/s se recorren en 3,6 s.
  ///
  /// Por debajo de ese valor manda el sensor. Da igual que vaya desviado: parado
  /// o casi parado el mapa congela la orientacion, asi que no se nota, y cuando
  /// arranca el coche ya ha superado el umbral.
  static const double velocidadRumboGps = 2.2;
  /// Velocidad (m/s) por encima de la cual un salto entre dos fixes se considera
  /// GPS malo y no movimiento.
  ///
  /// 55 m/s son 200 km/h, mas que el tope de cualquier calle y que el maximo del
  /// coche en Cuba. Medido en el backend: entre dos consultas seguidas la
  /// posicion salto 1,2 km (de 23.1391 a 23.1277, a las 05:19:51). A 1 Hz son
  /// 1200 m/s, muy por encima de este techo, asi que el filtro lo descarta sin
  /// tocar nada de lo que se mueve de verdad.
  static const double velocidadMaximaGps = 55.0;

  /// Longitud minima de un tramo de ruta para que su direccion valga, en metros.
  ///
  /// 1 m. OSRM devuelve a veces el punto de origen duplicado, y un tramo de
  /// longitud cero tiene una direccion que es ruido puro. Con este minimo ese
  /// tramo se descarta y el rumbo lo pone el siguiente tramo real.
  static const double rumboRutaTramoMinimoM = 1.0;

  /// Velocidad (m/s) que reactiva el modo follow si el usuario lo habia
  /// interrumpido moviendo el mapa.
  ///
  /// 5 km/h.
  static const double velocidadReactivarFollow = 1.39;

  /// Tiempo por encima de [velocidadReactivarFollow] necesario para volver al
  /// follow automatico.
  static const Duration antiguedadReactivar = Duration(seconds: 3);

  /// Zoom segun la distancia al objetivo.
  ///
  /// Siempre 19 en el chofer: la distancia ya no aleja el mapa. La tabla
  /// antigua (17 cerca, 13 lejos) se sustituye por el zoom de calle pedido para
  /// la app del chofer a cualquier distancia.
  static double zoomPorDistancia(double metros) => 19;

  /// Zoom de la fase actual del viaje, para establecer el modo navegación.
  ///
  /// Devuelve [zoomIdle] si no hay viaje en curso.
  static double zoomParaFase({String? status}) {
    switch (status) {
      case 'accepted':
      case 'driver_on_the_way':
        return zoomRecogida;
      case 'driver_arrived':
        return zoomEsperando;
      case 'in_progress':
        return zoomTraslado;
      default:
        return zoomIdle;
    }
  }

  /// Area cubierta por los tiles locales del mapa (La Habana, Artemisa,
  /// Mayabeque y Pinar del Rio).
  ///
  /// Solo se muestran direcciones de calles que caen dentro de esta zona,
  /// es decir, las que existen en el mapa de la app.
  static const double mapSouth = 21.85;
  static const double mapNorth = 23.55;
  static const double mapWest = -84.30;
  static const double mapEast = -81.80;

  /// `true` si el punto esta dentro del area cartografiada del mapa.
  static bool inMapArea(LatLng p) =>
      p.latitude >= mapSouth &&
      p.latitude <= mapNorth &&
      p.longitude >= mapWest &&
      p.longitude <= mapEast;
}