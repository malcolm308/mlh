/// Motor de map-matching por ventana deslizante (HMM/Viterbi).
///
/// Sustituye la eleccion de calle "por el fix mas cercano" por una decision
/// sobre una *traza*: los ultimos 5–8 fixes, con su radio de incertidumbre
/// (`sigma`) y su rumbo. Los estados son aristas dirigidas; solo se puede pasar
/// de una a otra si comparten nodo (grafo real) o si avanzan en el sentido de la
/// ruta. La probabilidad de cada arista se calcula con emision gaussiana +
/// transicion topologica y se convierte en `posterior` con forward-backward.
///
/// Importante: este motor decide la ARISTA y el PROGRESO LOGICO. No mueve el
/// marcador ni la camara. Quien dibuja (`CinematicaVisual`) sigue usando el fix
/// actual en tiempo real y el avance monotonico; la decision puede ir 3 fixes
/// por detras sin que la pantalla se retrase.
library;

import 'dart:math' as math;

import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

/// Diferencia angular absoluta entre dos rumbos, en grados (0–180).
double diferenciaAngular(double a, double b) {
  final d = (normalizarGrados(a) - normalizarGrados(b)).abs() % 360.0;
  return d > 180.0 ? 360.0 - d : d;
}

/// Normaliza un angulo a [0, 360).
double normalizarGrados(double grados) => (grados % 360.0 + 360.0) % 360.0;

/// Rumbo geografico del vector [a] → [b], en grados (0 = norte).
double rumboEntre(LatLng a, LatLng b) {
  const m = 111320.0;
  final dLat = (b.latitude - a.latitude) * m;
  final dLng = (b.longitude - a.longitude) *
      m *
      math.cos((a.latitude + b.latitude) / 2 * math.pi / 180.0);
  if (dLat.abs() < 1e-9 && dLng.abs() < 1e-9) return 0.0;
  return normalizarGrados(math.atan2(dLng, dLat) * 180.0 / math.pi);
}

/// Distancia en metros entre dos coordenadas.
double distanciaMetros(LatLng a, LatLng b) {
  const m = 111320.0;
  final dLat = (a.latitude - b.latitude) * m;
  final dLng = (a.longitude - b.longitude) *
      m *
      math.cos((a.latitude + b.latitude) / 2 * math.pi / 180.0);
  return math.sqrt(dLat * dLat + dLng * dLng);
}

/// Proyeccion de [p] sobre el segmento [a]–[b]: `(fraccion, distancia)`.
(double, double) proyectarEnSegmento(LatLng p, LatLng a, LatLng b) {
  const m = 111320.0;
  final cosLat =
      math.cos((a.latitude + b.latitude) / 2 * math.pi / 180.0);
  final ax = a.longitude * m * cosLat;
  final ay = a.latitude * m;
  final bx = b.longitude * m * cosLat;
  final by = b.latitude * m;
  final px = p.longitude * m * cosLat;
  final py = p.latitude * m;
  final dx = bx - ax;
  final dy = by - ay;
  final len2 = dx * dx + dy * dy;
  if (len2 < 1e-9) return (0.0, distanciaMetros(p, a));
  final t = (((px - ax) * dx + (py - ay) * dy) / len2).clamp(0.0, 1.0);
  final qx = ax + t * dx;
  final qy = ay + t * dy;
  return (t, math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy)));
}

/// Sentido en el que se recorre una arista.
enum SentidoArista { ruta, grafo }

/// Arista dirigida de la red de matching.
///
/// En una ruta es un tramo de su polilinea (siempre hacia delante). En un grafo
/// local es una calle entre dos nodos, y el backend ya entrega las dos
/// direcciones cuando la via no es de sentido unico.
class AristaTraza {
  AristaTraza({
    required this.id,
    required this.geometria,
    required this.nodoInicio,
    required this.nodoFin,
    required this.nombre,
    required this.calleId,
    required this.oneway,
    required this.sentido,
    this.avanceInicio = 0.0,
  })  : largo = _largo(geometria),
        clave = '$calleId|$nodoInicio|$nodoFin|${_largo(geometria).round()}',
        rumbo = _rumbo(geometria);

  /// Indice dentro de la red. Solo es estable dentro de una misma geometria.
  final int id;
  final List<LatLng> geometria;
  final int nodoInicio;
  final int nodoFin;
  final String? nombre;
  final String? calleId;
  final bool oneway;
  final SentidoArista sentido;

  /// Avance (metros) del inicio de la arista sobre la polilinea de la ruta.
  final double avanceInicio;

  /// Longitud total, en metros.
  final double largo;

  /// Rumbo del primer tramo, en grados.
  final double rumbo;

  /// Identidad estable entre reconstrucciones (misma calle y mismos nodos).
  final String clave;

  LatLng get inicio => geometria.first;
  LatLng get fin => geometria.last;

  double get avanceFin => avanceInicio + largo;

  /// Punto a [t] (0..1) de la arista.
  LatLng puntoEn(double t) {
    if (geometria.length < 2) return inicio;
    final f = t.clamp(0.0, 1.0);
    final acumulado = _acumulada(geometria);
    final objetivo = acumulado.last * f;
    var lo = 0;
    var hi = geometria.length - 2;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (acumulado[mid + 1] < objetivo) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final base = acumulado[lo];
    final largo = acumulado[lo + 1] - base;
    final dentro = largo <= 1e-6 ? 0.0 : ((objetivo - base) / largo).clamp(0.0, 1.0);
    final a = geometria[lo];
    final b = geometria[lo + 1];
    return LatLng(
      a.latitude + (b.latitude - a.latitude) * dentro,
      a.longitude + (b.longitude - a.longitude) * dentro,
    );
  }

  static double _largo(List<LatLng> geom) {
    var total = 0.0;
    for (var i = 1; i < geom.length; i++) {
      total += distanciaMetros(geom[i - 1], geom[i]);
    }
    return total;
  }

  static double _rumbo(List<LatLng> geom) =>
      geom.length < 2 ? 0.0 : rumboEntre(geom.first, geom[1]);

  static List<double> _acumulada(List<LatLng> geom) {
    final acc = List<double>.filled(geom.length, 0.0);
    for (var i = 1; i < geom.length; i++) {
      acc[i] = acc[i - 1] + distanciaMetros(geom[i - 1], geom[i]);
    }
    return acc;
  }
}

/// Red sobre la que corre el Viterbi.
class RedTraza {
  RedTraza({
    required this.aristas,
    required this.modo,
    Map<int, List<int>>? salientes,
    Map<int, LatLng>? nodos,
  })  : salientes = salientes ?? const {},
        nodos = nodos ?? const {};

  final List<AristaTraza> aristas;
  final SentidoArista modo;

  /// Nodo → aristas que salen de el (solo grafo).
  final Map<int, List<int>> salientes;

  /// Nodo → coordenada (solo grafo).
  final Map<int, LatLng> nodos;

  bool get vacia => aristas.isEmpty;

  /// Arista de una ruta: un tramo por cada par consecutivo de puntos.
  factory RedTraza.desdeRuta(List<LatLng> ruta) {
    final aristas = <AristaTraza>[];
    var acumulado = 0.0;
    for (var i = 0; i < ruta.length - 1; i++) {
      final a = ruta[i];
      final b = ruta[i + 1];
      final largo = distanciaMetros(a, b);
      if (largo < 0.4) continue;
      aristas.add(AristaTraza(
        id: aristas.length,
        geometria: <LatLng>[a, b],
        nodoInicio: i,
        nodoFin: i + 1,
        nombre: null,
        calleId: 'ruta',
        oneway: true,
        sentido: SentidoArista.ruta,
        avanceInicio: acumulado,
      ));
      acumulado += largo;
    }
    return RedTraza(aristas: aristas, modo: SentidoArista.ruta);
  }

  /// Construye la red dirigida a partir del campo `grafo` del backend.
  ///
  /// [calles] permite quedarse solo con las vias dentro del radio util; el
  /// backend ya las recorta, pero un grafo viejo puede traer de mas.
  static RedTraza? desdeJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final crudas = json['aristas'];
    if (crudas is! List || crudas.isEmpty) return null;

    final nodos = <int, LatLng>{};
    for (final n in (json['nodos'] as List<dynamic>? ?? const [])) {
      if (n is! Map) continue;
      final id = (n['id'] as num?)?.toInt();
      final lat = (n['lat'] as num?)?.toDouble();
      final lon = (n['lon'] as num?)?.toDouble();
      if (id == null || lat == null || lon == null) continue;
      nodos[id] = LatLng(lat, lon);
    }

    final aristas = <AristaTraza>[];
    for (final a in crudas) {
      if (a is! Map) continue;
      final id = (a['id'] as num?)?.toInt();
      final ni = (a['nodo_inicio'] as num?)?.toInt();
      final nf = (a['nodo_fin'] as num?)?.toInt();
      if (id == null || ni == null || nf == null) continue;
      final geom = <LatLng>[];
      for (final par in (a['geometria'] as List<dynamic>? ?? const [])) {
        if (par is! List || par.length < 2) continue;
        final lat = (par[0] as num?)?.toDouble();
        final lon = (par[1] as num?)?.toDouble();
        if (lat != null && lon != null) geom.add(LatLng(lat, lon));
      }
      if (geom.length < 2) continue;
      aristas.add(AristaTraza(
        id: id,
        geometria: geom,
        nodoInicio: ni,
        nodoFin: nf,
        nombre: a['nombre']?.toString(),
        calleId: a['calle_id']?.toString(),
        oneway: a['oneway'] == true,
        sentido: SentidoArista.grafo,
      ));
    }
    if (aristas.isEmpty) return null;

    final salientes = <int, List<int>>{};
    for (final a in aristas) {
      salientes.putIfAbsent(a.nodoInicio, () => <int>[]).add(a.id);
    }
    return RedTraza(
      aristas: aristas,
      modo: SentidoArista.grafo,
      salientes: salientes,
      nodos: nodos,
    );
  }

  /// `true` si se puede pasar de [a] a [b] en un fix siguiente.
  ///
  /// En ruta, la polilinea ya es un camino: cualquier arista posterior (hasta
  /// un salto razonable) es alcanzable. En grafo manda la adyacencia real; se
  /// tolera un salto de hasta 25 m entre nodos por la cuantizacion de OSM, no
  /// por "indice + 1" como hacia la heuristica anterior.
  bool conecta(AristaTraza a, AristaTraza b) {
    if (a.id == b.id) return true;
    if (modo == SentidoArista.ruta) {
      if (b.avanceInicio < a.avanceInicio - 2.0) return false;
      return b.avanceInicio - a.avanceInicio <= 150.0;
    }
    final salidas = salientes[a.nodoFin];
    if (salidas != null && salidas.contains(b.id)) return true;
    final fin = nodos[a.nodoFin];
    final inicio = nodos[b.nodoInicio];
    if (fin != null && inicio != null) {
      return distanciaMetros(fin, inicio) <= 25.0;
    }
    return false;
  }
}

/// Un fix de la ventana del matcher.
class FixTraza {
  const FixTraza({
    required this.posicion,
    required this.sigma,
    required this.ms,
    this.rumbo,
    this.velocidadMps = 0,
  });

  final LatLng posicion;

  /// Radio de incertidumbre horizontal (metros). Nunca baja de 8 m.
  final double sigma;
  final int ms;

  /// Rumbo del vehiculo (GPS/IMU), o `null` si no es fiable.
  final double? rumbo;
  final double velocidadMps;
}

/// Decision del matcher para un fix concreto.
class MatchTraza {
  const MatchTraza({
    required this.arista,
    required this.t,
    required this.distancia,
    required this.posterior,
    required this.ambiguo,
    required this.candidatas,
  });

  final AristaTraza? arista;
  final double t;
  final double distancia;
  final double posterior;
  final bool ambiguo;
  final List<CandidataTraza> candidatas;

  bool get hayArista => arista != null;
}

/// Candidata evaluada en un fix, para diagnostico.
class CandidataTraza {
  const CandidataTraza({
    required this.arista,
    required this.t,
    required this.distancia,
    required this.diferenciaRumbo,
    required this.emision,
    required this.posterior,
    required this.conectada,
    this.motivo,
  });

  final AristaTraza arista;
  final double t;
  final double distancia;
  final double? diferenciaRumbo;
  final double emision;
  final double posterior;
  final bool conectada;
  final String? motivo;
}

class _Cand {
  _Cand(this.arista, this.t, this.distancia, this.emision);

  final AristaTraza arista;
  final double t;
  final double distancia;
  final double emision;

  double get avance => arista.avanceInicio + arista.largo * t;
}

/// Viterbi + forward-backward sobre una ventana de fixes.
class DecisorTraza {
  DecisorTraza({
    this.kGating = 3.0,
    this.radioMinimoM = 10.0,
    this.pesoRumbo = 1.0,
    this.sigmaRumboGrados = 45.0,
    this.maxCandidatas = 10,
  });

  /// Cuantas sigmas cubre la elipse de gating.
  final double kGating;

  /// Radio minimo de gating (GPS sin accuracy declarada).
  final double radioMinimoM;

  /// Peso de la penalizacion por rumbo.
  final double pesoRumbo;

  /// Desviacion tipica del rumbo, en grados.
  final double sigmaRumboGrados;
  final int maxCandidatas;

  /// Ejecuta el matcher sobre [ventana] y devuelve la decision de CADA fix.
  ///
  /// [centroAvance] y [ventanaAvance] limitan las candidatas de una ruta a la
  /// zona de progreso plausible, para que un fix malo no enganche la polilinea
  /// 2 km mas adelante. En grafo se recorre entero (es pequeno).
  List<MatchTraza> ejecutar(
    RedTraza red,
    List<FixTraza> ventana, {
    double? centroAvance,
    double ventanaAvance = 200.0,
    String? claveActual,
  }) {
    if (ventana.isEmpty || red.vacia) {
      return List<MatchTraza>.filled(
        ventana.length,
        const MatchTraza(
          arista: null,
          t: 0,
          distancia: double.infinity,
          posterior: 0,
          ambiguo: false,
          candidatas: <CandidataTraza>[],
        ),
      );
    }

    final porFix = <List<_Cand>>[];
    for (final fix in ventana) {
      porFix.add(_candidatas(red, fix,
          centroAvance: centroAvance, ventanaAvance: ventanaAvance));
    }

    // Forward con punteros para reconstruir el mejor camino.
    final alfa = <List<double>>[];
    final punteros = <List<int>>[];
    for (var t = 0; t < porFix.length; t++) {
      final cands = porFix[t];
      final fila = List<double>.filled(cands.length, double.negativeInfinity);
      final back = List<int>.filled(cands.length, -1);
      if (cands.isEmpty) {
        alfa.add(fila);
        punteros.add(back);
        continue;
      }
      if (t == 0) {
        for (var c = 0; c < cands.length; c++) {
          fila[c] = cands[c].emision;
        }
      } else {
        final previos = porFix[t - 1];
        for (var c = 0; c < cands.length; c++) {
          var mejor = double.negativeInfinity;
          var mejorP = -1;
          for (var p = 0; p < previos.length; p++) {
            final anterior = alfa[t - 1][p];
            if (!anterior.isFinite) continue;
            final trans = _transicion(red, previos[p], cands[c]);
            if (!trans.isFinite) continue;
            final valor = anterior + trans;
            if (valor > mejor) {
              mejor = valor;
              mejorP = p;
            }
          }
          if (mejorP >= 0) {
            fila[c] = mejor + cands[c].emision;
            back[c] = mejorP;
          }
        }
      }
      alfa.add(fila);
      punteros.add(back);
    }

    // Beta para el posterior. En el ultimo fix vale 0 (log(1)): arrancar toda
    // la tabla en -inf dejaba `alfa + beta` no finito en TODOS los fixes y el
    // posterior salia siempre 0.00, con lo que el matcher nunca confirmaba un
    // cambio de arista.
    final beta = <List<double>>[];
    for (var i = 0; i < porFix.length; i++) {
      beta.add(List<double>.filled(
        porFix[i].length,
        i == porFix.length - 1 ? 0.0 : double.negativeInfinity,
      ));
    }
    for (var t = porFix.length - 2; t >= 0; t--) {
      final actuales = porFix[t];
      final siguientes = porFix[t + 1];
      for (var p = 0; p < actuales.length; p++) {
        var suma = double.negativeInfinity;
        for (var c = 0; c < siguientes.length; c++) {
          final trans = _transicion(red, actuales[p], siguientes[c]);
          if (!trans.isFinite) continue;
          final valor = trans + siguientes[c].emision + beta[t + 1][c];
          suma = _logSumExp(suma, valor);
        }
        beta[t][p] = suma;
      }
    }

    // Camino optimo.
    final camino = List<int>.filled(porFix.length, -1);
    if (porFix.last.isNotEmpty) {
      var mejor = double.negativeInfinity;
      for (var c = 0; c < porFix.last.length; c++) {
        if (alfa.last[c] > mejor) {
          mejor = alfa.last[c];
          camino[porFix.length - 1] = c;
        }
      }
      for (var t = porFix.length - 2; t >= 0; t--) {
        final p = camino[t + 1];
        camino[t] = p >= 0 ? punteros[t + 1][p] : -1;
      }
    }

    final salida = <MatchTraza>[];
    for (var t = 0; t < porFix.length; t++) {
      final cands = porFix[t];
      if (cands.isEmpty) {
        salida.add(const MatchTraza(
          arista: null,
          t: 0,
          distancia: double.infinity,
          posterior: 0,
          ambiguo: false,
          candidatas: <CandidataTraza>[],
        ));
        continue;
      }

      final posteriores = List<double>.filled(cands.length, 0.0);
      var total = double.negativeInfinity;
      for (var c = 0; c < cands.length; c++) {
        total = _logSumExp(total, alfa[t][c] + beta[t][c]);
      }
      for (var c = 0; c < cands.length; c++) {
        final valor = alfa[t][c] + beta[t][c];
        posteriores[c] = total.isFinite && valor.isFinite
            ? math.exp(valor - total)
            : 0.0;
      }

      final elegida = camino[t] >= 0 ? camino[t] : _argMax(alfa[t]);
      final orden = List<int>.generate(cands.length, (i) => i)
        ..sort((a, b) => posteriores[b].compareTo(posteriores[a]));

      final distintas = <int>[];
      final vistos = <String>{};
      for (final i in orden) {
        if (vistos.add(cands[i].arista.clave)) distintas.add(i);
      }
      // El posterior que se publica es el de la arista ELEGIDA (Viterbi), no el
      // maximo de la tabla: el servicio confirma el cambio de arista con este
      // valor, y usar el maximo podria confirmar una arista distinta a la que
      // realmente se va a aplicar. La ambiguedad compara contra la mejor arista
      // distinta que no sea la elegida.
      final pElegida = posteriores[elegida];
      var p2 = 0.0;
      for (final i in distintas) {
        if (i == elegida) continue;
        p2 = math.max(p2, posteriores[i]);
      }
      final ambiguo = p2 >= 0.25 || pElegida < 0.55;

      final detalle = <CandidataTraza>[];
      for (final i in orden.take(5)) {
        final c = cands[i];
        final dif = ventana[t].rumbo == null
            ? null
            : diferenciaAngular(c.arista.rumbo, ventana[t].rumbo!);
        var conectada = claveActual == null || c.arista.clave == claveActual;
        if (!conectada) {
          final actuales =
              cands.where((x) => x.arista.clave == claveActual).toList();
          if (actuales.isNotEmpty) {
            conectada = red.conecta(actuales.first.arista, c.arista);
          }
        }
        String? motivo;
        if (i == elegida) {
          motivo = null;
        } else if (!red.conecta(c.arista, cands[elegida].arista) &&
            !red.conecta(cands[elegida].arista, c.arista)) {
          motivo = 'no conectada';
        } else if (dif != null &&
            dif > 60 &&
            ventana[t].velocidadMps > 2.5) {
          motivo = 'rumbo ${dif.toStringAsFixed(0)}°';
        } else {
          motivo = 'posterior menor';
        }
        detalle.add(CandidataTraza(
          arista: c.arista,
          t: c.t,
          distancia: c.distancia,
          diferenciaRumbo: dif,
          emision: c.emision,
          posterior: posteriores[i],
          conectada: conectada,
          motivo: motivo,
        ));
      }

      salida.add(MatchTraza(
        arista: cands[elegida].arista,
        t: cands[elegida].t,
        distancia: cands[elegida].distancia,
        posterior: pElegida,
        ambiguo: ambiguo,
        candidatas: detalle,
      ));
    }
    return salida;
  }

  List<_Cand> _candidatas(
    RedTraza red,
    FixTraza fix, {
    double? centroAvance,
    double ventanaAvance = 200.0,
  }) {
    final gate = math.max(radioMinimoM, fix.sigma * kGating);
    final lista = <_Cand>[];
    for (final arista in red.aristas) {
      if (red.modo == SentidoArista.ruta && centroAvance != null) {
        if (arista.avanceFin < centroAvance - 60.0) continue;
        if (arista.avanceInicio > centroAvance + ventanaAvance) continue;
      }
      final (t, d) = _proyectarArista(fix.posicion, arista);
      if (d > gate) continue;
      var emision = -0.5 * math.pow(d / math.max(fix.sigma, 1.0), 2).toDouble();
      final rumbo = fix.rumbo;
      if (rumbo != null && fix.velocidadMps >= 1.5) {
        final dif = diferenciaAngular(arista.rumbo, rumbo);
        emision -= pesoRumbo *
            0.5 *
            math.pow(dif / sigmaRumboGrados, 2).toDouble();
      }
      lista.add(_Cand(arista, t, d, emision));
    }
    lista.sort((a, b) => b.emision.compareTo(a.emision));
    if (lista.length > maxCandidatas) return lista.sublist(0, maxCandidatas);
    return lista;
  }

  (double, double) _proyectarArista(LatLng p, AristaTraza arista) {
    var mejorT = 0.0;
    var mejorD = double.infinity;
    var recorrido = 0.0;
    for (var i = 0; i < arista.geometria.length - 1; i++) {
      final a = arista.geometria[i];
      final b = arista.geometria[i + 1];
      final (t, d) = proyectarEnSegmento(p, a, b);
      final largo = distanciaMetros(a, b);
      final global = arista.largo <= 1e-6
          ? 0.0
          : (recorrido + largo * t) / arista.largo;
      if (d < mejorD) {
        mejorD = d;
        mejorT = global.clamp(0.0, 1.0);
      }
      recorrido += largo;
    }
    return (mejorT, mejorD);
  }

  double _transicion(RedTraza red, _Cand a, _Cand b) {
    if (a.arista.id == b.arista.id) {
      // Dentro de la misma arista: penaliza retroceder en el sentido de avance.
      final ds = b.avance - a.avance;
      if (ds >= 0) return -0.02 * ds.clamp(0.0, 100.0);
      return -1.5 - 0.05 * (-ds).clamp(0.0, 100.0);
    }
    if (!red.conecta(a.arista, b.arista)) return double.negativeInfinity;
    if (red.modo == SentidoArista.ruta) {
      final salto = (b.arista.avanceInicio - a.arista.avanceFin).abs();
      return -0.4 - 0.01 * salto.clamp(0.0, 300.0);
    }
    final salidas = red.salientes[a.arista.nodoFin];
    if (salidas != null && salidas.contains(b.arista.id)) return -0.4;
    return -1.2;
  }

  static int _argMax(List<double> valores) {
    var mejor = 0;
    for (var i = 1; i < valores.length; i++) {
      if (valores[i] > valores[mejor]) mejor = i;
    }
    return mejor;
  }

  static double _logSumExp(double a, double b) {
    if (!a.isFinite) return b;
    if (!b.isFinite) return a;
    final maximo = math.max(a, b);
    return maximo + math.log(math.exp(a - maximo) + math.exp(b - maximo));
  }
}
