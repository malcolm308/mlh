import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import 'trace_matcher.dart';

/// Resultado de encajar una posición GPS sobre la ruta.
class PuntoRuta {
  const PuntoRuta({
    required this.posicion,
    required this.posicionCruda,
    required this.tramo,
    required this.fraccion,
    required this.distanciaMetros,
    required this.confiable,
    required this.enRuta,
  });

  /// Posición que se DIBUJA y que sigue la cámara.
  ///
  /// Si [enRuta] es `true`, cae sobre la polilínea (ruta o calle); si no, es la
  /// posición real filtrada, sin inventar una calle.
  final LatLng posicion;

  /// Posición de entrada, ya filtrada y sin encajar. La usa el detector de
  /// desvíos: si le diéramos la encajada, la distancia perpendicular sería
  /// siempre cero.
  final LatLng posicionCruda;

  /// Índice del tramo de la geometría usada.
  final int tramo;

  /// Posición dentro del tramo: 0 en el vértice inicial, 1 en el final.
  final double fraccion;

  /// Distancia del GPS a la posición dibujada, en metros.
  final double distanciaMetros;

  /// `true` cuando el GPS estaba dentro del umbral de entrada.
  final bool confiable;

  /// `true` si el vehículo se considera sobre la ruta/calle.
  final bool enRuta;
}

/// Candidata evaluada al encajar el vehículo, para diagnóstico.
class CandidataMatch {
  const CandidataMatch({
    required this.tramo,
    required this.distanciaMetros,
    required this.diferenciaRumboGrados,
    required this.score,
    required this.conectada,
    this.motivo,
    this.edgeId,
    this.nombreCalle,
    this.posterior,
  });

  /// Índice del tramo de la polilínea (o `0` en modo grafo).
  final int tramo;
  final double distanciaMetros;
  final double? diferenciaRumboGrados;

  /// Puntuación combinada: menor es mejor. En el motor Viterbi es `-emisión`.
  final double score;
  final bool conectada;
  final String? motivo;

  /// Identificador de la arista en el grafo local, si aplica.
  final int? edgeId;

  /// Nombre OSM de la calle, si el backend lo entregó.
  final String? nombreCalle;

  /// Probabilidad posterior (0–1) de esta arista tras forward-backward.
  final double? posterior;

  String get idCalle => nombreCalle ?? 'tramo $tramo';

  @override
  String toString() {
    final dif = diferenciaRumboGrados == null
        ? 'dRumbo=?'
        : 'dRumbo=${diferenciaRumboGrados!.toStringAsFixed(0)}°';
    final estado = motivo == null ? 'ok' : 'RECHAZADA: $motivo';
    final post = posterior == null
        ? ''
        : ' p=${posterior!.toStringAsFixed(2)}';
    return '$idCalle d=${distanciaMetros.toStringAsFixed(1)}m $dif '
        'score=${score.toStringAsFixed(1)}$post '
        '${conectada ? 'conectada' : 'NO conectada'} ($estado)';
  }
}

/// Diagnóstico completo de un fix del matcher.
///
/// Es lo que se escribe en `TrazaFichero` como `[MATCH]`: sin esto no se puede
/// saber por qué una esquina eligió la calle equivocada.
class DiagnosticoMatch {
  const DiagnosticoMatch({
    required this.matcher,
    required this.versionGeometria,
    required this.longitudGeometria,
    required this.avance,
    required this.dActual,
    required this.sigmaLat,
    required this.sigmaLong,
    required this.rumboGps,
    required this.rumboImu,
    required this.deltaYaw,
    required this.rumboMovimiento,
    required this.giroImu,
    required this.precisionMala,
    required this.candidatas,
    required this.posterior,
    required this.congelado,
    required this.motivo,
    required this.enRuta,
    required this.edgeId,
    required this.nombreCalle,
  });

  final String matcher;
  final int versionGeometria;
  final double longitudGeometria;
  final double avance;
  final double dActual;
  final double sigmaLat;
  final double sigmaLong;
  final double? rumboGps;
  final double? rumboImu;
  final double? deltaYaw;
  final double? rumboMovimiento;
  final bool giroImu;
  final bool precisionMala;
  final List<CandidataMatch> candidatas;
  final double posterior;
  final bool congelado;
  final String motivo;
  final bool enRuta;
  final int edgeId;
  final String? nombreCalle;

  /// Línea única para `TrazaFichero`.
  String get linea {
    final b = StringBuffer('[MATCH] matcher=$matcher ')
      ..write('geom=$versionGeometria/${longitudGeometria.toStringAsFixed(0)}m ')
      ..write('avance=${avance.toStringAsFixed(1)} ')
      ..write('d=${dActual.toStringAsFixed(1)} ')
      ..write('sigma=${sigmaLat.toStringAsFixed(1)}/'
          '${sigmaLong.toStringAsFixed(1)} ')
      ..write('rumboGps=${rumboGps?.toStringAsFixed(0) ?? '?'} ')
      ..write('rumboImu=${rumboImu?.toStringAsFixed(0) ?? '?'} ')
      ..write('dYaw=${deltaYaw?.toStringAsFixed(0) ?? '?'} ')
      ..write('rumboMov=${rumboMovimiento?.toStringAsFixed(0) ?? '?'} ')
      ..write('giroImu=${giroImu ? 'si' : 'no'} ')
      ..write('precisionMala=${precisionMala ? 'si' : 'no'} ')
      ..write('posterior=${posterior.toStringAsFixed(2)} ')
      ..write('congelado=${congelado ? 'si' : 'no'} ')
      ..write('edge=$edgeId calle=${nombreCalle ?? '?'} ')
      ..write('enRuta=${enRuta ? 'si' : 'no'} motivo=$motivo');
    for (final c in candidatas.take(5)) {
      b.write(' | $c');
    }
    return b.toString();
  }
}

/// Map-matching de la POSICIÓN del vehículo.
///
/// Tres modos, misma API pública:
///
///  * **ruta**: hay polilínea de viaje. El Viterbi decide la arista lógica
///    sobre los steps/ruta, pero el avance visual se calcula con el fix actual
///    y una ventana de progreso en metros (`[s−10, s+v·dt·1.5+25]`). El
///    marcador NUNCA retrocede por una confirmación tardía.
///  * **grafo**: chofer libre con malla local (`nodos`, `aristas`, `oneway`).
///    Solo se cambia de arista si la posterior supera 0.8, la traza no es
///    ambigua y el coche ya salió del cruce. Mientras se confirma, la
///    geometría de dibujo se alarga con la arista candidata para cruzar el nodo
///    sin frenarse.
///  * **calle**: respaldo cuando el backend aún no expone el grafo. Proyecta
///    sobre la polilínea de una sola calle, igual que antes, pero con avance
///    monótono y sin heurísticas de "tramo+1".
///
/// La IMU entra solo como giro relativo en el diagnostico (`dYaw`/`giroImu`).
/// El rumbo que decide es el curso GPS o, en su defecto, el rumbo del
/// movimiento entre fixes: nunca un yaw absoluto de la IMU ni el bearing de la
/// calle que ya se esta aplicando (eso confirmaba la calle equivocada).
class MapMatchingService {

  /// Correcciones de navegacion en validacion de campo (solo build de prueba).
  static bool correccionesPrueba = false;
  // ---------------- umbrales de entrada/salida ----------------

  /// Distancia máxima para ENTRAR en la ruta, en metros.
  static const double distanciaEntradaRutaMetros = 20.0;

  /// Tope de la distancia de entrada cuando el GPS declara mucha imprecisión.
  static const double distanciaEntradaMaximaMetros = 35.0;

  /// Distancia a partir de la cual se SALE de la ruta, en metros.
  static const double distanciaSalidaRutaMetros = 30.0;

  /// Tope de la distancia de salida cuando el GPS declara mucha imprecisión.
  static const double distanciaSalidaMaximaMetros = 45.0;

  /// Distancia máxima para considerar el encaje "confiable".
  static const double distanciaMaximaMetros = distanciaEntradaRutaMetros;

  /// Diferencia de rumbo (grados) que se tolera en una intersección.
  static const double rumboMaximoGrados = 60.0;

  /// `sigma` (metros) a partir del cual el fix se considera impreciso.
  static const double precisionMalaMetros = 25.0;

  /// Velocidad (m/s) mínima para creer el curso GPS.
  static const double velocidadRumboGpsMetrosPorSegundo = 2.5;

  /// Por debajo de 0,8 m/s (2,9 km/h) se considera que el coche esta parado.
  static const double velocidadMinimaMetrosPorSegundo = 0.8;

  // ---------------- ventana y confusión ----------------

  /// Fixes de la ventana deslizante.
  static const int fixesVentana = 8;

  /// Retardo fijo de la decisión lógica, en fixes (~3 s a 1 Hz).
  static const int retardoFixes = 2;

  /// Posterior mínima para comprometer un cambio de arista.
  static const double posteriorConfirmacion = 0.8;

  /// Posterior RELAJADA para confirmar el cambio en un cruce ya salido.
  ///
  /// Diagnostico de trazas en intersecciones: con posterior 0.24, sigma 48 m
  /// y sin rumbo utilizable, el gate estricto (0.8 y sin ambiguo) mantenia la
  /// arista previa 3 fixes (retardoFixes) DESPUES de que el coche ya habia
  /// girado; el marcador seguia dibujando la calle vieja y `CinematicaVisual`
  /// extrapolaba el cruce con el rumbo anterior. En un cruce lo que
  /// desambigua no es el posterior (el multipath lo hunde), es la topologia:
  /// si el coche ya salio del nodo hacia la arista conectada y va en marcha,
  /// el cambio se confirma con este umbral relajado. Con GPS impreciso
  /// (`sigma >= precisionMalaMetros * 1.5`) NO se relaja: cualquier candidata
  /// es una apuesta.
  static const double posteriorConfirmacionCruce = 0.45;

  /// Distancia al cruce que hay que superar antes de confirmar el cambio.
  /// 10 m (antes 15): el coche ya salio del nodo y la candidata conectada
  /// suele estar clara; 15 m sumaban un fix entero mas de calle vieja.
  static const double salidaCruceMetros = 10.0;

  /// Distancia al final de la arista actual a partir de la cual se compone
  /// la cadena de dibujo (actual + candidata conectada).
  static const double distanciaCadenaMetros = 40.0;

  /// Margen extra de avance en un fix. Antes 25 m: permitia saltos de media
  /// cuadra en un solo fix justo en el cruce.
  static const double margenVentanaAvanceM = 15.0;

  /// Separación mínima entre nodos para no considerar que dos aristas son el
  /// mismo cruce (1.5× la separación típica de nodos OSM).
  static const double separacionNodosMetros = 10.0;

  /// Distancia máxima para componer una cadena de dibujo entre dos aristas.
  static const double unionMaximaMetros = 30.0;

  /// Radio por debajo del cual no se cambia de arista aunque el fix esté cerca.
  static const double radioAmbiguoMetros = 8.0;

  // ---------------- estado ----------------

  List<LatLng> _ruta = const [];
  List<double> _acumulado = const [];

  RedTraza? _red;
  ModoMatching _modo = ModoMatching.ninguno;

  final DecisorTraza _decisor = DecisorTraza();

  int _version = 0;

  double _s = 0.0;
  int _tramo = 0;
  double _fraccion = 0.0;
  bool _sSembrado = false;

  LatLng? _ultimoAjuste;
  LatLng? _ultimaEntrada;
  int? _ultimoFixMs;

  bool _enRuta = false;

  List<CandidataMatch> _ultimoDiagnostico = const [];
  DiagnosticoMatch? _ultimoDiagnosticoMatch;
  String _ultimoMotivo = '';
  int _secuenciaDiagnostico = 0;

  /// Identificador de la ultima publicacion de diagnostico.
  ///
  /// Permite al servicio escribir `[MATCH]` exactamente una vez por encaje,
  /// aunque el mismo fix pase por `_calcularPosicionAnclada` y por
  /// `_recalcularObjetivo`, o aunque una respuesta de Supabase fuerce otro
  /// calculo con la misma posicion.
  int get idUltimoDiagnostico => _secuenciaDiagnostico;

  AristaTraza? _aristaActual;
  AristaTraza? _aristaPendiente;
  bool _congelado = false;
  int _fixesFueraRuta = 0;
  int _fixesReenganche = 0;

  List<FixTraza> _ventana = <FixTraza>[];
  double? _rumboMovimiento;
  double? _deltaYaw;
  double? _rumboGps;
  double? _rumboImu;
  bool _giroImu = false;
  double _sigmaLat = 20;
  double _sigmaLong = 20;

  /// Geometría vigente, de solo lectura.
  List<LatLng> get geometria => _ruta;

  /// `true` si hay una polilínea con al menos dos puntos.
  bool get tieneRuta => _ruta.length >= 2;

  /// `true` si el vehículo se considera sobre la ruta/calle.
  bool get enRuta => _enRuta;

  /// Top de candidatas del último fix.
  List<CandidataMatch> get ultimoDiagnostico => _ultimoDiagnostico;

  /// Diagnóstico completo del último fix.
  DiagnosticoMatch? get ultimoDiagnosticoMatch => _ultimoDiagnosticoMatch;

  /// Motivo de la última elección o rechazo.
  String get ultimoMotivo => _ultimoMotivo;

  /// Modo activo.
  ModoMatching get modo => _modo;

  /// Longitud total de la polilínea, en metros.
  double get longitudMetros => _acumulado.isEmpty ? 0.0 : _acumulado.last;

  /// Último punto dibujado que caía sobre la polilínea.
  LatLng? get ultimoAjuste => _ultimoAjuste;

  /// Avance (metros desde el origen) del punto [tramo] + [fraccion].
  double avanceDe(int tramo, double fraccion) {
    if (_ruta.length < 2) return 0.0;
    final i = tramo.clamp(0, _ruta.length - 2);
    final t = fraccion.clamp(0.0, 1.0);
    final base = _acumulado[i];
    return base + (_acumulado[i + 1] - base) * t;
  }

  /// Tramo y fracción que corresponden a [s] metros desde el origen.
  (int, double) tramoEnAvance(double s) {
    final ultimo = _ruta.length - 2;
    if (ultimo < 0) return (0, 0.0);
    final v = s.clamp(0.0, _acumulado.last);
    var lo = 0;
    var hi = ultimo;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_acumulado[mid + 1] < v) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final base = _acumulado[lo];
    final largo = _acumulado[lo + 1] - base;
    final t = largo <= 1e-6 ? 0.0 : ((v - base) / largo).clamp(0.0, 1.0);
    return (lo, t);
  }

  /// Punto de la polilínea a [s] metros del origen.
  LatLng puntoEnAvance(double s) {
    if (_ruta.length < 2) {
      return _ruta.isEmpty ? const LatLng(0, 0) : _ruta.first;
    }
    final (i, t) = tramoEnAvance(s);
    return _puntoEnTramo(i, t);
  }

  /// Rumbo del segmento que contiene [s], en grados (0 = norte).
  double rumboEnAvance(double s) {
    if (_ruta.length < 2) return 0.0;
    final (i, _) = tramoEnAvance(s);
    return rumboTramo(i);
  }

  /// Rumbo del tramo [tramo], en grados (0 = norte).
  double rumboTramo(int tramo) {
    if (_ruta.length < 2) return 0.0;
    final i = tramo.clamp(0, _ruta.length - 2);
    return rumboEntre(_ruta[i], _ruta[i + 1]);
  }

  /// Distancia lateral con signo de [p] respecto al tramo [tramo]+[fraccion].
  double lateralDe(LatLng p, int tramo, double fraccion) {
    if (_ruta.length < 2) return 0.0;
    final i = tramo.clamp(0, _ruta.length - 2);
    final a = _ruta[i];
    final b = _ruta[i + 1];
    const m = 111320.0;
    final cosLat = math.cos((a.latitude + b.latitude) / 2 * math.pi / 180);
    var dx = (b.longitude - a.longitude) * m * cosLat;
    var dy = (b.latitude - a.latitude) * m;
    final largo = math.sqrt(dx * dx + dy * dy);
    if (largo < 1e-6) return 0.0;
    dx /= largo;
    dy /= largo;
    final rx = (p.longitude - a.longitude) * m * cosLat;
    final ry = (p.latitude - a.latitude) * m;
    // Producto cruz en (este, norte): positivo = derecha del avance.
    return dy * rx - dx * ry;
  }

  /// Proyección global de [p]: `(avance, lateral)` o `null` sin polilínea.
  (double, double)? proyectarAvance(LatLng p) {
    if (_ruta.length < 2) return null;
    final (i, t, _) = _mejorTramo(p, 0, _ruta.length - 2);
    return (avanceDe(i, t), lateralDe(p, i, t));
  }

  // ---------------- configuración de la red ----------------

  /// Sustituye la ruta de referencia (modo ruta).
  void actualizarRuta(List<LatLng> ruta) {
    if (ruta.length < 2) {
      if (_modo == ModoMatching.ruta) limpiar();
      return;
    }
    if (_modo == ModoMatching.ruta && _mismaRuta(_ruta, ruta)) return;

    final referencia = _ultimaEntrada ?? _ultimoAjuste ?? ruta.first;
    _ruta = List<LatLng>.unmodifiable(ruta);
    _reconstruirAcumulado();
    _red = RedTraza.desdeRuta(_ruta);
    _modo = ModoMatching.ruta;
    _version++;
    _ventana = <FixTraza>[];
    _aristaActual = null;
    _aristaPendiente = null;
    _congelado = false;
    _fixesFueraRuta = 0;
    _fixesReenganche = 0;
    _enRuta = false;
    _sSembrado = false;

    // La ruta nueva (recalculo) arranca en la posicion del coche. Se busca la
    // proyeccion SOLO en los primeros ~150 m: en una ruta que se cruza o pasa
    // dos veces cerca del punto, la proyeccion global podia caer en la rama
    // lejana y el marcador saltaba a otra parte del trazado.
    var hastaInicio = _ruta.length - 2;
    for (var k = 0; k < _ruta.length - 1; k++) {
      if (_acumulado[k] > 150.0) {
        hastaInicio = math.max(0, k - 1);
        break;
      }
    }
    final (i, t, _) = _mejorTramo(referencia, 0, hastaInicio);
    _s = avanceDe(i, t);
    _tramo = i;
    _fraccion = t;
    _sSembrado = true;

    _ultimoDiagnostico = const [];
    _ultimoDiagnosticoMatch = null;
    _ultimoMotivo = 'geometria de ruta actualizada';
  }

  /// Activa el grafo vial local (modo libre).
  ///
  /// Devuelve `false` si el JSON no trae malla suficiente; en ese caso el
  /// llamador debe seguir usando `actualizarRuta` con la calle anclada.
  bool actualizarGrafo(Map<String, dynamic>? json) {
    final red = RedTraza.desdeJson(json);
    if (red == null) {
      if (_modo == ModoMatching.grafo) _modo = ModoMatching.ninguno;
      return false;
    }

    final anterior = _aristaActual;
    final pendienteAnterior = _aristaPendiente;
    final ventanaPrevia = _ventana;

    AristaTraza? buscarMisma(AristaTraza? ref) {
      if (ref == null) return null;
      for (final a in red.aristas) {
        if (a.clave == ref.clave) return a;
      }
      // Misma calle y mismo sentido por geometria: el id local de nodo puede
      // haber cambiado entre respuestas sin que la calle sea otra.
      if (ref.calleId == null) return null;
      for (final a in red.aristas) {
        if (a.calleId != ref.calleId) continue;
        if (distanciaMetros(a.inicio, ref.inicio) <= 2.0 &&
            distanciaMetros(a.fin, ref.fin) <= 2.0) {
          return a;
        }
      }
      return null;
    }

    final conservada = buscarMisma(anterior);
    final pendienteConservada = buscarMisma(pendienteAnterior);

    _red = red;
    _modo = ModoMatching.grafo;
    _version++;
    _congelado = false;
    _fixesFueraRuta = 0;
    _fixesReenganche = 0;

    if (conservada != null) {
      // Misma arista fisica: NO se pierde la ventana Viterbi ni el avance.
      // Antes cada refresco del grafo (cada 2 s en marcha) dejaba
      // `_aristaActual = null` si cambiaban los ids y el matcher tenia que
      // reelegir calle por emision justo al entrar a un cruce.
      final pendiente =
          (pendienteConservada != null &&
                  pendienteConservada.clave != conservada.clave)
              ? pendienteConservada
              : null;
      final nuevaRuta = pendiente != null
          ? _cadena(conservada, pendiente)
          : conservada.geometria;
      final mismaGeom = _mismaRuta(_ruta, nuevaRuta);
      _aristaActual = conservada;
      _aristaPendiente = pendiente;
      _ruta = List<LatLng>.unmodifiable(nuevaRuta);
      _reconstruirAcumulado();
      if (!mismaGeom) {
        final ref = _ultimoAjuste ?? _ultimaEntrada;
        if (ref != null && _ruta.length >= 2) {
          final (i, t, _) = _mejorTramo(ref, 0, _ruta.length - 2);
          _s = avanceDe(i, t);
          _tramo = i;
          _fraccion = t;
          _sSembrado = true;
        } else {
          _s = 0;
          _sSembrado = false;
        }
      }
      // Se conserva la ventana: son fixes reales recientes y se pueden
      // reevaluar contra la red nueva sin volver a empezar.
      _ventana = ventanaPrevia;
    } else {
      _aristaActual = null;
      _aristaPendiente = null;
      _ventana = <FixTraza>[];
      _ruta = const [];
      _acumulado = const [];
      _s = 0;
      _tramo = 0;
      _fraccion = 0;
      _sSembrado = false;
      _enRuta = false;
    }
    _ultimoDiagnostico = const [];
    _ultimoDiagnosticoMatch = null;
    _ultimoMotivo = 'grafo local actualizado (${red.aristas.length} aristas)';
    return true;
  }

  /// Vuelve al modo de una sola calle (sin grafo) con [ruta] como geometría.
  void usarCalle(List<LatLng> ruta) {
    _red = null;
    _modo = ModoMatching.ninguno;
    _aristaActual = null;
    _aristaPendiente = null;
    actualizarRuta(ruta);
    _modo = ruta.length >= 2 ? ModoMatching.calle : ModoMatching.ninguno;
    _red = null;
  }

  /// Olvida toda la geometría y el estado.
  void limpiar() {
    _ruta = const [];
    _acumulado = const [];
    _red = null;
    _modo = ModoMatching.ninguno;
    _version++;
    _ventana = <FixTraza>[];
    _s = 0;
    _tramo = 0;
    _fraccion = 0;
    _sSembrado = false;
    _ultimoAjuste = null;
    _ultimaEntrada = null;
    _ultimoFixMs = null;
    _enRuta = false;
    _ultimoDiagnostico = const [];
    _ultimoDiagnosticoMatch = null;
    _ultimoMotivo = '';
    _aristaActual = null;
    _aristaPendiente = null;
    _congelado = false;
    _fixesFueraRuta = 0;
    _fixesReenganche = 0;
  }

  // ---------------- encaje por fix ----------------

  /// Encaja [crudo] sobre la red vigente.
  ///
  /// [crudo] debe ser la posición YA filtrada por `FiltroGps`: el matcher
  /// corrige la calle, no el ruido del sensor.
  PuntoRuta ajustar(
    LatLng crudo, {
    double? rumbo,
    double? rumboImu,
    bool giroImu = false,
    double? precisionMetros,
    double? sigmaLatMetros,
    double? sigmaLongMetros,
    double? deltaYawGrados,
    double? velocidadKmh,
    int? ahoraMs,
  }) {
    final entradaPrevia = _ultimaEntrada;
    _ultimaEntrada = crudo;
    _rumboGps = rumbo;
    _rumboImu = rumboImu;
    _giroImu = giroImu;
    _deltaYaw = deltaYawGrados;

    final ahora = ahoraMs ?? DateTime.now().millisecondsSinceEpoch;
    final dtS = _ultimoFixMs == null
        ? 0.0
        : ((ahora - _ultimoFixMs!) / 1000.0).clamp(0.0, 4.0);
    _ultimoFixMs = ahora;

    final velocidadMps = math.max(0.0, (velocidadKmh ?? 0.0) / 3.6);
    final sigmaBase = math.max(
      8.0,
      precisionMetros ?? _sigmaLat.clamp(8.0, 120.0),
    );
    _sigmaLat = math.max(8.0, sigmaLatMetros ?? sigmaBase);
    _sigmaLong = math.max(8.0, sigmaLongMetros ?? sigmaBase);

    _rumboMovimiento = _rumboDelMovimiento(entradaPrevia, crudo);

    // El modo grafo no necesita una polilinea precargada: la primera arista la
    // elige el decisor sobre la malla y a partir de ahi se dibuja su geometria.
    // Exigir `_ruta.length >= 2` aqui dejaba el matcher libre sin candidatas y
    // devolvia siempre la posicion cruda (`sin geometria de matching`).
    if (_modo == ModoMatching.ninguno ||
        (_modo != ModoMatching.grafo && _ruta.length < 2)) {
      final vacio = PuntoRuta(
        posicion: crudo,
        posicionCruda: crudo,
        tramo: 0,
        fraccion: 0.0,
        distanciaMetros: 0.0,
        confiable: false,
        enRuta: false,
      );
      _publicarDiagnostico(
        crudo: crudo,
        dActual: double.infinity,
        posterior: 0,
        motivo: 'sin geometria de matching',
        candidatas: const [],
        enRuta: false,
      );
      return vacio;
    }

    _ventana.add(FixTraza(
      posicion: crudo,
      sigma: math.max(_sigmaLat, _sigmaLong),
      ms: ahora,
      rumbo: _rumboRobusto(rumbo, _rumboMovimiento, velocidadMps, sigmaBase),
      velocidadMps: velocidadMps,
    ));
    while (_ventana.length > fixesVentana) {
      _ventana.removeAt(0);
    }

    switch (_modo) {
      case ModoMatching.ruta:
        return _ajustarRuta(
          crudo,
          dtS: dtS,
          velocidadMps: velocidadMps,
          sigma: sigmaBase,
        );
      case ModoMatching.grafo:
        return _ajustarGrafo(
          crudo,
          dtS: dtS,
          velocidadMps: velocidadMps,
          sigma: sigmaBase,
        );
      case ModoMatching.calle:
      case ModoMatching.ninguno:
        return _ajustarCalle(crudo, dtS: dtS, velocidadMps: velocidadMps, sigma: sigmaBase);
    }
  }

  /// Avanza [metros] por la ruta desde el punto encajado [punto].
  LatLng avanzar(PuntoRuta punto, double metros) {
    if (!punto.enRuta || _ruta.length < 2 || metros <= 0) return punto.posicion;

    var tramo = punto.tramo.clamp(0, _ruta.length - 2);
    var fraccion = punto.fraccion.clamp(0.0, 1.0);
    var restante = metros;

    while (restante > 0 && tramo < _ruta.length - 1) {
      final largo = distanciaMetros(_ruta[tramo], _ruta[tramo + 1]);
      if (largo < 1e-6) {
        tramo++;
        fraccion = 0.0;
        continue;
      }
      final disponible = largo * (1.0 - fraccion);
      if (restante < disponible) {
        fraccion += restante / largo;
        restante = 0.0;
      } else {
        restante -= disponible;
        tramo++;
        fraccion = 0.0;
      }
    }

    if (tramo >= _ruta.length - 1) return _ruta.last;
    return _puntoEnTramo(tramo, fraccion);
  }

  // ---------------- modos ----------------

  PuntoRuta _ajustarRuta(
    LatLng crudo, {
    required double dtS,
    required double velocidadMps,
    required double sigma,
  }) {
    final resultados = _decisor.ejecutar(
      _red!,
      _ventana,
      centroAvance: _s,
      ventanaAvance: math.max(200.0, velocidadMps * 12),
      claveActual: _aristaActual?.clave,
    );
    final decision = _decisionRetardada(resultados);

    final entrada = _umbralEntrada(sigma);
    final salida = _umbralSalida(sigma);

    final sAnterior = _s;
    final sNuevo = _avanceEnVentana(
      crudo,
      dtS: dtS,
      velocidadMps: velocidadMps,
      sMin: _s - 10.0,
      sMax: _s + velocidadMps * dtS * 1.5 + margenVentanaAvanceM,
    );
    _s = math.max(_s, sNuevo);

    // La arista logica cambia con posterior alta y sin ambiguedad, o con la
    // regla de cruce (coche ya salio del nodo en marcha: ver
    // [posteriorConfirmacionCruce]). El avance visual ya se movio arriba:
    // esto no retrasa el marcador.
    final aristaDecision = decision.arista;
    if (aristaDecision != null) {
      if (_aristaActual == null) {
        _aristaActual = aristaDecision;
      } else if (aristaDecision.clave != _aristaActual!.clave) {
        final salio = _salioDelCruce(crudo, _aristaActual!, aristaDecision);
        final confirma = (decision.posterior >= posteriorConfirmacion &&
                !decision.ambiguo &&
                salio) ||
            _confirmaEnCruce(decision, salio,
                velocidadMps: velocidadMps, sigma: sigma);
        _congelado = !confirma;
        if (confirma) {
          _aristaActual = aristaDecision;
        }
      } else {
        _congelado = false;
      }
    }

    final (tramo, fraccion) = tramoEnAvance(_s);
    _tramo = tramo;
    _fraccion = fraccion;

    final punto = puntoEnAvance(_s);
    final dReal = distanciaMetros(crudo, punto);
    final dGlobal = distanciaMetros(crudo, puntoEnAvance(_proyectarGlobal(crudo)));

    _actualizarEnRuta(dReal, dGlobal, entrada, salida);

    final motivo = _motivoRuta(decision, sAnterior, dtS);
    _publicarDiagnostico(
      crudo: crudo,
      dActual: dReal,
      posterior: decision.posterior,
      motivo: motivo,
      candidatas: _candidatasDe(decision, paraRuta: true),
      enRuta: _enRuta,
    );

    if (!_enRuta) {
      _ultimoAjuste = null;
      return PuntoRuta(
        posicion: crudo,
        posicionCruda: crudo,
        tramo: _tramo,
        fraccion: _fraccion,
        distanciaMetros: dReal,
        confiable: false,
        enRuta: false,
      );
    }

    _ultimoAjuste = punto;
    return PuntoRuta(
      posicion: punto,
      posicionCruda: crudo,
      tramo: _tramo,
      fraccion: _fraccion,
      distanciaMetros: dReal,
      confiable: dReal <= entrada,
      enRuta: true,
    );
  }

  PuntoRuta _ajustarGrafo(
    LatLng crudo, {
    required double dtS,
    required double velocidadMps,
    required double sigma,
  }) {
    final red = _red!;
    final resultados = _decisor.ejecutar(
      red,
      _ventana,
      claveActual: _aristaActual?.clave,
    );
    final decision = (correccionesPrueba && resultados.isNotEmpty)
        ? resultados.last
        : _decisionRetardada(resultados);

    final entrada = _umbralEntrada(sigma);
    final salida = _umbralSalida(sigma);

    final elegida = decision.arista;
    var motivo = 'sin candidata';
    if (elegida != null) {
      if (_aristaActual == null) {
        _aristaActual = elegida;
        _aristaPendiente = null;
        _congelado = false;
        _ruta = List<LatLng>.unmodifiable(elegida.geometria);
        _reconstruirAcumulado();
        _sSembrado = false;
        motivo = 'arista inicial del grafo';
      } else if (elegida.clave != _aristaActual!.clave) {
        final salio = _salioDelCruce(crudo, _aristaActual!, elegida);
        final rumboRef = _rumboGps ?? _rumboMovimiento ?? _rumboImu;
        final rumboOk = rumboRef == null ||
            diferenciaAngular(elegida.rumbo, rumboRef) <= 110.0;
        final mismaCalle = _aristaActual!.calleId != null &&
            _aristaActual!.calleId == elegida.calleId;
        final confirmaPrueba = correccionesPrueba &&
            salio &&
            velocidadMps >= velocidadRumboGpsMetrosPorSegundo &&
            sigma < precisionMalaMetros * 1.5 &&
            rumboOk &&
            (mismaCalle || decision.posterior >= 0.10);
        final confirma = confirmaPrueba ||
            (decision.posterior >= posteriorConfirmacion &&
                !decision.ambiguo &&
                salio) ||
            _confirmaEnCruce(decision, salio,
                velocidadMps: velocidadMps, sigma: sigma);
        if (confirma) {
          _aristaActual = elegida;
          _aristaPendiente = null;
          _congelado = false;
          _ruta = List<LatLng>.unmodifiable(elegida.geometria);
          _reconstruirAcumulado();
          _sSembrado = false;
          motivo = 'cambio de calle confirmado (${elegida.nombre ?? 'sin nombre'})'
              ' (cruce en marcha)';
        } else {
          _congelado = true;
          motivo = decision.ambiguo
              ? 'cruce ambiguo: se mantiene la arista previa'
              : 'esperando posterior/salida del cruce';
        }
      } else {
        _congelado = false;
        motivo = 'se conserva la arista';
      }
    }

    // Cadena de dibujo: aunque la arista logica no haya confirmado todavia,
    // si el coche se acerca al final de la actual se engancha la mejor arista
    // conectada para que el marcador recorra el giro por geometria real y no
    // tenga que extrapolar en recta (`_cruzaNodo`).
    if (_aristaActual != null) _componerCadenaCruce(crudo, decision);

    // Avance visual sobre la geometria de dibujo (arista actual o cadena).
    final sProyectado = _proyectarGlobal(crudo);
    if (!_sSembrado) {
      _s = sProyectado;
      _sSembrado = true;
    } else {
      final maximo = _s + velocidadMps * dtS * 1.5 + margenVentanaAvanceM;
      _s = math.max(_s, math.min(sProyectado, maximo));
    }
    final (tramo, fraccion) = tramoEnAvance(_s);
    _tramo = tramo;
    _fraccion = fraccion;

    final punto = puntoEnAvance(_s);
    final dReal = distanciaMetros(crudo, punto);
    final dGlobal = distanciaMetros(crudo, puntoEnAvance(sProyectado));
    _actualizarEnRuta(dReal, dGlobal, entrada, salida);

    _publicarDiagnostico(
      crudo: crudo,
      dActual: dReal,
      posterior: decision.posterior,
      motivo: motivo,
      candidatas: _candidatasDe(decision, paraRuta: false),
      enRuta: _enRuta,
    );

    if (!_enRuta) {
      _ultimoAjuste = null;
      return PuntoRuta(
        posicion: crudo,
        posicionCruda: crudo,
        tramo: _tramo,
        fraccion: _fraccion,
        distanciaMetros: dReal,
        confiable: false,
        enRuta: false,
      );
    }

    _ultimoAjuste = punto;
    return PuntoRuta(
      posicion: punto,
      posicionCruda: crudo,
      tramo: _tramo,
      fraccion: _fraccion,
      distanciaMetros: dReal,
      confiable: dReal <= entrada,
      enRuta: true,
    );
  }

  /// Modo de respaldo: una sola polilínea (calle anclada de `/geo/calle-cercana`
  /// sin grafo). Sin heurísticas de "tramo+1": solo proyección y avance
  /// monótono dentro de la ventana de progreso.
  PuntoRuta _ajustarCalle(
    LatLng crudo, {
    required double dtS,
    required double velocidadMps,
    required double sigma,
  }) {
    final entrada = _umbralEntrada(sigma);
    final salida = _umbralSalida(sigma);

    final sGlobal = _proyectarGlobal(crudo);
    final sNuevo = _avanceEnVentana(
      crudo,
      dtS: dtS,
      velocidadMps: velocidadMps,
      sMin: _s - 10.0,
      sMax: _s + velocidadMps * dtS * 1.5 + margenVentanaAvanceM,
    );
    _s = math.max(_s, sNuevo);
    final (tramo, fraccion) = tramoEnAvance(_s);
    _tramo = tramo;
    _fraccion = fraccion;

    final punto = puntoEnAvance(_s);
    final dReal = distanciaMetros(crudo, punto);
    _actualizarEnRuta(dReal, distanciaMetros(crudo, puntoEnAvance(sGlobal)),
        entrada, salida);

    _publicarDiagnostico(
      crudo: crudo,
      dActual: dReal,
      posterior: _enRuta ? 1.0 : 0.0,
      motivo: _enRuta ? 'calle anclada' : 'fuera de la calle anclada',
      candidatas: const [],
      enRuta: _enRuta,
    );

    if (!_enRuta) {
      _ultimoAjuste = null;
      return PuntoRuta(
        posicion: crudo,
        posicionCruda: crudo,
        tramo: _tramo,
        fraccion: _fraccion,
        distanciaMetros: dReal,
        confiable: false,
        enRuta: false,
      );
    }

    _ultimoAjuste = punto;
    return PuntoRuta(
      posicion: punto,
      posicionCruda: crudo,
      tramo: _tramo,
      fraccion: _fraccion,
      distanciaMetros: dReal,
      confiable: dReal <= entrada,
      enRuta: true,
    );
  }

  // ---------------- avance y salida ----------------

  /// Progreso del fix actual dentro de la ventana de metros.
  ///
  /// Un fix retrasado no hace retroceder el marcador. Si la diferencia es
  /// coherente durante [3] fixes (un giro en U real), se reengancha la base.
  double _avanceEnVentana(
    LatLng crudo, {
    required double dtS,
    required double velocidadMps,
    required double sMin,
    required double sMax,
  }) {
    final sGlobal = _proyectarGlobal(crudo);
    if (!_sSembrado) {
      _sSembrado = true;
      _fixesReenganche = 0;
      return sGlobal;
    }

    var mejorS = sMin;
    var mejorD = double.infinity;
    final desde = math.max(0, sMin);
    final hasta = math.min(_acumulado.last, sMax);
    for (var i = 0; i < _ruta.length - 1; i++) {
      final inicio = _acumulado[i];
      final fin = _acumulado[i + 1];
      if (fin < desde || inicio > hasta) continue;
      final (t, d) = proyectarEnSegmento(crudo, _ruta[i], _ruta[i + 1]);
      if (d < mejorD) {
        mejorD = d;
        mejorS = inicio + (fin - inicio) * t;
      }
    }
    if (!mejorD.isFinite) mejorS = sMax.clamp(sMin, _acumulado.last);

    // Reenganche explicito: el GPS se ha ido muy atras de forma sostenida.
    if (sGlobal < _s - 30.0) {
      _fixesReenganche++;
    } else {
      _fixesReenganche = 0;
    }
    if (_fixesReenganche >= 3) {
      _fixesReenganche = 0;
      _motivoReenganche = true;
      return sGlobal;
    }
    _motivoReenganche = false;
    return mejorS;
  }

  bool _motivoReenganche = false;

  void _actualizarEnRuta(
    double dReal,
    double dGlobal,
    double entrada,
    double salida,
  ) {
    final limite = math.max(entrada, math.min(salida, _sigmaLat * 2.5));
    if (dReal <= limite) {
      _fixesFueraRuta = 0;
      _enRuta = true;
      return;
    }
    // Un fix aislado no suelta el encaje; dos seguidos o un error enorme sí.
    if (dReal > limite * 2.0 || _fixesFueraRuta >= 1) {
      _fixesFueraRuta++;
      _enRuta = false;
    } else {
      _fixesFueraRuta++;
      _enRuta = true;
    }
    if (dGlobal <= limite) _enRuta = true;
  }

  bool _debeComponerCadena(LatLng crudo) {
    final actual = _aristaActual;
    if (actual == null) return false;
    final dFin = distanciaMetros(crudo, actual.fin);
    final (_, d) = _proyectarEnArista(crudo, actual);
    return dFin <= distanciaCadenaMetros || d > _umbralEntrada(_sigmaLat);
  }

  /// Mantiene `_ruta = actual + mejor candidata conectada` cuando el coche se
  /// acerca al nodo final.
  ///
  /// El avance sobre la cadena sigue siendo continuo (el prefijo es la arista
  /// actual), asi que el marcador entra al giro siguiendo la geometria de la
  /// calle nueva aunque el matcher aun no haya confirmado la arista logica.
  void _componerCadenaCruce(LatLng crudo, MatchTraza decision) {
    if (correccionesPrueba) {
      _componerCadenaPrueba(crudo);
      return;
    }
    final actual = _aristaActual;
    final red = _red;
    if (actual == null || red == null) return;
    if (!_debeComponerCadena(crudo)) return;

    AristaTraza? pendiente;
    if (decision.arista != null &&
        decision.arista!.clave != actual.clave &&
        red.conecta(actual, decision.arista!)) {
      pendiente = decision.arista;
    }
    if (pendiente == null) {
      for (final c in decision.candidatas) {
        if (c.arista.clave != actual.clave && red.conecta(actual, c.arista)) {
          pendiente = c.arista;
          break;
        }
      }
    }
    if (pendiente == null) {
      final salidas = red.salientes[actual.nodoFin] ?? const <int>[];
      final rumboRef = _rumboGps ?? _rumboMovimiento ?? _rumboImu;
      double? mejor;
      for (final id in salidas) {
        if (id < 0 || id >= red.aristas.length) continue;
        final cand = red.aristas[id];
        if (cand.clave == actual.clave) continue;
        final d = _proyectarEnArista(crudo, cand).$2;
        final dif = rumboRef == null
            ? 0.0
            : diferenciaAngular(cand.rumbo, rumboRef);
        final puntaje = d + dif * 0.25;
        if (mejor == null || puntaje < mejor) {
          mejor = puntaje;
          pendiente = cand;
        }
      }
    }
    if (pendiente == null) return;

    final cambioPendiente = _aristaPendiente?.clave != pendiente.clave;
    if (!cambioPendiente && _aristaPendiente != null) return;
    _aristaPendiente = pendiente;
    final cadena = _cadena(actual, pendiente);
    if (cadena.length < 2) return;
    _ruta = List<LatLng>.unmodifiable(cadena);
    _reconstruirAcumulado();
    if (cambioPendiente && _s > 0) {
      // Si cambio la rama candidata, se acota la proyeccion del fix al tramo
      // ya recorrido: nunca salta de golpe al final de la cadena.
      final sProy = _proyectarGlobal(crudo);
      final piso = math.min(math.max(0.0, _s - 5.0), _acumulado.last);
      final tope = math.max(
        piso,
        math.min(_acumulado.last, _s + _umbralEntrada(_sigmaLat)),
      );
      _s = sProy.clamp(piso, tope);
      final (t, f) = tramoEnAvance(_s);
      _tramo = t;
      _fraccion = f;
    }
    _sSembrado = true;
  }

  /// Cadena de dibujo multiarista para el build de prueba: cubre 80-120 m
  /// hacia adelante siguiendo la adyacencia y el rumbo, sin retroceder ni
  /// quedarse en una arista corta de OSM.
  void _componerCadenaPrueba(LatLng crudo) {
    final actual = _aristaActual;
    final red = _red;
    if (actual == null || red == null) return;
    final rumboRef = _rumboGps ?? _rumboMovimiento ?? _rumboImu;
    bool esReversa(AristaTraza prev, AristaTraza cand) {
      if (cand.nodoFin != prev.nodoInicio) return false;
      if (diferenciaAngular(cand.rumbo, prev.rumbo) <= 120.0) return false;
      return cand.calleId == prev.calleId;
    }

    final elegidas = <AristaTraza>[actual];
    var ultima = actual;
    var largoTotal = actual.largo;
    for (var paso = 0; paso < 10 && largoTotal < 100.0; paso++) {
      final salidas = red.salientes[ultima.nodoFin] ?? const <int>[];
      AristaTraza? mejor;
      double? mejorScore;
      for (final id in salidas) {
        if (id < 0 || id >= red.aristas.length) continue;
        final cand = red.aristas[id];
        if (cand.clave == ultima.clave) continue;
        if (esReversa(ultima, cand)) continue;
        final (_, d) = _proyectarEnArista(crudo, cand);
        final dif = rumboRef == null
            ? 0.0
            : diferenciaAngular(cand.rumbo, rumboRef);
        if (rumboRef != null && dif > 125.0) continue;
        final mismaCalle = cand.calleId != null &&
            cand.calleId == ultima.calleId;
        final score = d * 0.6 + dif * 0.35 + (mismaCalle ? -8.0 : 0.0);
        if (mejorScore == null || score < mejorScore) {
          mejorScore = score;
          mejor = cand;
        }
      }
      if (mejor == null) break;
      elegidas.add(mejor);
      ultima = mejor;
      largoTotal += mejor.largo;
    }
    if (elegidas.length < 2) return;
    final geom = <LatLng>[...actual.geometria];
    for (final e in elegidas.skip(1)) {
      if (distanciaMetros(geom.last, e.inicio) <= unionMaximaMetros) {
        geom.addAll(e.geometria.skip(1));
      } else {
        geom.addAll(e.geometria);
      }
    }
    if (_mismaRuta(_ruta, geom)) return;
    _aristaPendiente = elegidas[1];
    _ruta = List<LatLng>.unmodifiable(geom);
    _reconstruirAcumulado();
    final sProy = _proyectarGlobal(crudo);
    final piso = math.min(math.max(0.0, _s - 5.0), _acumulado.last);
    final techo = math.max(
      piso,
      math.min(_acumulado.last, _s + _umbralEntrada(_sigmaLat)),
    );
    _s = sProy.clamp(piso, techo);
    final (t, f) = tramoEnAvance(_s);
    _tramo = t;
    _fraccion = f;
    _sSembrado = true;
  }

  bool _salioDelCruce(LatLng crudo, AristaTraza anterior, AristaTraza nueva) {
    final separacion = math.max(
      salidaCruceMetros,
      separacionNodosMetros * 1.5,
    );
    final dCruce = distanciaMetros(crudo, anterior.fin);
    final (t, _) = _proyectarEnArista(crudo, nueva);
    final avanceNuevo = t * nueva.largo;
    return dCruce >= separacion || avanceNuevo >= separacion;
  }

  /// Regla de cruce: confirma el cambio de arista aunque el posterior sea
  /// bajo o la decision ambigua.
  ///
  /// Solo se relaja cuando el coche ya salio del cruce hacia la nueva arista
  /// (la topologia ya decidio), va en marcha (parado no hay maniobra que
  /// leer) y el GPS no declara precision mala: con sigma grande, relajar el
  /// gate seria cambiar de calle por ruido. Ver [posteriorConfirmacionCruce].
  bool _confirmaEnCruce(
    MatchTraza decision,
    bool salio, {
    required double velocidadMps,
    required double sigma,
  }) {
    if (!salio || decision.arista == null) return false;
    if (velocidadMps < velocidadRumboGpsMetrosPorSegundo) return false;
    if (sigma >= precisionMalaMetros * 1.5) return false;
    return decision.posterior >= posteriorConfirmacionCruce;
  }

  (double, double) _proyectarEnArista(LatLng p, AristaTraza arista) {
    var mejorT = 0.0;
    var mejorD = double.infinity;
    var recorrido = 0.0;
    for (var i = 0; i < arista.geometria.length - 1; i++) {
      final a = arista.geometria[i];
      final b = arista.geometria[i + 1];
      final (t, d) = proyectarEnSegmento(p, a, b);
      if (d < mejorD) {
        mejorD = d;
        mejorT = arista.largo <= 1e-6
            ? 0.0
            : ((recorrido + distanciaMetros(a, b) * t) / arista.largo)
                .clamp(0.0, 1.0);
      }
      recorrido += distanciaMetros(a, b);
    }
    return (mejorT, mejorD);
  }

  List<LatLng> _cadena(AristaTraza actual, AristaTraza siguiente) {
    final geom = <LatLng>[...actual.geometria];
    if (distanciaMetros(geom.last, siguiente.inicio) <= unionMaximaMetros) {
      geom.addAll(siguiente.geometria.skip(1));
    } else {
      geom.addAll(siguiente.geometria);
    }
    return geom;
  }

  MatchTraza _decisionRetardada(List<MatchTraza> resultados) {
    if (resultados.isEmpty) {
      return const MatchTraza(
        arista: null,
        t: 0,
        distancia: double.infinity,
        posterior: 0,
        ambiguo: false,
        candidatas: <CandidataTraza>[],
      );
    }
    final retardo = math.min(retardoFixes, math.max(0, resultados.length - 1));
    return resultados[math.max(0, resultados.length - 1 - retardo)];
  }

  String _motivoRuta(MatchTraza decision, double sAnterior, double dtS) {
    if (_motivoReenganche) return 'reenganche tras 3 fixes coherentes';
    if (decision.arista == null) return 'sin candidata';
    if (_congelado) {
      return decision.ambiguo
          ? 'interseccion ambigua: se mantiene la arista previa'
          : 'cambio pendiente de posterior/salida del cruce';
    }
    if (_enRuta && sAnterior > 0 && (_s - sAnterior).abs() < 0.05 && dtS <= 0) {
      return 'primer fix';
    }
    if (_enRuta) return 'ok';
    return 'fuera de la ruta';
  }

  List<CandidataMatch> _candidatasDe(MatchTraza decision, {required bool paraRuta}) {
    final salida = <CandidataMatch>[];
    for (final c in decision.candidatas) {
      salida.add(CandidataMatch(
        tramo: paraRuta ? c.arista.id : 0,
        distanciaMetros: c.distancia,
        diferenciaRumboGrados: c.diferenciaRumbo,
        score: -c.emision,
        conectada: c.conectada,
        motivo: c.motivo,
        edgeId: c.arista.id,
        nombreCalle: c.arista.nombre,
        posterior: c.posterior,
      ));
    }
    return List<CandidataMatch>.unmodifiable(salida);
  }

  void _publicarDiagnostico({
    required LatLng crudo,
    required double dActual,
    required double posterior,
    required String motivo,
    required List<CandidataMatch> candidatas,
    required bool enRuta,
  }) {
    _ultimoDiagnostico = candidatas;
    _ultimoMotivo = motivo;
    _secuenciaDiagnostico++;
    final arista = _aristaActual;
    final diag = DiagnosticoMatch(
      matcher: switch (_modo) {
        ModoMatching.ruta => 'ruta',
        ModoMatching.grafo => 'grafo',
        ModoMatching.calle => 'calle',
        ModoMatching.ninguno => 'ninguno',
      },
      versionGeometria: _version,
      longitudGeometria: longitudMetros,
      avance: _s,
      dActual: dActual,
      sigmaLat: _sigmaLat,
      sigmaLong: _sigmaLong,
      rumboGps: _rumboGps,
      rumboImu: _rumboImu,
      deltaYaw: _deltaYaw,
      rumboMovimiento: _rumboMovimiento,
      giroImu: _giroImu,
      precisionMala: math.max(_sigmaLat, _sigmaLong) > precisionMalaMetros,
      candidatas: candidatas,
      posterior: posterior,
      congelado: _congelado,
      motivo: motivo,
      enRuta: enRuta,
      edgeId: arista?.id ?? -1,
      nombreCalle: arista?.nombre,
    );
    _ultimoDiagnosticoMatch = diag;
    if (kDebugMode) debugPrint(diag.linea);
  }

  // ---------------- rumbo ----------------

  /// Rumbo fiable del vehículo, en grados, o `null` si no lo hay.
  ///
  /// Se usa el curso GPS (si la precisión lo permite) y, si no, el rumbo del
  /// movimiento entre los dos últimos fixes. La IMU NO entra aquí como yaw
  /// absoluto: solo aporta `deltaYaw` relativo al diagnóstico, para no
  /// realimentar la calle que ya se está aplicando.
  static double? _rumboRobusto(
    double? rumboGps,
    double? rumboMovimiento,
    double velocidadMps,
    double sigma,
  ) {
    if (velocidadMps < velocidadMinimaMetrosPorSegundo) return null;
    if (rumboGps != null && sigma <= 25.0) return normalizarGrados(rumboGps);
    if (rumboMovimiento != null) return normalizarGrados(rumboMovimiento);
    return null;
  }

  /// Rumbo del vector de movimiento entre dos posiciones, en grados.
  static double? _rumboDelMovimiento(LatLng? previa, LatLng actual) {
    if (previa == null) return null;
    if (distanciaMetros(previa, actual) < 3.0) return null;
    return rumboEntre(previa, actual);
  }

  // ---------------- umbrales y geometría ----------------

  static double _umbralEntrada(double sigma) {
    return (sigma * 1.5).clamp(
      distanciaEntradaRutaMetros,
      distanciaEntradaMaximaMetros,
    );
  }

  static double _umbralSalida(double sigma) {
    return (_umbralEntrada(sigma) + 10.0).clamp(
      distanciaSalidaRutaMetros,
      distanciaSalidaMaximaMetros,
    );
  }

  bool _mismaRuta(List<LatLng> a, List<LatLng> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  double _proyectarGlobal(LatLng p) {
    if (_ruta.length < 2) return 0.0;
    final (i, t, _) = _mejorTramo(p, 0, _ruta.length - 2);
    return avanceDe(i, t);
  }

  (int, double, double) _mejorTramo(LatLng p, int desde, int hasta) {
    var mejorI = desde.clamp(0, _ruta.length - 2);
    var mejorT = 0.0;
    var mejorD = double.infinity;
    for (var i = desde; i <= hasta; i++) {
      final (t, d) = proyectarEnSegmento(p, _ruta[i], _ruta[i + 1]);
      if (d < mejorD) {
        mejorD = d;
        mejorI = i;
        mejorT = t;
      }
    }
    return (mejorI, mejorT, mejorD);
  }

  LatLng _puntoEnTramo(int tramo, double t) {
    final i = tramo.clamp(0, _ruta.length - 2);
    final a = _ruta[i];
    final b = _ruta[i + 1];
    final f = t.clamp(0.0, 1.0);
    return LatLng(
      a.latitude + (b.latitude - a.latitude) * f,
      a.longitude + (b.longitude - a.longitude) * f,
    );
  }

  void _reconstruirAcumulado() {
    if (_ruta.length < 2) {
      _acumulado = const [];
      return;
    }
    final acc = List<double>.filled(_ruta.length, 0.0);
    for (var i = 1; i < _ruta.length; i++) {
      acc[i] = acc[i - 1] + distanciaMetros(_ruta[i - 1], _ruta[i]);
    }
    _acumulado = acc;
  }
}

/// Modo activo del matcher.
enum ModoMatching { ninguno, ruta, grafo, calle }
