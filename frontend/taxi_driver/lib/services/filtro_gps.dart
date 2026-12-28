import 'dart:math' as math;

import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

/// Diagnostico de la ultima muestra procesada por [FiltroGps].
///
/// Existe para poder escribir en la traza que el Kalman esta haciendo su
/// trabajo: valor crudo, valor filtrado, precision, dt, distancia, ganancia y
/// si el fix se descarto. Sin estos numeros no hay forma de distinguir un filtro
/// que suaviza de uno que se quedo congelado.
class DiagnosticoFiltroGps {
  const DiagnosticoFiltroGps({
    required this.crudo,
    required this.filtrado,
    required this.accuracyMetros,
    required this.dtSegundos,
    required this.distanciaMetros,
    required this.ganancia,
    required this.descartado,
    required this.motivo,
  });

  final LatLng crudo;
  final LatLng filtrado;
  final double? accuracyMetros;
  final double dtSegundos;
  final double distanciaMetros;
  final double ganancia;
  final bool descartado;

  /// `ninguno`, `precision`, `salto` o `dt`.
  final String motivo;
}

/// Filtro de posicion GPS del chofer.
///
/// La posicion que se dibuja sale UNICA Y EXCLUSIVAMENTE del GPS. No hay
/// prediccion por velocidad ni integracion inercial: entre dos fixes el
/// marcador no se mueve. Eso es deliberado: el dead reckoning anterior
/// empujaba el coche por delante del punto medido y, cuando el GPS volvia,
/// habia que deshacer el avance con un salto hacia atras.
///
/// El suavizado es un **filtro de Kalman 1D por eje**:
///
///  * el modelo de proceso es de posicion constante (`x_k = x_{k-1}`); la
///    incertidumbre crece con el tiempo (`P += Q * dt`);
///  * la medicion es el fix del GPS, con varianza `R = accuracy²`;
///  * la ganancia `K = P / (P + R)` decide cuanto manda el fix nuevo. Con
///    `accuracy` buena la posicion se corrige rapido; con `accuracy` mala se
///    queda cerca de la anterior.
///
/// Descarta sin mover el marcador:
///  * fixes con `accuracy > 20 m` (ruido inutilizable para conducir);
///  * saltos de velocidad implicita imposibles (`> 55 m/s`).
///
/// Un fix descartado NO mueve el ancla temporal: si se moviera, el siguiente
/// fix bueno pareceria otro salto contra una posicion mala y el marcador se
/// quedaria congelado.
class FiltroGps {
  FiltroGps({this.maxPuntos = 4});

  /// Se conserva por compatibilidad con las llamadas existentes.
  @Deprecated('El filtro ya no usa una ventana de puntos')
  final int maxPuntos;

  /// Con peor precision que esto el fix no mueve el marcador.
  ///
  /// Antes 20 m. En calles urbanas (Vedado, Centro Habana) muchos fixes
  /// validos llegan con 22-32 m; al descartarlos se congelaba la posicion
  /// mientras la velocidad seguia avanzando el marcador y en una esquina se
  /// iba de largo. 35 m deja pasar el Kalman esos fixes sin aceptar basura.
  static const double precisionInservibleMetros = 35.0;

  /// Precision asumida cuando el fix no declara `accuracy`.
  static const double _precisionPorDefectoMetros = 20.0;

  /// Velocidad implicita por encima de la cual un desplazamiento es un salto.
  static const double velocidadMaximaMps = 55.0;

  /// Ruido del proceso del Kalman, en m² por segundo.
  ///
  /// Antes era 4 m²/s: a 1 Hz la ganancia de regimen quedaba en ~0,12–0,29,
  /// o sea un atraso de 2–5 s (20 m a 36 km/h). El filtro alimentaba la posicion
  /// que ve el marcador, asi que ese retraso se veia en la calle. Con 800 la
  /// ganancia queda en ~0,67–0,97 segun precision: el ruido se suaviza lo justo
  /// y la latencia anadida baja a ~0,1–0,5 s. La reconciliacion fina la hace
  /// `CinematicaVisual`, que reparte el resto en ~0,5–1 s.
  static const double _ruidoProcesoM2PorSegundo = 800.0;

  LatLng? _posicion;
  DateTime? _instante;
  double _varianza = 0.0;
  double? _velocidadKmh;
  double? _precisionMetros;
  bool _confiable = false;
  double _sigmaLat = 20.0;
  double _sigmaLong = 20.0;
  DiagnosticoFiltroGps? _ultimoDiagnostico;

  /// Ultima velocidad implicita calculada (km/h).
  ///
  /// Sale del desplazamiento entre fixes aceptados o del `speed` que entregue
  /// el GPS. No se usa para mover la posicion.
  double? get velocidadKmh => _velocidadKmh;

  /// Precision REAL del ultimo fix procesado, en metros.
  ///
  /// A diferencia de antes, un fix rechazado por `accuracy` si actualiza este
  /// valor: el matcher necesita saber que el GPS viene mal, no heredar la
  /// precision buena de hace un segundo.
  double? get precisionMetros => _precisionMetros;

  /// `true` si el ultimo fix movio la posicion (no fue descartado).
  bool get confiable => _confiable;

  /// `sigma` del filtro en latitud, en metros.
  ///
  /// Es `max(accuracy declarada, error del filtro, 8 m)`: el matcher usa este
  /// valor como radio de la elipse de gating (k≈3), no una constante.
  double get sigmaLatMetros => _sigmaLat;

  /// `sigma` del filtro en longitud, en metros.
  double get sigmaLongMetros => _sigmaLong;

  /// `sigma` isotropo (el mayor de los dos ejes).
  double get sigmaMetros => math.max(_sigmaLat, _sigmaLong);

  /// Diagnostico de la ultima llamada a [filtrar].
  DiagnosticoFiltroGps? get ultimoDiagnostico => _ultimoDiagnostico;

  void reiniciar() {
    _posicion = null;
    _instante = null;
    _varianza = 0.0;
    _velocidadKmh = null;
    _precisionMetros = null;
    _confiable = false;
    _sigmaLat = 20.0;
    _sigmaLong = 20.0;
    _ultimoDiagnostico = null;
  }

  /// Recalcula los `sigma` de gating con la precision real y el error del filtro.
  void _actualizarSigma(double precision) {
    final errorFiltro = math.sqrt(_varianza);
    _sigmaLat = math.max(8.0, math.max(precision, errorFiltro));
    _sigmaLong = _sigmaLat;
  }

  /// Devuelve la posicion filtrada para [punto].
  ///
  /// [accuracyMetros] es el radio de error horizontal de Android. Si es `null`
  /// se usa la ultima precision conocida o un valor conservador de 20 m.
  LatLng filtrar(
    LatLng punto, {
    DateTime? ahora,
    double? accuracyMetros,
    double? velocidadKmh,
  }) {
    final t = ahora ?? DateTime.now();

    if (velocidadKmh != null && velocidadKmh >= 0) {
      _velocidadKmh = velocidadKmh;
    }

    final precisionDeclarada = (accuracyMetros != null && accuracyMetros > 0)
        ? accuracyMetros
        : _precisionMetros;
    final precision =
        precisionDeclarada ?? _precisionPorDefectoMetros;
    final varianzaMedicion = precision * precision;

    final anterior = _posicion;
    final instanteAnterior = _instante;

    // Primer fix: no hay estado previo con el que suavizar. Se toma tal cual,
    // que es la unica referencia disponible para arrancar.
    if (anterior == null || instanteAnterior == null) {
      _precisionMetros = precision;
      _posicion = punto;
      _instante = t;
      _varianza = varianzaMedicion;
      _confiable = precision <= precisionInservibleMetros;
      _actualizarSigma(precision);
      _ultimoDiagnostico = DiagnosticoFiltroGps(
        crudo: punto,
        filtrado: punto,
        accuracyMetros: precisionDeclarada,
        dtSegundos: 0,
        distanciaMetros: 0,
        ganancia: 1,
        descartado: false,
        motivo: 'ninguno',
      );
      return punto;
    }

    final dt = t.difference(instanteAnterior).inMilliseconds / 1000.0;
    final distancia = _distancia(anterior, punto);

    // Dos fixes con la misma marca de tiempo no son un salto: es un evento
    // repetido (GPS + red en el mismo instante). No se mueve nada.
    if (dt <= 0) {
      _precisionMetros = precision;
      _confiable = false;
      _actualizarSigma(precision);
      _ultimoDiagnostico = DiagnosticoFiltroGps(
        crudo: punto,
        filtrado: anterior,
        accuracyMetros: precisionDeclarada,
        dtSegundos: dt,
        distanciaMetros: distancia,
        ganancia: 0,
        descartado: true,
        motivo: 'dt',
      );
      return anterior;
    }

    final velocidadImplicita = distancia / dt;
    final precisionMala = precision > precisionInservibleMetros;
    final saltoImposible = velocidadImplicita > velocidadMaximaMps;
    if (precisionMala || saltoImposible) {
      // Se propaga la precision REAL del fix rechazado (aunque sea pesima) y
      // `confiable = false`: el matcher tiene que ver que el GPS viene mal, no
      // heredar la precision buena de hace un segundo.
      _precisionMetros = precision;
      _confiable = false;
      _actualizarSigma(precision);
      _ultimoDiagnostico = DiagnosticoFiltroGps(
        crudo: punto,
        filtrado: anterior,
        accuracyMetros: precisionDeclarada,
        dtSegundos: dt,
        distanciaMetros: distancia,
        ganancia: 0,
        descartado: true,
        motivo: precisionMala ? 'precision' : 'salto',
      );
      return anterior;
    }

    // Kalman de posicion constante: la incertidumbre crece con el tiempo y el
    // fix la reduce segun su precision.
    _varianza += _ruidoProcesoM2PorSegundo * dt;
    final ganancia = _varianza / (_varianza + varianzaMedicion);
    final filtrado = LatLng(
      anterior.latitude + (punto.latitude - anterior.latitude) * ganancia,
      anterior.longitude + (punto.longitude - anterior.longitude) * ganancia,
    );

    _posicion = filtrado;
    _instante = t;
    _varianza = (1 - ganancia) * _varianza;
    _precisionMetros = precision;
    _confiable = true;
    _actualizarSigma(precision);
    if (velocidadKmh == null && dt > 0.2) {
      _velocidadKmh = velocidadImplicita * 3.6;
    }

    _ultimoDiagnostico = DiagnosticoFiltroGps(
      crudo: punto,
      filtrado: filtrado,
      accuracyMetros: precisionDeclarada,
      dtSegundos: dt,
      distanciaMetros: distancia,
      ganancia: ganancia,
      descartado: false,
      motivo: 'ninguno',
    );
    return filtrado;
  }

  static double _distancia(LatLng a, LatLng b) {
    const metrosPorGrado = 111320.0;
    final dLat = (a.latitude - b.latitude) * metrosPorGrado;
    final dLng =
        (a.longitude - b.longitude) *
        metrosPorGrado *
        math.cos(a.latitude * math.pi / 180.0);
    return math.sqrt(dLat * dLat + dLng * dLng);
  }
}
