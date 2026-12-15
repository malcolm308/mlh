import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, debugPrint, visibleForTesting;
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import 'heading_filter.dart';
import 'location_service.dart';

/// De donde sale el rumbo que se esta aplicando ahora mismo.
///
/// En recta y con velocidad manda el curso sobre el suelo del GPS. La IMU
/// integra el giroscopio a 50 Hz y solo puentea en giros o por debajo de 3 m/s.
/// La calle anclada corrige cuando el GPS no tiene curso fiable y la ruta OSRM
/// es el respaldo ordenado.
enum FuenteRumbo {
  /// Sin dato: se conserva el ultimo rumbo conocido.
  ninguna,

  /// Tangente de la ruta OSRM del viaje.
  ruta,

  /// Tangente de la calle anclada (tabla `streets`), solo con anclaje cercano.
  calle,

  /// Giroscopio integrado y corregido con el GPS (filtro complementario).
  imu,

  /// Ventana adaptativa de posiciones GPS, con ajuste ponderado y anticipacion.
  gps,

  /// Ninguna fuente nueva: se repite el ultimo rumbo valido.
  retenido,
}

/// Lectura del rumbo vigente y su origen.
class LecturaRumbo {
  /// Rumbo en grados (0 = norte, sentido horario), o `null` si nunca hubo dato.
  final double? rumbo;
  final FuenteRumbo fuente;

  /// `true` si la maquina de estados del giroscopio detecta un giro sostenido.
  ///
  /// La UI puede usarlo para mover el mapa con la misma urgencia con la que el
  /// coche dobla, sin mirar el ruido instantaneo del sensor.
  final bool enGiro;

  const LecturaRumbo(this.rumbo, this.fuente, {this.enGiro = false});

  bool get hayRumbo => rumbo != null;
}

/// Una muestra del giroscopio ya proyectada sobre el eje vertical.
class MuestraGiro {
  /// Variacion del rumbo en grados por segundo.
  ///
  /// Positivo = el rumbo aumenta (giro a la derecha, sentido horario). Es la
  /// convencion del rumbo geografico, no la matematica: la conversion desde el
  /// giroscopio se hace en [HeadingProvider.yawRateVertical].
  final double gradosPorSegundo;

  /// Instante de la muestra, en milisegundos de reloj de pared.
  final int ahoraMs;

  const MuestraGiro(this.gradosPorSegundo, this.ahoraMs);
}

/// Punto de la ventana adaptativa del respaldo GPS.
class _PuntoRumbo {
  final LatLng posicion;
  final int ahoraMs;
  final double? accuracyMetros;

  const _PuntoRumbo(this.posicion, this.ahoraMs, this.accuracyMetros);
}

/// Tramo de giro reciente, para detectar curvas que no llegan al umbral de
/// "en giro" pero cambian de calle igual.
class _MuestraGiroReal {
  final int ahoraMs;
  final double grados;

  const _MuestraGiroReal(this.ahoraMs, this.grados);
}

/// Resultado del ajuste ponderado de la ventana GPS.
class _AjusteVentana {
  final double rumbo;
  final double? curvaturaGradosPorMetro;

  const _AjusteVentana(this.rumbo, this.curvaturaGradosPorMetro);
}

/// Arbitra el cambio de fuente de rumbo con histeresis.
///
/// El problema que resuelve: `enRuta` o el anclaje de calle pueden oscilar por
/// un unico fix malo. Sin esta pieza, la cascada devolvia ruta -> IMU -> ruta en
/// frames consecutivos y la camara convertia ese vaiven en un retraso visible.
///
/// Reglas:
///  * La primera fuente valida entra en el acto (no hay nada que respetar).
///  * Para cambiar despues, la candidata debe repetirse en [ciclosConsecutivos]
///    evaluaciones separadas al menos [intervaloEvaluacionMs].
///  * Nunca se cambia de fuente dos veces dentro de [intervaloMinimoCambioMs].
///
/// La evaluacion se limita a ~10 Hz a proposito: `leer()` se llama por frame y
/// contar cada llamada como un ciclo haria que dos frames de 16 ms "confirmen"
/// una fuente que solo duro 32 ms.
class HeadingArbiter {
  HeadingArbiter({
    this.intervaloMinimoCambioMs = 1000,
    this.intervaloEvaluacionMs = 100,
    this.ciclosConsecutivos = 2,
  });

  /// Tiempo minimo entre dos cambios de fuente, en milisegundos.
  final int intervaloMinimoCambioMs;

  /// Separacion minima entre dos evaluaciones que cuentan como ciclo.
  final int intervaloEvaluacionMs;

  /// Ciclos consecutivos que debe aguantar una candidata antes de promoverla.
  final int ciclosConsecutivos;

  FuenteRumbo _actual = FuenteRumbo.ninguna;
  FuenteRumbo? _candidata;
  int _ciclos = 0;
  int? _ultimaEvaluacionMs;
  int? _ultimoCambioMs;

  /// Fuente que el arbitro mantiene ahora mismo.
  FuenteRumbo get actual => _actual;

  /// Decide que fuente debe devolverse en esta lectura.
  ///
  /// [candidata] es la primera fuente con dato vivo, por prioridad. [actualValida]
  /// dice si la fuente mantenida sigue teniendo valor; sirve para documentar la
  /// intencion, pero un fallo puntual NO cambia la fuente: se sigue devolviendo
  /// `_actual` (y el provider, si no tiene valor, reporta `retenido`).
  FuenteRumbo resolver({
    required FuenteRumbo candidata,
    required bool actualValida,
    required int ahoraMs,
  }) {
    // La primera fuente valida entra en el acto, sin esperar al intervalo de
    // evaluacion. Si no, un arranque con dos fixes seguidos (o dos lecturas en
    // el mismo milisegundo) dejaba el rumbo en `ninguna` hasta 100 ms despues.
    if (_actual == FuenteRumbo.ninguna &&
        candidata != FuenteRumbo.ninguna) {
      _ultimaEvaluacionMs = ahoraMs;
      _cambiar(candidata, ahoraMs);
      return _actual;
    }

    final ultima = _ultimaEvaluacionMs;
    if (ultima != null) {
      final delta = ahoraMs - ultima;
      // Reloj que retrocede (cambio de hora, reinicio de un test): se vuelve a
      // evaluar en vez de quedarse bloqueado para siempre.
      if (delta >= 0 && delta < intervaloEvaluacionMs) return _actual;
    }
    _ultimaEvaluacionMs = ahoraMs;

    if (candidata == _actual) {
      _candidata = null;
      _ciclos = 0;
      return _actual;
    }

    if (candidata == FuenteRumbo.ninguna) {
      _candidata = null;
      _ciclos = 0;
      // Ninguna fuente viva: se conserva la actual. El provider devuelve el
      // ultimo rumbo como `retenido`, que es lo que ve la UI.
      return _actual;
    }

    if (_candidata == candidata) {
      _ciclos++;
    } else {
      _candidata = candidata;
      _ciclos = 1;
    }

    final cambioPermitido = _ultimoCambioMs == null ||
        (ahoraMs - _ultimoCambioMs!) >= intervaloMinimoCambioMs;
    final confirmada = _ciclos >= ciclosConsecutivos;
    if (confirmada && cambioPermitido) {
      // `actualValida` no impide el cambio: tanto si la fuente vieja murio como
      // si sigue viva, una candidata confirmada y con el tiempo cumplido debe
      // entrar. Lo que evita el flapping es el doble requisito de ciclos + 1 s.
      _cambiar(candidata, ahoraMs);
    }
    return _actual;
  }

  void _cambiar(FuenteRumbo nueva, int ahoraMs) {
    if (nueva == _actual) return;
    final anterior = _actual;
    _actual = nueva;
    _ultimoCambioMs = ahoraMs;
    _candidata = null;
    _ciclos = 0;
    debugPrint('[NAV] Cambio de fuente: ${anterior.name} -> ${nueva.name}');
  }

  /// Fuerza un cambio de fuente sin esperar la histeresis.
  ///
  /// Se usa cuando la IMU pasa a dirigir el rumbo: si se esperasen dos ciclos y
  /// un segundo, el mapa se quedaria con el rumbo viejo justo al arrancar a
  /// andar o al empezar un giro. La histeresis sigue gobernando los relevos
  /// entre calle y GPS, que son los que oscilaban.
  void forzar(FuenteRumbo nueva, int ahoraMs) {
    if (nueva == _actual) return;
    _ultimaEvaluacionMs = ahoraMs;
    _cambiar(nueva, ahoraMs);
  }

  /// Olvida la fuente actual y cualquier candidata pendiente.
  void reiniciar() {
    _actual = FuenteRumbo.ninguna;
    _candidata = null;
    _ciclos = 0;
    _ultimaEvaluacionMs = null;
    _ultimoCambioMs = null;
  }
}

/// Fuente unica del rumbo del vehiculo.
///
/// Modelo hibrido con separacion estricta de responsabilidades:
///
///  * **POSICION**: la calcula solo el GPS (`navigation_mode_service`). Este
///    provider no mueve el vehiculo ni integra aceleracion.
///  * **RUMBO en recta y a mas de 3 m/s**: manda el curso sobre el suelo del GPS
///    (course-over-ground). La IMU se corrige suavemente hacia el, para que este
///    alineada cuando empiece una curva.
///  * **RUMBO en giro o a menos de 3 m/s**: manda el yaw integrado de la IMU, que
///    ve el giro completo a 50 Hz aunque el GPS solo entregue un fix por segundo.
///  * **Calle anclada** (`rumboCalle`): corrector absoluto cuando el vehiculo va
///    lento o parado. Su geometria OSM no tiene sentido de circulacion, asi que
///    se desambigua 180 grados contra el rumbo GPS/IMU antes de usarla.
///  * **Ruta OSRM**: respaldo ordenado cuando no hay curso GPS ni calle.
///
/// La IMU NUNCA decide la posicion. El sesgo del giroscopio se aprende solo con
/// el coche parado y con una velocidad de GPS conocida: un `speed == null` no se
/// interpreta como 0 ni dispara el aprendizaje.
///
/// Todo entra por metodos o por streams inyectables: no lee sensores ni GPS por
/// su cuenta, asi que se puede probar con datos sinteticos.
class HeadingProvider {
  HeadingProvider({this.reloj = _relojPared, HeadingArbiter? arbiter})
      : _arbiter = arbiter ?? HeadingArbiter();

  /// Reloj usado para medir la frescura de las muestras del giroscopio.
  ///
  /// Inyectable para que las pruebas no dependan del reloj real.
  final int Function() reloj;

  static int _relojPared() => DateTime.now().millisecondsSinceEpoch;

  final HeadingArbiter _arbiter;

  /// Lectura publicada a la UI en cada muestra del giroscopio.
  ///
  /// Permite que el mapa gire a ~50 Hz sin esperar al fix del GPS. El GPS y la
  /// geometria solo actualizan el estado; aqui se emite lo que hay que pintar.
  final ValueNotifier<LecturaRumbo> _rumbo = ValueNotifier<LecturaRumbo>(
    const LecturaRumbo(null, FuenteRumbo.ninguna),
  );

  ValueListenable<LecturaRumbo> get rumboListenable => _rumbo;

  // ---------------- umbrales ----------------

  /// Por debajo de esta velocidad el coche se considera parado para la IMU.
  static const double velocidadParadoMps = 0.5;

  /// Velocidad a partir de la cual manda el curso GPS (m/s).
  ///
  /// 2,5 m/s son 9 km/h: por encima de eso el bearing entre dos fixes ya es
  /// fiable y la EMA del curso gobierna el rumbo. Es el reparto estricto del
  /// plan maestro: en movimiento manda el GPS, no la IMU.
  static const double velocidadMandaGpsMps = 2.5;

  /// Velocidad por debajo de la cual el GPS suelta el rumbo y vuelve a mandar
  /// la IMU (m/s).
  ///
  /// 2,0 frente a 2,5 de entrada: la histeresis evita que la fuente parpadee
  /// cuando el GPS oscila alrededor del umbral (se midieron 197 cambios de
  /// fuente en 9,7 s con el selector anterior).
  static const double velocidadSueltaGpsMps = 2.0;

  /// Peso de la muestra nueva en la EMA del curso GPS.
  static const double _alfaEmaRumboGps = 0.4;

  /// Cambio de curso que se aplica de golpe, sin esperar a la EMA.
  ///
  /// Una esquina real cambia de rumbo decenas de grados entre dos fixes. Si se
  /// promediara, el mapa llegaria a la calle nueva tarde y por el lado viejo.
  static const double _saltoEmaRumboGpsGrados = 45.0;

  /// Una calle que se aparta mas de esto del rumbo de referencia se descarta:
  /// o es la calle vieja de una esquina, o el `geom` de OSM viene al reves.
  static const double maxDesacuerdoCalleGrados = 60.0;

  /// Tiempo minimo que queda bloqueada la calle anterior tras un giro real.
  ///
  /// El map-matching puede tardar uno o dos fixes en cambiar de calle, y una
  /// respuesta vieja de Supabase aun mas. Cuatro segundos cubren ese hueco y,
  /// pasado el bloqueo, la calle solo vuelve si su rumbo ya es otro.
  static const int _msBloqueoCallePostGiro = 4000;

  /// Ventana en la que se suma el yaw para detectar un giro real.
  static const int _ventanaGiroRealMs = 4000;

  /// Ventana del giro relativo publicado al matcher (~2,5 s).
  static const int _ventanaYawRecienteMs = 2500;

  /// Cambio de rumbo neto que ya es un cambio de calle, no ruido.
  ///
  /// El estado "en giro" exige 15 grados por segundo y no ve una esquina lenta
  /// a 5 grados por segundo; este acumulador si. El sesgo residual del
  /// giroscopio en marcha (del orden de 1 grado por segundo) queda muy por
  /// debajo: en 4 s suma 4 grados.
  static const double _giroRealGrados = 18.0;

  /// Diferencia de rumbo que identifica un anclaje de calle nuevo.
  static const double _gradosCalleNueva = 20.0;

  /// Solo se usa la calle anclada si esta a menos de estos metros.
  static const double distanciaAnclajeMaximaMetros = 20.0;

  /// Por debajo de esta velocidad no se genera un rumbo GPS nuevo.
  static const double velocidadMinimaRumboGpsMps = 0.8;

  /// Precisión a partir de la cual el fix no sirve para calcular rumbo.
  static const double precisionMaximaRumboMetros = 35.0;

  /// Ganancia del aprendizaje de sesgo con el coche parado.
  static const double _gananciaSesgo = 0.02;

  /// Tiempo minimo con el coche parado antes de aprender el sesgo.
  static const int _msParadoParaBias = 2000;

  /// Un giro real de mas de esto no se aprende como sesgo aunque el coche
  /// marque menos de 0,5 m/s: un paso de peatones tambien dura mas de 2 s.
  static const double _giroMaximoBiasGradosPorSegundo = 2.5;

  /// Por debajo de este giro el ruido del sensor no se integra.
  static const double _giroMuertoGradosPorSegundo = 0.4;

  /// Peso de la muestra nueva en el filtro EMA del yawRate.
  static const double _alfaYawRate = 0.3;

  /// Umbral para entrar en el estado "en giro", en grados por segundo.
  static const double giroEntradaGradosPorSegundo = 15.0;

  /// Tiempo que debe sostenerse el giro para entrar en "en giro".
  static const int giroEntradaSostenidoMs = 150;

  /// Umbral para salir de "en giro", en grados por segundo.
  static const double giroSalidaGradosPorSegundo = 8.0;

  /// Tiempo que debe sostenerse la calma para salir de "en giro".
  static const int giroSalidaSostenidoMs = 300;

  /// Una muestra de giroscopio mas vieja que esto no orienta el mapa.
  static const int _maxEdadGiroMs = 250;

  /// Puntos maximos de la ventana adaptativa.
  static const int _maxPuntos = 24;

  /// Distancia maxima que puede abarcar la ventana.
  static const double _ventanaMaximaMetros = 40.0;

  /// Antiguedad maxima de la ventana, en milisegundos.
  static const int _ventanaMaximaMs = 15000;

  /// Multiplicador del tamano de ventana: `L = k * v * dt`.
  static const double _factorVentana = 2.0;

  /// Anticipacion de la curvatura: segundos de recorrido que se adelantan.
  static const double _segundosAnticipacion = 1.0;

  /// Tope de la anticipacion por curvatura, en grados.
  static const double _anticipacionMaximaGrados = 25.0;

  /// Precision base para pesar posiciones sin `accuracy` declarada.
  static const double _precisionPesoBaseMetros = 15.0;

  /// Constante de decaimiento del peso por antiguedad, en segundos.
  static const double _pesoRecenciaSegundos = 4.0;

  /// Un salto mayor que estos metros en menos de [_ventanaSaltoMs] es un fix
  /// malo, no movimiento: se descarta y se reinicia el bufer.
  static const double _distanciaSaltoMinimaMetros = 80.0;

  /// Velocidad implicita por encima de la cual un desplazamiento es un salto.
  static const double _velocidadSaltoMps = 55.0;

  /// Ventana de tiempo en la que se evalua un salto.
  static const int _ventanaSaltoMs = 5000;

  /// Cuanto puede empeorar la precision antes de reiniciar el bufer.
  static const double _empeoramientoPrecisionMetros = 12.0;

  // ---------------- estado: geometria ----------------

  double? _rumboRuta;
  double? _rumboCalle;
  double? _distanciaAnclaje;

  // ---------------- estado: IMU ----------------

  double? _rumboImu;
  double _sesgoGradosPorSegundo = 0;
  int? _ultimoGiroMs;
  double? _yawRateEma;
  int? _paradoDesdeMs;
  bool _aprendiendoBias = false;
  int? _ultimoLogBiasMs;
  bool _logSignoHecho = false;

  bool _enGiro = false;
  int? _giroAltoDesdeMs;
  int? _giroBajoDesdeMs;

  /// Giro reciente acumulado (ms, grados), para detectar curvas lentas.
  final List<_MuestraGiroReal> _giroReal = <_MuestraGiroReal>[];

  /// Ventana de giro relativo publicada al matcher (no se vacia al detectar un
  /// giro: es justo cuando interesa).
  final List<_MuestraGiroReal> _yawReciente = <_MuestraGiroReal>[];

  /// Instante del ultimo giro real detectado por el acumulador.
  int? _ultimoGiroRealMs;

  /// Hasta cuando queda bloqueada la calle que habia antes del giro.
  int? _bloqueoCalleHastaMs;

  /// Rumbo de la calle descartada al girar.
  ///
  /// Se guarda el valor ya desambiguado. La calle no vuelve a corregir hasta
  /// que llega un anclaje con otro rumbo, aunque el bloqueo de tiempo expire:
  /// si no, una respuesta vieja devolveria el mapa al rumbo anterior.
  double? _calleDescartada;

  /// Ultimo rumbo de calle valido, aunque el anclaje actual no lo entregue.
  ///
  /// Sirve para descartar la calle correcta al detectar el giro, incluso si en
  /// ese fix el map-matching no devolvio geometria.
  double? _ultimaCalleConocida;

  // ---------------- estado: GPS ----------------

  final List<_PuntoRumbo> _puntos = <_PuntoRumbo>[];
  double? _velocidadMps;

  /// `true` si el ultimo fix traia `speed`. Si venia `null` no se aprende sesgo
  /// y la velocidad anterior se conserva: el coche no se asume parado.
  bool _velocidadDelFixConocida = false;

  double? _ultimoValido;

  /// Ultimo curso GPS valido, ya normalizado.
  ///
  /// Es la base del rumbo en recta y la referencia para desambiguar la calle.
  double? _ultimoRumboGps;

  /// Curso GPS suavizado con EMA. Es el rumbo que se aplica en movimiento.
  double? _rumboGpsEma;

  /// `true` cuando el selector esta en modo GPS (velocidad >= 2,5 m/s).
  ///
  /// Se mantiene hasta bajar de 2,0 m/s para no parpadear en el umbral.
  bool _gpsManda = false;

  /// Instante del ultimo log de curso GPS, para no inundar la traza.
  int? _ultimoLogGpsMs;

  /// Resultado de la ventana GPS, cacheado por fix.
  ///
  /// [leer] se llama en cada frame (~60 Hz) y tambien en cada muestra del
  /// giroscopio (~50 Hz). Reajustar la parabola en todas esas llamadas seria
  /// tirar CPU: el resultado solo cambia cuando llega un fix o cambia la
  /// velocidad, y ambos invalidan esta cache.
  double? _gpsCache;
  bool _gpsCacheValida = false;

  StreamSubscription<MuestraGiro>? _suscripcion;

  /// Rumbo IMU actual, solo para diagnostico y pruebas.
  double? get rumboImu => _rumboImu;

  /// Sesgo aprendido del giroscopio, en grados por segundo.
  double get sesgoGradosPorSegundo => _sesgoGradosPorSegundo;

  /// `true` si al menos llego una muestra del giroscopio.
  bool get giroscopioActivo => _ultimoGiroMs != null;

  /// `yawRate` ya filtrado por la EMA, solo para diagnostico y pruebas.
  @visibleForTesting
  double? get yawRateSuavizado => _yawRateEma;

  /// `true` si la maquina de estados considera que el coche esta doblando.
  bool get enGiro => _enGiro;

  /// Cambio de rumbo RELATIVO integrado en los ultimos ~2,5 s, en grados.
  ///
  /// No es un yaw absoluto: dice cuanto ha girado el coche respecto a hace un
  /// par de segundos. El matcher lo usa como pista de esquina; `null` si no hay
  /// muestras frescas del giroscopio.
  double? get deltaYawReciente {
    if (_yawReciente.isEmpty) return null;
    var suma = 0.0;
    for (final m in _yawReciente) {
      suma += m.grados;
    }
    return suma;
  }

  /// Fuente que mantiene el arbitro (no siempre la que devuelve `leer`, que
  /// puede caer a `retenido` si esa fuente se quedo sin valor).
  FuenteRumbo get fuenteArbitrada => _arbiter.actual;

  /// Curso GPS suavizado con EMA, o `null` si aun no hubo curso valido.
  double? get rumboGpsEma => _rumboGpsEma;

  /// `true` si el selector esta gobernado por el curso GPS (>= 2,5 m/s).
  bool get gpsManda => _gpsManda;

  /// Engancha un stream de giroscopio. Sustituye al anterior si lo hubiera.
  void conectarGiroscopio(Stream<MuestraGiro> muestras) {
    _suscripcion?.cancel();
    _suscripcion = muestras.listen(informarGiro, onError: (_) {});
  }

  Future<void> desconectarGiroscopio() async {
    await _suscripcion?.cancel();
    _suscripcion = null;
  }

  /// Libera la suscripcion y el notifier. La pantalla quita su listener antes.
  Future<void> dispose() async {
    await desconectarGiroscopio();
    _rumbo.dispose();
  }

  /// Integra una muestra del giroscopio y aprende el sesgo cuando esta parado.
  ///
  /// Orden deliberado:
  ///  1. El yawRate pasa por una EMA (α = 0,3) para que el ruido del sensor no
  ///     entre directo a una integral que se queda pegada.
  ///  2. Se actualiza el estado "en giro" con el valor ya filtrado.
  ///  3. `speed == null` NUNCA se trata como 0: si el fix no trae velocidad no
  ///     se aprende sesgo y se conserva la ultima velocidad conocida. A menos de
  ///     0,5 m/s SI se integra (el coche puede estar doblando al paso); lo que
  ///     no se hace es corregir con GPS.
  ///  4. El sesgo solo se aprende tras 2 s seguidos por debajo de 0,5 m/s, con
  ///     velocidad de GPS conocida y con un giro pequeno.
  void informarGiro(MuestraGiro muestra) {
    final anterior = _ultimoGiroMs;
    _ultimoGiroMs = muestra.ahoraMs;

    final crudo = muestra.gradosPorSegundo;
    if (!_logSignoHecho) {
      _logSignoHecho = true;
      debugPrint(
        '[NAV] Signo giroscopio: yaw=${crudo.toStringAsFixed(2)}°/s '
        '(positivo=derecha)',
      );
    }

    final dt = anterior == null
        ? null
        : (muestra.ahoraMs - anterior) / 1000.0;
    final dtValido = dt != null && dt > 0 && dt <= 0.5;
    if (!dtValido) {
      // Hueco o primer dato: la EMA arranca limpia en vez de promediar con una
      // muestra de hace medio segundo. El acumulador de giro tambien se
      // reinicia: sus muestras viejas ya no describen lo que hace el coche.
      _yawRateEma = crudo;
      _giroReal.clear();
    } else {
      final ema = _yawRateEma;
      _yawRateEma = ema == null ? crudo : ema * (1 - _alfaYawRate) + crudo * _alfaYawRate;
    }
    final suave = _yawRateEma ?? crudo;

    final velocidad = _velocidadMps;
    final parado = velocidad != null && velocidad < velocidadParadoMps;
    if (!parado) {
      _paradoDesdeMs = null;
      if (_aprendiendoBias) _aprendiendoBias = false;
    } else {
      _paradoDesdeMs ??= muestra.ahoraMs;
    }

    final aprendiendo = parado &&
        _velocidadDelFixConocida &&
        _paradoDesdeMs != null &&
        (muestra.ahoraMs - _paradoDesdeMs!) >= _msParadoParaBias;
    if (aprendiendo) {
      final limpioParaBias = suave - _sesgoGradosPorSegundo;
      if (limpioParaBias.abs() <= _giroMaximoBiasGradosPorSegundo) {
        _sesgoGradosPorSegundo = _sesgoGradosPorSegundo * (1 - _gananciaSesgo) +
            suave * _gananciaSesgo;
      }
      final ultimoLog = _ultimoLogBiasMs;
      if (!_aprendiendoBias ||
          ultimoLog == null ||
          muestra.ahoraMs - ultimoLog >= 2000) {
        _ultimoLogBiasMs = muestra.ahoraMs;
        debugPrint(
          '[NAV] Aprendiendo bias: '
          '${_sesgoGradosPorSegundo.toStringAsFixed(2)}',
        );
      }
    }
    _aprendiendoBias = aprendiendo;

    final limpio = suave - _sesgoGradosPorSegundo;
    _actualizarEstadoGiro(limpio, muestra.ahoraMs);

    if (dtValido) {
      final actual = _rumboImu;
      if (actual != null && limpio.abs() >= _giroMuertoGradosPorSegundo) {
        _rumboImu = normalizarGrados(actual + limpio * dt);
      }
      // El giro acumulado marca el cambio de calle. Ya no hay correccion
      // complementaria de la IMU con GPS/calle: por encima de 2,5 m/s manda el
      // curso GPS y por debajo la IMU integra libre (solo cae a calle/ruta si
      // no hay muestra fresca del giroscopio).
      _detectarGiroReal(limpio * dt, muestra.ahoraMs);
      _acumularYawReciente(limpio * dt, muestra.ahoraMs);
    }
    _publicarLectura(muestra.ahoraMs);
  }

  /// Suma el giro de los ultimos segundos y marca un cambio de calle real.
  ///
  /// El estado [enGiro] solo ve curvas de mas de 15 grados por segundo. Una
  /// esquina lenta a 5 grados por segundo no lo activa, pero cambia de calle
  /// igual: ese es el caso que dejaba que el anclaje viejo devolviera el rumbo.
  void _detectarGiroReal(double deltaGrados, int ahoraMs) {
    _giroReal.add(_MuestraGiroReal(ahoraMs, deltaGrados));
    while (_giroReal.isNotEmpty &&
        ahoraMs - _giroReal.first.ahoraMs > _ventanaGiroRealMs) {
      _giroReal.removeAt(0);
    }

    var suma = 0.0;
    for (final muestra in _giroReal) {
      suma += muestra.grados;
    }
    if (suma.abs() < _giroRealGrados) return;

    final repetido = _ultimoGiroRealMs != null &&
        ahoraMs - _ultimoGiroRealMs! < 1000;
    _ultimoGiroRealMs = ahoraMs;
    final hasta = ahoraMs + _msBloqueoCallePostGiro;
    if (_bloqueoCalleHastaMs == null || hasta > _bloqueoCalleHastaMs!) {
      _bloqueoCalleHastaMs = hasta;
    }
    final calle = _rumboCalle ?? _ultimaCalleConocida;
    if (calle != null) _calleDescartada = calle;

    // La ventana de posiciones anterior al giro ya no describe la direccion
    // actual. Sin borrarla, el corrector GPS lento seguiria comparando la IMU
    // recien girada con la cuerda de la calle de la que se viene y la tiraria
    // hacia atras durante un par de fixes.
    _puntos.clear();
    _gpsCache = null;
    _gpsCacheValida = false;
    _giroReal.clear();

    // Un giro sostenido dispara varias veces: solo se registra el primero para
    // no llenar el log, pero cada disparo renueva el bloqueo.
    if (!repetido) {
      debugPrint(
        '[NAV] Giro real: ${suma.toStringAsFixed(0)}° en '
        '${_ventanaGiroRealMs ~/ 1000} s, calle bloqueada',
      );
    }
  }

  /// Acumula el giro relativo en la ventana publicada al matcher.
  ///
  /// A diferencia de [_giroReal], esta ventana no se vacia al detectar un giro:
  /// el matcher necesita ver el angulo justo cuando se esta cruzando el nodo.
  void _acumularYawReciente(double deltaGrados, int ahoraMs) {
    _yawReciente.add(_MuestraGiroReal(ahoraMs, deltaGrados));
    while (_yawReciente.isNotEmpty &&
        ahoraMs - _yawReciente.first.ahoraMs > _ventanaYawRecienteMs) {
      _yawReciente.removeAt(0);
    }
  }

  /// Decide si el anclaje de calle actual puede seguir corrigiendo el rumbo.
  ///
  /// Tras un giro real el map-matching puede seguir devolviendo la calle
  /// anterior durante varios fixes, y el rumbo viejo tiraria de la IMU recien
  /// girada hasta devolverla a la esquina. Se descarta ese valor y solo se
  /// acepta un anclaje con otro rumbo; el bloqueo de [_msBloqueoCallePostGiro]
  /// da tiempo ademas a que llegue la respuesta nueva de la calle.
  bool _calleUsable(int ahoraMs, double calle) {
    final descartada = _calleDescartada;
    if (descartada == null) return true;

    final bloqueo = _bloqueoCalleHastaMs;
    if (bloqueo != null && ahoraMs < bloqueo) {
      // Durante el bloqueo no se acepta ninguna calle, ni la vieja ni un tramo
      // transversal que el map-matching pueda devolver a mitad de la esquina.
      return false;
    }

    if (deltaCorto(calle, descartada).abs() <= _gradosCalleNueva) {
      // Sigue siendo la calle de antes del giro: no puede devolver el rumbo.
      // Ni siquiera al expirar el bloqueo, porque el anclaje puede haberse
      // quedado viejo mas tiempo del previsto. Solo un rumbo distinto la
      // vuelve a habilitar.
      return false;
    }

    // Anclaje con otro rumbo: es la calle nueva y termina el bloqueo. Si el
    // map-matching parpadea, la comprobacion de desacuerdo con el rumbo que ya
    // se aplica en `leer` lo descarta igual.
    _calleDescartada = null;
    _bloqueoCalleHastaMs = null;
    return true;
  }

  /// Maquina de estados "en giro" con los umbrales de la especificacion.
  void _actualizarEstadoGiro(double yawRate, int ahoraMs) {
    final absoluto = yawRate.abs();
    if (!_enGiro) {
      if (absoluto > giroEntradaGradosPorSegundo) {
        _giroAltoDesdeMs ??= ahoraMs;
        if (ahoraMs - _giroAltoDesdeMs! >= giroEntradaSostenidoMs) {
          _enGiro = true;
          _giroAltoDesdeMs = null;
          _giroBajoDesdeMs = null;
          debugPrint(
            '[NAV] En giro: yaw=${yawRate.toStringAsFixed(1)}°/s',
          );
        }
      } else {
        _giroAltoDesdeMs = null;
      }
      return;
    }

    if (absoluto < giroSalidaGradosPorSegundo) {
      _giroBajoDesdeMs ??= ahoraMs;
      if (ahoraMs - _giroBajoDesdeMs! >= giroSalidaSostenidoMs) {
        _enGiro = false;
        _giroBajoDesdeMs = null;
        _giroAltoDesdeMs = null;
      }
    } else {
      _giroBajoDesdeMs = null;
    }
  }

  /// Registra un fix. [ahoraMs] debe ser un reloj monotono y consistente entre
  /// fixes (la ventana adaptativa solo usa diferencias).
  ///
  /// [accuracyMetros] es la precision horizontal de `geolocator`. Se usa como
  /// peso en el ajuste y para descartar/reiniciar la ventana cuando empeora.
  void informarFix({
    required LatLng posicion,
    required double? velocidadMps,
    required double? rumboGps,
    required int ahoraMs,
    double? accuracyMetros,
  }) {
    // `speed == null` no significa coche parado: se conserva la ultima
    // velocidad conocida. Solo un valor explicito actualiza el estado.
    _velocidadDelFixConocida = velocidadMps != null;
    if (velocidadMps != null) _velocidadMps = velocidadMps;

    // La ventana depende de las posiciones y de la velocidad: cualquier fix
    // nuevo invalida el resultado cacheado.
    _gpsCacheValida = false;

    if (rumboGps != null) {
      final curso = normalizarGrados(rumboGps);
      _ultimoRumboGps = curso;

      final velocidad = velocidadMps ?? _velocidadMps;

      // Histeresis por velocidad: en movimiento manda el GPS (>= 2,5 m/s) y
      // solo se suelta al bajar de 2,0 m/s. `speed == null` conserva el modo
      // actual en vez de asumir que el coche se ha parado.
      if (velocidad != null) {
        if (velocidad >= velocidadMandaGpsMps) {
          _gpsManda = true;
        } else if (velocidad < velocidadSueltaGpsMps) {
          _gpsManda = false;
        }
      }

      // Base de la IMU: si aun no tiene angulo, arranca con el ultimo curso
      // valido. Es solo una semilla; en movimiento se re-siembra mas abajo.
      _rumboImu ??= curso;

      if (_gpsManda) {
        final ema = _rumboGpsEma;
        if (ema == null) {
          _rumboGpsEma = curso;
        } else {
          final diferencia = deltaCorto(ema, curso);
          _rumboGpsEma = normalizarGrados(
            diferencia.abs() > _saltoEmaRumboGpsGrados
                ? curso
                : ema + diferencia * _alfaEmaRumboGps,
          );
        }

        // La IMU se re-siembra con el curso fiable mientras haya movimiento,
        // salvo en plena curva: el curso GPS va atrasado justo cuando el
        // giroscopio ya sabe hacia donde gira. Re-sembrar aqui borraba el giro
        // integrado y el map-matching se quedaba en la calle vieja, con la
        // flecha clavada en el vertice. Al terminar el giro se vuelve a sembrar.
        if (!_enGiro) _rumboImu = _rumboGpsEma;

        final ultimoLog = _ultimoLogGpsMs;
        if (ultimoLog == null || ahoraMs - ultimoLog >= 1000) {
          _ultimoLogGpsMs = ahoraMs;
          debugPrint(
            '[NAV] Rumbo GPS EMA: curso=${curso.toStringAsFixed(1)} '
            'ema=${_rumboGpsEma!.toStringAsFixed(1)} '
            'v=${velocidad?.toStringAsFixed(1) ?? '?'}',
          );
        }
      }
    }

    _agregarPuntoGps(
      posicion: posicion,
      ahoraMs: ahoraMs,
      accuracyMetros: accuracyMetros,
      velocidadMps: velocidadMps,
    );
  }

  void _agregarPuntoGps({
    required LatLng posicion,
    required int ahoraMs,
    required double? accuracyMetros,
    required double? velocidadMps,
  }) {
    final precision = accuracyMetros;
    final precisionMala =
        precision != null && precision > precisionMaximaRumboMetros;

    final ultimo = _puntos.isEmpty ? null : _puntos.last;
    var reiniciar = precisionMala;
    if (ultimo != null && !reiniciar) {
      final dtSegundos = (ahoraMs - ultimo.ahoraMs) / 1000.0;
      final distancia =
          LocationService.distanceBetween(ultimo.posicion, posicion);
      if (dtSegundos > 0 && dtSegundos * 1000 <= _ventanaSaltoMs) {
        final velocidadImplicita = distancia / dtSegundos;
        if (distancia > _distanciaSaltoMinimaMetros &&
            velocidadImplicita > _velocidadSaltoMps) {
          reiniciar = true;
        }
      } else if (dtSegundos * 1000 > _ventanaSaltoMs) {
        // Reenganche tras un tunel: la distancia no es un salto, pero la
        // ventana vieja tampoco sirve para medir la direccion de ahora.
        reiniciar = true;
      }

      final precisionAnterior = ultimo.accuracyMetros;
      if (!reiniciar &&
          precision != null &&
          precisionAnterior != null &&
          precision > precisionAnterior + _empeoramientoPrecisionMetros) {
        reiniciar = true;
      }
    }

    if (velocidadMps != null && velocidadMps < velocidadParadoMps) {
      // Parado: el "movimiento" es ruido del GPS y corromperia la ventana al
      // arrancar. Se conserva solo el punto actual como nueva base.
      _puntos
        ..clear()
        ..add(_PuntoRumbo(posicion, ahoraMs, precision));
      return;
    }

    if (reiniciar) {
      _puntos.clear();
      // Un fix con precision mala no se guarda ni como base: el siguiente fix
      // bueno arranca la ventana desde cero.
      if (!precisionMala) {
        _puntos.add(_PuntoRumbo(posicion, ahoraMs, precision));
      }
      return;
    }

    _puntos.add(_PuntoRumbo(posicion, ahoraMs, precision));
    while (_puntos.length > _maxPuntos) {
      _puntos.removeAt(0);
    }
    while (_puntos.length > 2) {
      final primero = _puntos.first;
      final lejos = LocationService.distanceBetween(primero.posicion, posicion) >
          _ventanaMaximaMetros;
      final viejo = ahoraMs - primero.ahoraMs > _ventanaMaximaMs;
      if (!lejos && !viejo) break;
      _puntos.removeAt(0);
    }
  }

  /// Siembra la IMU con el ultimo rumbo conocido (al aceptar un viaje).
  void sembrar(double? rumbo) {
    if (rumbo == null) return;
    final normalizado = normalizarGrados(rumbo);
    _ultimoValido = normalizado;
    _rumboImu = normalizado;
  }

  /// Actualiza las fuentes de mayor prioridad. Se llama una vez por fix/frame.
  void actualizarGeometria({
    double? rumboRuta,
    double? rumboCalle,
    double? distanciaAnclajeMetros,
  }) {
    _rumboRuta = rumboRuta == null ? null : normalizarGrados(rumboRuta);

    var calle = rumboCalle == null ? null : normalizarGrados(rumboCalle);
    // El `geom` de OSM no tiene direccion de circulacion: el backend lo recorta
    // con `ST_LineSubstring` y el bearing puede venir exactamente al reves. Se
    // elige la de las dos direcciones que coincide con el rumbo real.
    if (calle != null) {
      final referencia = _referenciaParaCalle();
      if (referencia != null && deltaCorto(referencia, calle).abs() > 90.0) {
        calle = normalizarGrados(calle + 180.0);
      }
    }
    _rumboCalle = calle;
    if (calle != null) _ultimaCalleConocida = calle;
    _distanciaAnclaje = distanciaAnclajeMetros;

    // La calle/ruta NO siembran `_rumboImu`: son referencias absolutas y
    // sembrar la IMU con ellas realimentaba la calle que ya se estaba aplicando
    // (la flecha confirmaba la calle equivocada en cada esquina). La IMU queda
    // como integrador relativo puro; solo el curso GPS puede darle un angulo
    // base, y `deltaYawReciente` es lo que se publica al matcher.
  }

  /// Rumbo de referencia para orientar la calle.
  ///
  /// En recta y con velocidad manda el curso GPS; en giro o a baja velocidad,
  /// la IMU. La calle solo tiene dos sentidos posibles, asi que cualquiera de
  /// los dos sirve para elegir el correcto antes de sumarle 180 grados.
  double? _referenciaParaCalle() {
    final velocidad = _velocidadMps;
    final gps = _ultimoRumboGps ?? _rumboPorVentana();
    if (velocidad == null || velocidad >= velocidadMandaGpsMps) {
      if (gps != null) return gps;
    }
    final imu = _rumboImu;
    if (imu != null) return imu;
    if (gps != null) return gps;
    return _ultimoValido;
  }

  /// Resuelve el rumbo a aplicar segun el reparto estricto por velocidad.
  ///
  /// [ahoraMs] debe estar en el mismo reloj que [MuestraGiro.ahoraMs] (pared por
  /// defecto). Si no se pasa, se usa [reloj]. Se compara en valor absoluto a
  /// proposito: un reloj equivocado (p. ej. el monotono del servicio) invalida
  /// la IMU y cae al respaldo, en vez de dejarla "fresca" para siempre.
  ///
  /// Reglas:
  ///  1. Con velocidad >= 2,5 m/s manda el curso GPS suavizado con EMA. La IMU
  ///     no orienta el mapa en movimiento: solo se re-siembra con el GPS.
  ///  2. Por debajo de 2,0 m/s (histeresis) manda la IMU si esta fresca. Si no
  ///     hay muestra reciente del giroscopio, cae a calle y ruta.
  ///  3. Sin curso GPS en movimiento: calle anclada, ruta OSRM, IMU y, por
  ///     ultimo, el rumbo retenido.
  LecturaRumbo leer({int? ahoraMs}) {
    final ahora = ahoraMs ?? reloj();

    final imu = _rumboImu;
    final ultimoGiro = _ultimoGiroMs;
    final imuFresca = imu != null &&
        ultimoGiro != null &&
        (ahora - ultimoGiro).abs() <= _maxEdadGiroMs;

    // Curso GPS: primero el EMA (el que se aplica), luego el ultimo curso crudo
    // y, si no hay, la ventana adaptativa de posiciones. Los tres son
    // course-over-ground, nunca IMU.
    final gps = _rumboGpsEma ?? _ultimoRumboGps ?? _rumboPorVentana();

    final calle = _rumboCalle;
    final distancia = _distanciaAnclaje;
    final calleValida = calle != null &&
        (distancia == null || distancia <= distanciaAnclajeMaximaMetros) &&
        _calleUsable(ahora, calle);
    // La calle se descarta si contradice de golpe al rumbo que ya se aplica:
    // calle vieja despues de una esquina o geometria OSM invertida.
    final referencia = _ultimoValido;
    final desacuerdoCalle = (calleValida && referencia != null)
        ? deltaCorto(referencia, calle).abs()
        : null;
    final calleConsistente = calleValida &&
        (desacuerdoCalle == null ||
            desacuerdoCalle <= maxDesacuerdoCalleGrados);

    final ruta = _rumboRuta;

    // Movimiento: manda el GPS. Parado: manda la IMU. El modo lo fija el fix
    // con histeresis 2,5/2,0; aqui solo se respeta.
    if (_gpsManda) {
      if (gps != null) return _publicar(gps, FuenteRumbo.gps, ahora);
      if (calleConsistente) return _publicar(calle, FuenteRumbo.calle, ahora);
      if (ruta != null) return _publicar(ruta, FuenteRumbo.ruta, ahora);
      if (imuFresca) return _publicar(imu, FuenteRumbo.imu, ahora);
    } else {
      if (imuFresca) return _publicar(imu, FuenteRumbo.imu, ahora);
      if (calleConsistente) return _publicar(calle, FuenteRumbo.calle, ahora);
      if (ruta != null) return _publicar(ruta, FuenteRumbo.ruta, ahora);
      if (gps != null) return _publicar(gps, FuenteRumbo.gps, ahora);
    }

    final ultimo = _ultimoValido;
    return LecturaRumbo(ultimo, FuenteRumbo.retenido, enGiro: _enGiro);
  }

  /// Registra el origen del rumbo en el arbitro (solo diagnostico) y devuelve
  /// la lectura normalizada. No aplica histeresis: la seleccion ya es estable
  /// por velocidad/giro y esperar dos ciclos solo retrasaria el giro.
  LecturaRumbo _publicar(double rumbo, FuenteRumbo fuente, int ahoraMs) {
    _arbiter.forzar(fuente, ahoraMs);
    return _registrar(rumbo, fuente);
  }

  /// Olvida todo el estado. Se usa al mover el pin o reiniciar la navegacion.
  void reiniciar() {
    _rumboRuta = null;
    _rumboCalle = null;
    _distanciaAnclaje = null;
    _rumboImu = null;
    _sesgoGradosPorSegundo = 0;
    _ultimoGiroMs = null;
    _yawRateEma = null;
    _paradoDesdeMs = null;
    _aprendiendoBias = false;
    _ultimoLogBiasMs = null;
    _logSignoHecho = false;
    _enGiro = false;
    _giroAltoDesdeMs = null;
    _giroBajoDesdeMs = null;
    _giroReal.clear();
    _yawReciente.clear();
    _ultimoGiroRealMs = null;
    _bloqueoCalleHastaMs = null;
    _calleDescartada = null;
    _ultimaCalleConocida = null;
    _puntos.clear();
    _velocidadMps = null;
    _velocidadDelFixConocida = false;
    _ultimoValido = null;
    _ultimoRumboGps = null;
    _gpsCache = null;
    _gpsCacheValida = false;
    _arbiter.reiniciar();
    _rumbo.value = const LecturaRumbo(null, FuenteRumbo.ninguna);
  }

  LecturaRumbo _registrar(double rumbo, FuenteRumbo fuente) {
    final normalizado = normalizarGrados(rumbo);
    _ultimoValido = normalizado;
    return LecturaRumbo(normalizado, fuente, enGiro: _enGiro);
  }

  /// Publica una lectura nueva solo si cambia algo visible.
  ///
  /// Sin esta comparacion, `ValueNotifier` avisaria a 50 Hz aunque el coche
  /// este parado y el rumbo no se mueva: la pantalla repintaria el mapa sin
  /// necesidad en cada muestra del sensor.
  void _publicarLectura(int ahoraMs) {
    final lectura = leer(ahoraMs: ahoraMs);
    final previa = _rumbo.value;
    if (previa.fuente == lectura.fuente &&
        previa.enGiro == lectura.enGiro &&
        ((previa.rumbo == null && lectura.rumbo == null) ||
            (previa.rumbo != null &&
                lectura.rumbo != null &&
                deltaCorto(previa.rumbo!, lectura.rumbo!).abs() < 0.05))) {
      return;
    }
    _rumbo.value = lectura;
  }

  // ---------------- respaldo GPS adaptativo ----------------

  /// Ventana adaptativa + ajuste cuadratico ponderado.
  ///
  /// La cuerda de dos puntos se sustituye por una parabola en coordenadas
  /// locales (este/norte) parametrizada por la distancia recorrida. El ajuste
  /// pesa cada posicion por su precision (`1/accuracy²`) y por su antiguedad
  /// (decaimiento exponencial), de modo que un fix reciente y bueno manda sobre
  /// uno viejo o con 30 m de error. La tangente en el ultimo punto es el rumbo,
  /// y su segunda derivada da la curvatura para la anticipacion.
  ///
  /// El resultado se cachea por fix: [leer] se llama por frame y este ajuste no
  /// cambia mientras no llegue una posicion nueva.
  double? _rumboPorVentana() {
    if (_gpsCacheValida) return _gpsCache;
    _gpsCacheValida = true;
    _gpsCache = _calcularRumboPorVentana();
    return _gpsCache;
  }

  double? _calcularRumboPorVentana() {
    final velocidad = _velocidadEfectivaMps();
    if (velocidad == null || velocidad < velocidadMinimaRumboGpsMps) {
      return null;
    }
    if (_puntos.length < 2) return null;

    final nuevo = _puntos.last;
    final ventana =
        (_factorVentana * velocidad * _intervaloSegundos())
            .clamp(5.0, 30.0)
            .toDouble();

    // Se camina hacia atras desde el fix mas reciente hasta cubrir la ventana.
    final seleccion = <_PuntoRumbo>[nuevo];
    var acumulado = 0.0;
    for (var i = _puntos.length - 2; i >= 0; i--) {
      acumulado += LocationService.distanceBetween(
        _puntos[i].posicion,
        _puntos[i + 1].posicion,
      );
      seleccion.insert(0, _puntos[i]);
      if (acumulado >= ventana) break;
    }
    if (seleccion.length < 2) return null;

    final total = LocationService.distanceBetween(
      seleccion.first.posicion,
      seleccion.last.posicion,
    );
    if (total < 1.0) return null;

    final ajuste = _ajustarVentana(seleccion, nuevo.ahoraMs);
    final cuerda = LocationService.bearingBetween(
      seleccion.first.posicion,
      seleccion.last.posicion,
    );
    // La cuerda es el rumbo medio de toda la ventana; la tangente del ajuste es
    // el rumbo instantaneo del final. En una esquina la cuerda todavía apunta a
    // la calle vieja y la tangente ya apunta a la nueva: promediarlas reparte
    // el giro entre muestras, que es justo lo que evita el escalon. En recta
    // ambas coinciden y el promedio no cambia nada.
    var rumbo = ajuste == null
        ? cuerda
        : normalizarGrados(
            ajuste.rumbo + 0.5 * deltaCorto(ajuste.rumbo, cuerda),
          );

    final curvatura = ajuste?.curvaturaGradosPorMetro;
    if (curvatura != null) {
      final mira = (velocidad * _segundosAnticipacion)
          .clamp(5.0, 15.0)
          .toDouble();
      // Si la ventana ya dobla, el coche esta DENTRO de la curva y la tangente
      // ya adelanta el giro; sumar mas curvatura lo pasaria de largo.
      final peso = (1 - _giroDeLaVentana().abs() / 60.0).clamp(0.0, 1.0);
      // Curvatura positiva = giro a la izquierda (antihorario); en rumbo
      // geografico eso RESTA grados.
      final anticipacion = (-curvatura * mira * peso)
          .clamp(-_anticipacionMaximaGrados, _anticipacionMaximaGrados)
          .toDouble();
      rumbo = normalizarGrados(rumbo + anticipacion);
    }

    return rumbo;
  }

  /// Ajusta una parabola ponderada a la ventana y devuelve la tangente en el
  /// ultimo punto mas la curvatura.
  _AjusteVentana? _ajustarVentana(List<_PuntoRumbo> puntos, int ahoraMs) {
    if (puntos.length < 3) return null;

    final origen = puntos.first.posicion;
    final cosLat = math.cos(origen.latitude * math.pi / 180.0);
    final xs = <double>[];
    final ys = <double>[];
    final distancias = <double>[];
    var acumulado = 0.0;
    for (var i = 0; i < puntos.length; i++) {
      final p = puntos[i].posicion;
      xs.add((p.longitude - origen.longitude) * 111320.0 * cosLat);
      ys.add((p.latitude - origen.latitude) * 111320.0);
      if (i > 0) {
        acumulado += LocationService.distanceBetween(
          puntos[i - 1].posicion,
          puntos[i].posicion,
        );
      }
      distancias.add(acumulado);
    }
    final total = distancias.last;
    if (total < 1.0) return null;

    // Pesos: precision y recencia. Se normalizan para que la matriz no crezca
    // con la cantidad de puntos.
    final pesos = <double>[];
    var sumaPesos = 0.0;
    for (var i = 0; i < puntos.length; i++) {
      final edadSegundos = math.max(0.0, (ahoraMs - puntos[i].ahoraMs) / 1000.0);
      final recencia = math.exp(-edadSegundos / _pesoRecenciaSegundos);
      final precision = (puntos[i].accuracyMetros ?? _precisionPesoBaseMetros)
          .clamp(3.0, precisionMaximaRumboMetros)
          .toDouble();
      final peso = recencia / (precision * precision);
      pesos.add(peso);
      sumaPesos += peso;
    }
    if (sumaPesos <= 0) return null;
    for (var i = 0; i < pesos.length; i++) {
      pesos[i] /= sumaPesos;
    }

    // u = s - 1, con s la distancia recorrida normalizada. Asi el ultimo punto
    // cae en u = 0 y la derivada en ese punto es directamente el coeficiente
    // lineal. Mejora mucho el condicionamiento del sistema.
    var s0 = 0.0;
    var s1 = 0.0;
    var s2 = 0.0;
    var s3 = 0.0;
    var s4 = 0.0;
    var tx0 = 0.0;
    var tx1 = 0.0;
    var tx2 = 0.0;
    var ty0 = 0.0;
    var ty1 = 0.0;
    var ty2 = 0.0;

    for (var i = 0; i < puntos.length; i++) {
      final u = distancias[i] / total - 1.0;
      final u2 = u * u;
      final w = pesos[i];
      s0 += w;
      s1 += w * u;
      s2 += w * u2;
      s3 += w * u2 * u;
      s4 += w * u2 * u2;
      tx0 += w * xs[i];
      tx1 += w * u * xs[i];
      tx2 += w * u2 * xs[i];
      ty0 += w * ys[i];
      ty1 += w * u * ys[i];
      ty2 += w * u2 * ys[i];
    }

    final matriz = <List<double>>[
      <double>[s0, s1, s2],
      <double>[s1, s2, s3],
      <double>[s2, s3, s4],
    ];
    final coefX = _resolver3(matriz, <double>[tx0, tx1, tx2]);
    final coefY = _resolver3(matriz, <double>[ty0, ty1, ty2]);
    if (coefX == null || coefY == null) return null;

    final dx = coefX[1];
    final dy = coefY[1];
    final rapidez = math.sqrt(dx * dx + dy * dy);
    if (rapidez < 1e-6) return null;

    final rumbo = normalizarGrados(math.atan2(dx, dy) * 180.0 / math.pi);

    final ddx = 2 * coefX[2];
    final ddy = 2 * coefY[2];
    // En coordenadas este/norte, positivo = giro a la izquierda.
    final cruz = dx * ddy - dy * ddx;
    final curvatura = (cruz / (rapidez * rapidez * rapidez)) /
        total *
        180.0 /
        math.pi;
    if (!curvatura.isFinite || curvatura.abs() > 30.0) {
      return _AjusteVentana(rumbo, null);
    }
    return _AjusteVentana(rumbo, curvatura);
  }

  /// Resuelve un sistema 3x3 por eliminacion de Gauss con pivote parcial.
  List<double>? _resolver3(List<List<double>> m, List<double> v) {
    final a = <List<double>>[
      <double>[m[0][0], m[0][1], m[0][2], v[0]],
      <double>[m[1][0], m[1][1], m[1][2], v[1]],
      <double>[m[2][0], m[2][1], m[2][2], v[2]],
    ];

    for (var col = 0; col < 3; col++) {
      var pivote = col;
      for (var fila = col + 1; fila < 3; fila++) {
        if (a[fila][col].abs() > a[pivote][col].abs()) pivote = fila;
      }
      if (a[pivote][col].abs() < 1e-12) return null;
      if (pivote != col) {
        final temporal = a[col];
        a[col] = a[pivote];
        a[pivote] = temporal;
      }
      final divisor = a[col][col];
      for (var c = col; c < 4; c++) {
        a[col][c] /= divisor;
      }
      for (var fila = 0; fila < 3; fila++) {
        if (fila == col) continue;
        final factor = a[fila][col];
        if (factor.abs() < 1e-15) continue;
        for (var c = col; c < 4; c++) {
          a[fila][c] -= factor * a[col][c];
        }
      }
    }

    return <double>[a[0][3], a[1][3], a[2][3]];
  }

  /// Cambio de rumbo entre la primera y la segunda mitad de la ventana.
  ///
  /// Cerca de 0 la ventana es recta (o una curva suave); cerca de 90 el coche ya
  /// esta doblando dentro de la ventana y la tangente, por si sola, adelanta el
  /// giro. Sirve para que la anticipacion no empuje el rumbo mas alla del
  /// vertice.
  double _giroDeLaVentana() {
    if (_puntos.length < 3) return 0;
    final a = _puntos.first.posicion;
    final b = _puntos[_puntos.length ~/ 2].posicion;
    final c = _puntos.last.posicion;
    return deltaCorto(
      LocationService.bearingBetween(a, b),
      LocationService.bearingBetween(b, c),
    );
  }

  double _intervaloSegundos() {
    if (_puntos.length < 2) return 1.0;
    final ms = _puntos.last.ahoraMs - _puntos[_puntos.length - 2].ahoraMs;
    final segundos = (ms <= 0 ? 1000 : ms) / 1000.0;
    return segundos.clamp(0.2, 3.0).toDouble();
  }

  double? _velocidadEfectivaMps() {
    final medida = _velocidadMps;
    if (medida != null && medida > 0) return medida;
    if (_puntos.length < 2) return medida;
    final a = _puntos[_puntos.length - 2];
    final b = _puntos.last;
    final dt = (b.ahoraMs - a.ahoraMs) / 1000.0;
    if (dt <= 0.2) return medida;
    return LocationService.distanceBetween(a.posicion, b.posicion) / dt;
  }

  // ---------------- utilidades de sensores ----------------

  /// Proyecta el vector del giroscopio sobre la vertical y lo pasa a variacion
  /// de rumbo (positiva = sentido horario).
  ///
  /// [ax], [ay], [az] son la gravedad medida por el acelerometro en coordenadas
  /// del dispositivo: en reposo apuntan hacia arriba, sea cual sea el montaje
  /// del telefono. Asi no hace falta suponer que el movil va plano ni vertical.
  static double yawRateVertical({
    required double gx,
    required double gy,
    required double gz,
    required double ax,
    required double ay,
    required double az,
  }) {
    final modulo = math.sqrt(ax * ax + ay * ay + az * az);
    if (modulo < 1e-6) return 0.0;
    final ux = ax / modulo;
    final uy = ay / modulo;
    final uz = az / modulo;
    // Regla de la mano derecha: positivo = antihorario visto desde arriba.
    // El rumbo geografico crece en sentido horario, de ahi el signo negativo.
    final antihorario = gx * ux + gy * uy + gz * uz;
    return -antihorario * 180.0 / math.pi;
  }
}
