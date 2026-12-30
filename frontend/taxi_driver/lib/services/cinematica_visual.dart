import 'dart:math' as math;

import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import 'location_service.dart';

/// Diagnóstico de una reconciliación con el GPS.
///
/// Todo en unidades de la calle: [avanceM] es el arco recorrido sobre la
/// polilínea y [lateralM] el desplazamiento transversal filtrado.
class DiagnosticoCinematica {
  const DiagnosticoCinematica({
    required this.intervaloFixS,
    required this.innovacionLongitudinalM,
    required this.innovacionLateralM,
    required this.retrasoEstimadoS,
    required this.avanceM,
    required this.lateralM,
    required this.velocidadMps,
    required this.enGeometria,
  });

  final double intervaloFixS;
  final double innovacionLongitudinalM;
  final double innovacionLateralM;
  final double retrasoEstimadoS;
  final double avanceM;
  final double lateralM;
  final double velocidadMps;
  final bool enGeometria;

  @override
  String toString() => 'cinem dtFix=${intervaloFixS.toStringAsFixed(2)} '
      'v=${velocidadMps.toStringAsFixed(1)} '
      'innovL=${innovacionLongitudinalM.toStringAsFixed(1)} '
      'innovT=${innovacionLateralM.toStringAsFixed(1)} '
      'retraso=${retrasoEstimadoS.toStringAsFixed(2)} '
      's=${avanceM.toStringAsFixed(1)} '
      'lat=${lateralM.toStringAsFixed(1)} geom=$enGeometria';
}

/// Filtro cinemático del MARCADOR.
///
/// No toca la posición publicada al backend: solo decide dónde se dibuja el
/// coche y a dónde mira la cámara. Mantiene un estado continuo
/// (posición + velocidad + rumbo) y lo avanza en cada frame, porque el GPS llega
/// a ~1 Hz con 1-2 s de retraso y dibujar el último fix congelado produce un
/// stop-and-go visible cada segundo.
///
/// Reglas:
///  * con calle/ruta, el avance es longitudinal sobre la polilínea; el desvío
///    transversal se filtra aparte y más lento para no vibrar entre carriles;
///  * sin calle, se avanza con velocidad y rumbo (IMU/GPS) como vector;
///  * cuando llega un fix atrasado, la innovación longitudinal positiva se
///    reparte en ~0.9 s con tope de velocidad visual. Una innovación negativa
///    coherente con el retraso del GPS no hace retroceder el marcador: como
///    mucho se corrige la velocidad, porque el pronóstico va por delante del
///    dato viejo;
///  * el progreso sobre la ruta es monótono: nunca se vuelve al vértice por un
///    fix retrasado. Sin geometría sí se permite una corrección hacia atrás
///    cuando la incoherencia persiste varios ciclos.
class CinematicaVisual {
  /// Correcciones de navegacion solo para el build de prueba.
  static bool correccionesPrueba = false;

  /// Constante de tiempo con la que la velocidad se acerca a la del GPS.
  static const double tauAceleracionS = 0.45;

  /// Constante de tiempo de la corrección longitudinal (≈95 % en 1,2 s).
  static const double tauCorreccionS = 0.4;

  /// Constante de tiempo del desvío lateral (más lenta que la longitudinal).
  static const double tauLateralS = 0.7;

  /// Tope de la innovación longitudinal que se acepta de una vez.
  static const double correccionMaximaM = 25.0;

  /// Desvío lateral máximo que se dibuja (evita pintar el coche en la acera).
  static const double lateralMaximoM = 3.0;

  /// Velocidad visual mínima para repartir una corrección. Con el coche parado
  /// una corrección de anclaje se desliza suave, no salta.
  static const double velocidadVisualMinimaMps = 2.5;

  /// Cuánto puede superar la velocidad visual a la del vehículo.
  static const double factorVelocidadVisual = 1.6;

  /// Velocidad lateral máxima al corregir, en m/s.
  static const double velocidadLateralMaximaMps = 2.0;

  /// Por debajo de esto se considera parado a efectos de seguir pidiendo frames.
  static const double velocidadParadaMps = 0.25;

  /// Sin fix durante este tiempo, la velocidad decae en vez de extrapolar sin fin.
  static const double gpsCaducadoS = 1.3;

  /// Constante de tiempo de esa caducidad.
  static const double tauCaducidadS = 0.6;

  /// Distancia a partir de la cual el fix es una discontinuidad real (arranque,
  /// cambio de ciudad) y se siembra sin interpolar.
  static const double saltoMaximoM = 120.0;

  /// Tope de la extrapolacion recta en modo cruce (`_cruzaNodo`).
  ///
  /// Solo se usa como respaldo cuando se agoto la geometria y no hay arista
  /// nueva (nodo sin salida en el grafo, final de ruta). Antes el vector
  /// seguia indefinidamente y se iba de largo en el cruce.
  static const double extraCruceMaximoM = 25.0;

  /// Tope de lateral al cambiar de geometria (evita dibujar el coche 15-25 m
  /// fuera de la calle nueva mientras converge; el objetivo sigue en 3 m).
  static const double lateralCambioMaximoM = 5.0;

  LatLng? _posicion;
  double _v = 0;
  double? _rumbo;

  bool _enGeometria = false;
  bool _usaAvanceGeometria = true;
  List<LatLng> _geom = const <LatLng>[];
  List<double> _acum = const <double>[];
  double _s = 0;
  double _lateral = 0;
  double _lateralObjetivo = 0;

  /// Cruce de nodo: metros avanzados por vector velocidad+rumbo despues de
  /// llegar al final de la geometria vigente mientras el matcher confirma la
  /// siguiente calle. La pose NUNCA se clampa en el vertice.
  double _extraM = 0;
  bool _cruzaNodo = false;

  /// Metros pendientes de corrección en el sentido de avance (positivo) o
  /// hacia atrás (solo sin geometría y tras incoherencia persistente).
  double _correccionLong = 0;

  /// Metros pendientes de corrección lateral en modo vector.
  double _correccionLat = 0;

  double _tiempoDesdeFixS = double.infinity;
  double _intervaloFixS = 0;
  double _innovLong = 0;
  double _innovLat = 0;
  double _retrasoS = 0;
  int _fixesAtras = 0;

  // Diagnóstico de congelamiento entre fixes.
  double _pasoSuma = 0;
  int _pasos = 0;
  double _pasoMin = double.infinity;
  double _ventanaS = 0;
  double _pasoMedioUltimo = 0;
  double _pasoMinimoUltimo = 0;
  bool _congelado = false;

  LatLng? get posicion => _posicion;
  bool get enGeometria => _enGeometria;
  double get velocidadMps => _v;
  double get retrasoEstimadoS => _retrasoS;
  double get innovacionLongitudinalM => _innovLong;
  double get innovacionLateralM => _innovLat;
  double get intervaloFixS => _intervaloFixS;
  double get avanceM => _s;
  double get lateralM => _lateral;

  /// `true` si la pose salio del final de la geometria vieja y cruza el nodo
  /// con el vector velocidad+rumbo hasta que llegue la geometria nueva.
  bool get cruzandoNodo => _cruzaNodo;

  /// Metros recorridos en modo cruce desde el final de la geometria vigente.
  double get extraM => _extraM;

  /// Metros que faltan hasta el final de la geometria vigente (solo diagnostico).
  double get distanciaFinGeomM =>
      _enGeometria && _acum.isNotEmpty ? (_acum.last - _s).clamp(0.0, 1e9) : double.infinity;

  /// `geometria`, `cruce` o `vector` (para los logs de auditoria).
  String get modoPose {
    if (!_enGeometria || _acum.isEmpty) return 'vector';
    if (_cruzaNodo) return 'cruce';
    if (!_usaAvanceGeometria) return 'vector';
    return 'geometria';
  }

  /// Distancia media recorrida por frame en la última ventana de 1 s.
  double get pasoMedioFrameM => _pasoMedioUltimo;

  /// Distancia mínima recorrida en un frame de la última ventana.
  double get pasoMinimoFrameM => _pasoMinimoUltimo;

  /// `true` si en la última ventana el coche iba en marcha y aun así el marcador
  /// no se movió (síntoma del stop-and-go que este filtro evita).
  bool get congelado => _congelado;

  void reiniciar() {
    _posicion = null;
    _v = 0;
    _rumbo = null;
    _enGeometria = false;
    _geom = const <LatLng>[];
    _acum = const <double>[];
    _s = 0;
    _lateral = 0;
    _lateralObjetivo = 0;
    _correccionLong = 0;
    _correccionLat = 0;
    _tiempoDesdeFixS = double.infinity;
    _intervaloFixS = 0;
    _innovLong = 0;
    _innovLat = 0;
    _retrasoS = 0;
    _fixesAtras = 0;
    _extraM = 0;
    _cruzaNodo = false;
    _usaAvanceGeometria = true;
    _reiniciarVentana();
    _pasoMedioUltimo = 0;
    _pasoMinimoUltimo = 0;
    _congelado = false;
  }

  void sembrar(LatLng posicion) {
    _posicion = posicion;
    _v = 0;
    _rumbo = null;
    _enGeometria = false;
    _geom = const <LatLng>[];
    _acum = const <double>[];
    _s = 0;
    _lateral = 0;
    _lateralObjetivo = 0;
    _correccionLong = 0;
    _correccionLat = 0;
    _extraM = 0;
    _cruzaNodo = false;
    _usaAvanceGeometria = true;
    _tiempoDesdeFixS = 0;
  }

  /// Sustituye la geometría de avance y recoloca el estado sin mover el punto.
  ///
  /// Se llama al cambiar de ruta o de calle activa. La posición dibujada se
  /// conserva: el nuevo `(avance, lateral)` es la proyección del punto actual,
  /// así un recálculo de ruta no teletransporta al marcador.
  void fijarGeometria(List<LatLng> geom) {
    if (geom.length < 2) {
      _enGeometria = false;
      _usaAvanceGeometria = true;
      _geom = const <LatLng>[];
      _acum = const <double>[];
      _extraM = 0;
      _cruzaNodo = false;
      return;
    }
    if (identical(_geom, geom)) return;
    _geom = geom;
    _acum = _acumulada(geom);
    _enGeometria = true;
    _usaAvanceGeometria = true;
    _extraM = 0;
    _cruzaNodo = false;
    final p = _posicion;
    if (p != null && _acum.isNotEmpty) {
      final proj = _proyectar(p);
      _s = proj.$1.clamp(0.0, _acum.last);
      // El lateral se guarda SIN recortar para que `_puntoConLateral` reproduzca
      // el punto que ya se dibujaba: cambiar de calle/ruta no mueve el marcador
      // en el frame del cambio. El objetivo sí va recortado, así el offset se
      // corrige poco a poco con el filtro lento en vez de saltar.
      // El lateral se guarda acotado a 5 m: sin tope, tras un giro el marcador
      // se dibujaba 15-25 m fuera de la calle nueva mientras convergia.
      _lateral = proj.$2.clamp(-lateralCambioMaximoM, lateralCambioMaximoM);
      _lateralObjetivo = proj.$2.clamp(-lateralMaximoM, lateralMaximoM);
    } else {
      _s = 0;
      _lateral = 0;
      _lateralObjetivo = 0;
    }
    _correccionLong = 0;
    _correccionLat = 0;
  }

  /// Reconciliación con un fix ya filtrado y encajado.
  ///
  /// [avance] y [lateral] solo se pasan cuando hay geometría de calle/ruta.
  /// [geometria] permite recolocar el avance si cambió la ruta.
  DiagnosticoCinematica? aplicarMedicion({
    required LatLng medida,
    required double velocidadMps,
    double? rumbo,
    double? avance,
    double lateral = 0.0,
    required double dtFix,
    List<LatLng>? geometria,
  }) {
    if (geometria != null) fijarGeometria(geometria);
    final usabaAvance = _usaAvanceGeometria;
    _usaAvanceGeometria =
        _enGeometria && avance != null && _acum.isNotEmpty;
    if (_usaAvanceGeometria && !usabaAvance && _posicion != null) {
      // Veníamos avanzando en modo vector (enRuta=false transitorio) y la
      // misma geometría sigue siendo la vigente: recolocar el avance sobre
      // ella en vez de saltar al punto viejo.
      final proj = _proyectar(_posicion!);
      _s = proj.$1.clamp(0.0, _acum.last);
      _lateral = proj.$2.clamp(-lateralCambioMaximoM, lateralCambioMaximoM);
      _lateralObjetivo = proj.$2.clamp(-lateralMaximoM, lateralMaximoM);
      _extraM = 0;
      _cruzaNodo = false;
    }

    final intervalo = dtFix > 0.05
        ? dtFix.clamp(0.05, 10.0)
        : (_intervaloFixS > 0.05 ? _intervaloFixS : 1.0);
    _intervaloFixS = _intervaloFixS == 0
        ? intervalo
        : _intervaloFixS * 0.7 + intervalo * 0.3;
    _tiempoDesdeFixS = 0.0;
    if (rumbo != null) _rumbo = _normalizar(rumbo);

    final anterior = _posicion;
    final salto = anterior == null
        ? double.infinity
        : LocationService.distanceBetween(anterior, medida);

    if (anterior == null || salto > saltoMaximoM) {
      // Arranque o discontinuidad real: aquí sí se siembra sin interpolar.
      sembrar(medida);
      _v = velocidadMps.clamp(0.0, 90.0);
      if (geometria != null && geometria.length >= 2) {
        fijarGeometria(geometria);
        if (avance != null && _acum.isNotEmpty) {
          _s = avance.clamp(0.0, _acum.last);
          _lateral = lateral.clamp(-lateralMaximoM, lateralMaximoM);
          _lateralObjetivo = _lateral;
        }
      }
      _innovLong = 0;
      _innovLat = 0;
      return _diagnostico();
    }

    final objetivoV = velocidadMps.clamp(0.0, 90.0);
    final kAcel = 1 - math.exp(-intervalo / tauAceleracionS);
    _v += (objetivoV - _v) * kAcel;

    final usaGeometria = _enGeometria && avance != null && _acum.isNotEmpty;
    if (usaGeometria) {
      if (_cruzaNodo) {
        // Ya pasamos el final de la geometria vieja: el avance lo lleva el
        // vector velocidad+rumbo de `avanzar()`. No se frena la velocidad por
        // una innovacion calculada contra el ultimo punto viejo.
        _innovLong = 0;
        _innovLat = lateral - _lateralObjetivo;
        _correccionLong = 0;
        _fixesAtras = 0;
      } else {
        final sGps = avance.clamp(0.0, _acum.last);
        final innov = sGps - _s;
        _innovLong = innov;
        _innovLat = lateral - _lateralObjetivo;

        // Un fix de hace uno o dos segundos está detrás de la predicción. Ese
        // retraso esperado NO se corrige hacia atrás: el marcador ya compensa la
        // latencia avanzando. Solo se frena si el pronóstico se pasa de largo.
        final ventanaRetraso = correccionesPrueba
            ? math.min(2.5, math.max(1.0, intervalo) * 2.0)
            : math.min(1.2, math.max(0.7, intervalo));
        final esperado = -_v * ventanaRetraso;
        final margen = math.max(correccionesPrueba ? 3.0 : 2.0, _v * 0.25);
        if (innov >= 0) {
          _correccionLong = math.min(innov, correccionMaximaM);
          _fixesAtras = 0;
        } else if (innov >= esperado - margen) {
          _correccionLong = 0;
          _fixesAtras = 0;
        } else {
          // Pronóstico por delante de lo que explica el retraso: se frena, no se
          // retrocede. El progreso sobre la ruta es monótono por contrato.
          _correccionLong = 0;
          final exceso = innov - (esperado - margen);
          _v = math.max(0.0, _v + exceso / math.max(intervalo, 0.5));
          _fixesAtras++;
        }
      }

      _lateralObjetivo = lateral.clamp(-lateralMaximoM, lateralMaximoM);
      _retrasoS = _emaRetraso(
        _retrasoS,
        _innovLong < 0
            ? (-_innovLong / math.max(_v, 0.5)).clamp(0.0, 3.0)
            : 0.0,
      );
    } else {
      final (dx, dy) = _deltaMetros(anterior, medida);
      if (_rumbo == null) {
        final d = math.sqrt(dx * dx + dy * dy);
        if (d >= 2.0) {
          _rumbo = (math.atan2(dx, dy) * 180.0 / math.pi + 360.0) % 360.0;
        }
      }
      final (ux, uy) = _direccion(_rumbo);
      final rLong = dx * ux + dy * uy;
      final rLat = dx * uy - dy * ux;
      _innovLong = rLong;
      _innovLat = rLat;

      final ventanaRetraso = correccionesPrueba
          ? math.min(2.5, math.max(1.0, intervalo) * 2.0)
          : math.min(1.2, math.max(0.7, intervalo));
      final esperado = -_v * ventanaRetraso;
      final margen = math.max(correccionesPrueba ? 3.0 : 2.0, _v * 0.25);
      if (rLong >= 0) {
        _correccionLong = math.min(rLong, correccionMaximaM);
        _fixesAtras = 0;
      } else if (rLong >= esperado - margen) {
        _correccionLong = 0;
        _fixesAtras = 0;
      } else {
        _correccionLong = 0;
        final exceso = rLong - (esperado - margen);
        _v = math.max(0.0, _v + exceso / math.max(intervalo, 0.5));
        _fixesAtras++;
        if (_fixesAtras >= 4 && -rLong > correccionMaximaM) {
          // Incoherencia persistente (p. ej. GPS congelado en otra calle): aquí
          // sí se acepta una corrección hacia atrás, acotada y lenta.
          _correccionLong = math.max(rLong, -8.0);
          _fixesAtras = 0;
        }
      }
      _correccionLat = rLat.clamp(-lateralMaximoM, lateralMaximoM);
      _retrasoS = _emaRetraso(
        _retrasoS,
        rLong < 0 ? (-rLong / math.max(_v, 0.5)).clamp(0.0, 3.0) : 0.0,
      );
    }

    return _diagnostico();
  }

  /// Avanza el estado un frame. Devuelve si hay que seguir pidiendo frames.
  bool avanzar(
    double dt, {
    required double velocidadObjetivoMps,
    double? rumbo,
  }) {
    final posicionPrevia = _posicion;
    if (posicionPrevia == null) return false;
    final pasoDt = dt.clamp(0.0, 0.1);
    if (pasoDt <= 0) return true;
    _tiempoDesdeFixS += pasoDt;

    var objetivo = velocidadObjetivoMps.clamp(0.0, 90.0);
    if (_tiempoDesdeFixS > gpsCaducadoS) {
      // Sin fixes no se inventa avance indefinido: la velocidad decae sola.
      objetivo = 0;
    }
    final tau = _tiempoDesdeFixS > gpsCaducadoS ? tauCaducidadS : tauAceleracionS;
    final k = 1 - math.exp(-pasoDt / tau);
    _v += (objetivo - _v) * k;
    if (_v < 0.02) _v = 0;
    if (rumbo != null && _v > velocidadParadaMps) _rumbo = _normalizar(rumbo);

    if (_enGeometria &&
        _usaAvanceGeometria &&
        _acum.isNotEmpty &&
        _acum.last > 0.01) {
      final paso = _pasoLongitudinal(pasoDt, _v * pasoDt);
      if (_cruzaNodo) {
        // Respaldo: solo se extrapola en recta cuando NO hay cadena/arista
        // nueva (fin de ruta o nodo sin salida). Acotado a
        // [extraCruceMaximoM] para no irse de largo en el cruce.
        if (paso != 0 && _extraM < extraCruceMaximoM) {
          final pasoCruce = math.min(paso, extraCruceMaximoM - _extraM);
          final rumboCruce = _rumbo ?? _rumboSegmento(_geom.length - 2);
          final (ux, uy) = _direccion(rumboCruce);
          _posicion = _desplazarM(_posicion!, ux * pasoCruce, uy * pasoCruce);
          _extraM += pasoCruce;
        }
      } else {
        final restante = _acum.last - _s;
        final kLat = 1 - math.exp(-pasoDt / tauLateralS);
        _lateral += (_lateralObjetivo - _lateral) * kLat;
        if (paso <= restante) {
          _s = (_s + paso).clamp(0.0, _acum.last);
          _posicion = _puntoConLateral(_s, _lateral);
        } else {
          // Llegamos al final de la geometria vigente (vertice/nodo): nada de
          // quedarse clavado. El excedente se recorre con el rumbo actual y se
          // marca `cruce` hasta que llegue la arista nueva.
          _s = _acum.last;
          final excedente = math.min(paso - restante, extraCruceMaximoM);
          _cruzaNodo = true;
          _extraM = excedente;
          if (excedente > 0) {
            final rumboCruce = _rumbo ?? _rumboSegmento(_geom.length - 2);
            final (ux, uy) = _direccion(rumboCruce);
            _posicion = _desplazarM(
              _puntoConLateral(_s, _lateral),
              ux * excedente,
              uy * excedente,
            );
          } else {
            _posicion = _puntoConLateral(_s, _lateral);
          }
        }
      }
    } else if (_enGeometria && _usaAvanceGeometria && _acum.isNotEmpty) {
      // Geometria degenerada (dos vertices en el mismo punto): no hay direccion
      // posible; se deja quieto para que el diagnostico marque `congelado`.
    } else {
      final (ux, uy) = _direccion(_rumbo);
      final pasoLong = _pasoLongitudinal(pasoDt, _v * pasoDt);
      final pasoLat = _pasoLateral(pasoDt);
      _posicion = _desplazarM(
        posicionPrevia,
        ux * pasoLong + uy * pasoLat,
        uy * pasoLong - ux * pasoLat,
      );
    }

    _registrarPaso(
      LocationService.distanceBetween(posicionPrevia, _posicion!),
      pasoDt,
    );

    // En geometría, el desvío lateral no pasa por [_correccionLat] (se aplica
    // directamente al offset), pero mientras quede por corregir el ticker tiene
    // que seguir pidiendo frames: si no, en modo libre se detenía a medio
    // centrar y el marcador se quedaba pegado a un lado de la calle.
    final lateralPendiente = _enGeometria &&
        !_cruzaNodo &&
        (_lateralObjetivo - _lateral).abs() > 0.05 &&
        _acum.isNotEmpty;
    return _v >= velocidadParadaMps ||
        _correccionLong.abs() > 0.02 ||
        _correccionLat.abs() > 0.02 ||
        lateralPendiente;
  }

  /// Consume la corrección longitudinal con tope de velocidad visual.
  ///
  /// Devuelve el paso total (base + corrección) a aplicar en este frame.
  double _pasoLongitudinal(double dt, double base) {
    final maxPaso =
        factorVelocidadVisual * math.max(_v, velocidadVisualMinimaMps) * dt;
    var correccion = 0.0;
    if (_correccionLong != 0) {
      final deseada = _correccionLong * (1 - math.exp(-dt / tauCorreccionS));
      correccion = deseada;
      if ((_correccionLong > 0 && correccion > _correccionLong) ||
          (_correccionLong < 0 && correccion < _correccionLong)) {
        correccion = _correccionLong;
      }
      // El paso base ya consume casi todo el tope cuando el coche va rápido;
      // el resto queda para la corrección.
      final disponible = math.max(0.0, maxPaso - base.abs());
      if (correccion.abs() > disponible) {
        correccion = correccion.sign * disponible;
      }
      _correccionLong -= correccion;
      if (_correccionLong.abs() < 0.01) _correccionLong = 0;
    }
    return base + correccion;
  }

  /// Consume la corrección lateral con su propio tope, más lento.
  double _pasoLateral(double dt) {
    if (_correccionLat == 0) return 0;
    final maxPaso = velocidadLateralMaximaMps * dt;
    var paso = _correccionLat * (1 - math.exp(-dt / tauLateralS));
    if (paso.abs() > maxPaso) paso = paso.sign * maxPaso;
    if (paso.abs() > _correccionLat.abs()) paso = _correccionLat;
    _correccionLat -= paso;
    if (_correccionLat.abs() < 0.01) _correccionLat = 0;
    return paso;
  }

  DiagnosticoCinematica _diagnostico() => DiagnosticoCinematica(
        intervaloFixS: _intervaloFixS,
        innovacionLongitudinalM: _innovLong,
        innovacionLateralM: _innovLat,
        retrasoEstimadoS: _retrasoS,
        avanceM: _s,
        lateralM: _lateral,
        velocidadMps: _v,
        enGeometria: _enGeometria,
      );

  void _registrarPaso(double metros, double dt) {
    _pasoSuma += metros;
    _pasos++;
    if (metros < _pasoMin) _pasoMin = metros;
    _ventanaS += dt;
    if (_ventanaS < 1.0 || _pasos < 5) return;
    _pasoMedioUltimo = _pasoSuma / _pasos;
    _pasoMinimoUltimo = _pasoMin;
    _congelado =
        _v >= 1.0 && _pasoMedioUltimo < 0.005 && _pasoMinimoUltimo < 0.001;
    _reiniciarVentana();
  }

  void _reiniciarVentana() {
    _pasoSuma = 0;
    _pasos = 0;
    _pasoMin = double.infinity;
    _ventanaS = 0;
  }

  LatLng _puntoConLateral(double s, double lateral) {
    final (i, t) = _tramoEn(s);
    final a = _geom[i];
    final b = _geom[i + 1];
    final base = LatLng(
      a.latitude + (b.latitude - a.latitude) * t,
      a.longitude + (b.longitude - a.longitude) * t,
    );
    final rumbo = _rumboSegmento(i);
    final (ux, uy) = _direccion(rumbo);
    // Derecha del avance: (uy, -ux) en (este, norte).
    return _desplazarM(base, uy * lateral, -ux * lateral);
  }

  (int, double) _tramoEn(double s) {
    final ultimo = _geom.length - 2;
    if (ultimo < 0) return (0, 0.0);
    final v = s.clamp(0.0, _acum.last);
    var lo = 0;
    var hi = ultimo;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_acum[mid + 1] < v) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final base = _acum[lo];
    final largo = _acum[lo + 1] - base;
    final t = largo <= 1e-6 ? 0.0 : ((v - base) / largo).clamp(0.0, 1.0);
    return (lo, t);
  }

  double _rumboSegmento(int i) {
    final a = _geom[i];
    final b = _geom[i + 1];
    const m = 111000.0;
    final dLat = (b.latitude - a.latitude) * m;
    final dLng = (b.longitude - a.longitude) *
        m *
        math.cos(a.latitude * math.pi / 180.0);
    if (dLat.abs() < 1e-6 && dLng.abs() < 1e-6) return 0.0;
    return (math.atan2(dLng, dLat) * 180.0 / math.pi + 360.0) % 360.0;
  }

  /// Proyección global del punto sobre la polilínea: `(avance, lateral)`.
  (double, double) _proyectar(LatLng p) {
    var mejorI = 0;
    var mejorT = 0.0;
    var mejorD = double.infinity;
    for (var i = 0; i < _geom.length - 1; i++) {
      final proj = _proyectarEn(p, i);
      if (proj.$2 < mejorD) {
        mejorD = proj.$2;
        mejorI = i;
        mejorT = proj.$1;
      }
    }
    final base = _acum[mejorI];
    final largo = _acum[mejorI + 1] - base;
    return (base + largo * mejorT, _lateralEn(p, mejorI));
  }

  (double, double) _proyectarEn(LatLng p, int i) {
    final a = _geom[i];
    final b = _geom[i + 1];
    const m = 111000.0;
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
    if (len2 < 1e-9) return (0.0, LocationService.distanceBetween(p, a));
    final t = (((px - ax) * dx + (py - ay) * dy) / len2).clamp(0.0, 1.0);
    final qx = ax + t * dx;
    final qy = ay + t * dy;
    return (t, math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy)));
  }

  double _lateralEn(LatLng p, int i) {
    final a = _geom[i];
    final b = _geom[i + 1];
    const m = 111000.0;
    final cosLat = math.cos(((a.latitude + b.latitude) / 2) * math.pi / 180);
    var dx = (b.longitude - a.longitude) * m * cosLat;
    var dy = (b.latitude - a.latitude) * m;
    final largo = math.sqrt(dx * dx + dy * dy);
    if (largo < 1e-6) return 0.0;
    dx /= largo;
    dy /= largo;
    final rx = (p.longitude - a.longitude) * m * cosLat;
    final ry = (p.latitude - a.latitude) * m;
    // Positivo = derecha del avance.
    return dy * rx - dx * ry;
  }

  static List<double> _acumulada(List<LatLng> geom) {
    final acc = List<double>.filled(geom.length, 0.0);
    for (var i = 1; i < geom.length; i++) {
      acc[i] = acc[i - 1] + LocationService.distanceBetween(geom[i - 1], geom[i]);
    }
    return acc;
  }

  static (double, double) _deltaMetros(LatLng desde, LatLng hasta) {
    const m = 111320.0;
    final cosLat =
        math.cos(((desde.latitude + hasta.latitude) / 2) * math.pi / 180);
    return (
      (hasta.longitude - desde.longitude) * m * cosLat,
      (hasta.latitude - desde.latitude) * m,
    );
  }

  static (double, double) _direccion(double? rumbo) {
    if (rumbo == null) return (0.0, 1.0);
    final rad = rumbo * math.pi / 180.0;
    return (math.sin(rad), math.cos(rad));
  }

  static LatLng _desplazarM(LatLng p, double este, double norte) {
    const m = 111320.0;
    final cosLat = math.cos(p.latitude * math.pi / 180.0);
    return LatLng(
      p.latitude + norte / m,
      cosLat.abs() < 1e-6 ? p.longitude : p.longitude + este / (m * cosLat),
    );
  }

  static double _normalizar(double grados) =>
      ((grados % 360.0) + 360.0) % 360.0;

  static double _emaRetraso(double anterior, double nuevo) =>
      anterior == 0 ? nuevo : anterior * 0.7 + nuevo * 0.3;
}
