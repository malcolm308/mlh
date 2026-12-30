import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

/// Convierte un punto WKT "POINT(lng lat)" que devuelve PostGIS a LatLng.
LatLng? parseWktPoint(String? wkt) {
  if (wkt == null) return null;
  final m = RegExp(r'POINT\(\s*([-\d.]+)\s+([-\d.]+)\s*\)').firstMatch(wkt);
  if (m == null) return null;
  final lng = double.tryParse(m.group(1) ?? '');
  final lat = double.tryParse(m.group(2) ?? '');
  if (lat == null || lng == null) return null;
  return LatLng(lat, lng);
}

String? _str(Map<String, dynamic> j, List<String> keys) {
  for (final k in keys) {
    final v = j[k];
    if (v != null && v.toString().isNotEmpty) return v.toString();
  }
  return null;
}

/// Perfil del chofer tal como lo devuelve GET /chofer/{id}.
class DriverProfile {
  final String id;
  final String nombre;
  final String apellidos;
  final String email;
  final String telefono;
  final double fondo;
  final double raiting;
  final String? vehicleType;
  final String vehicleModel;
  final String? licenseNumber;
  final int maxPassengers;
  final bool documentsVerified;
  final String? status;
  final List<String> missingFields;
  final String? codigoReferido;
  /// Mapa `vehicle` crudo (marca, chapa, color, year...) para prellenar.
  final Map<String, dynamic> vehicleData;
  /// perfil (`GET /chofer/{id}`); el backend lo crea si la cuenta es antigua.

  DriverProfile({
    required this.id,
    required this.nombre,
    required this.apellidos,
    required this.email,
    required this.telefono,
    required this.fondo,
    required this.raiting,
    this.vehicleType,
    this.vehicleModel = '',
    this.licenseNumber,
    this.maxPassengers = 4,
    this.documentsVerified = true,
    this.status,
    this.missingFields = const [],
    this.codigoReferido,
    this.vehicleData = const {},
  });

factory DriverProfile.fromJson(Map<String, dynamic> j) {
    final nombre =
        _str(j, ['Nombre', 'nombre', 'name']) ?? _nested(j, 'profile', 'name') ?? '';
    final apellidos =
        _str(j, ['Apellidos', 'apellidos']) ?? '';
    final vehicle = j['vehicle'];
    // El tipo de vehiculo llega en varias claves segun por donde se creo la
    // cuenta. `vehicle.servicio` es la que escribe el registro con fotos, y antes
    // no se leia: el tipo llegaba null a la app y el backend, al no recibeirlo,
    // devolvia TODAS las ofertas. Un basico veia las de moto.
    final vtype = vehicle is Map
        ? (vehicle['servicio'] ??
            vehicle['type'] ??
            vehicle['tipo'] ??
            j['vehicle_type'] ??
            j['type_vehicle'])
        : (j['vehicle_type'] ?? j['type_vehicle']);
    return DriverProfile(
      id: (j['_id'] ?? j['id'] ?? '').toString(),
      nombre: nombre,
      apellidos: apellidos,
      email: _str(j, ['email']) ?? '',
      telefono: _str(j, ['numero_de_telefono', 'phone']) ?? '',
      fondo: (j['Fondo'] ?? j['fondo'] ?? 0).toDouble(),
      raiting: (j['raiting'] ?? j['rating'] ?? j['Rating'] ?? 5.0).toDouble(),
      vehicleType: _normalizarTipo(vtype),
      vehicleModel: _vehicleModelOf(j),
      licenseNumber: _str(j, ['license_number', 'licenseNumber']),
      maxPassengers: (j['max_passengers'] ?? 4).toInt(),
      documentsVerified: (j['documents_verified'] ?? true) == true,
      status: (j['status'] ?? j['estado_habilitacion'])?.toString(),
      missingFields: (j['missing_fields'] is List)
          ? (j['missing_fields'] as List).map((e) => e.toString()).toList()
          : const [],
      codigoReferido: _str(j, ['codigo_referido']),
      vehicleData:
          vehicle is Map ? Map<String, dynamic>.from(vehicle) : const {},
    );
  }

  /// Tipo de vehiculo del chofer, ya normalizado.
  ///
  /// Si el chofer no tiene tipo declarado devuelve null a proposito: no se
  /// inventa un 'basico'. Con null no llegan ofertas, que es lo correcto; con un
  /// tipo inventado llegan ofertas de un vehiculo que no es el suyo.
  String? get tipoVehiculo => _normalizarTipo(vehicleType);

  /// Sin tipo declarado no se puede trabajar con seguridad.
  bool get sinTipoVehiculo => tipoVehiculo == null;

  String get fullName => '$nombre $apellidos'.trim();
}

/// Una vehiculo de "Mi Garaje", tal como lo devuelve `/driver/vehicles`.
class DriverVehicle {
  final String id;
  final String driverId;
  final String? tipoVehiculo;
  final String? marca;
  final String? modelo;
  final String? matricula;
  final String estado;      // pendiente | aprobado | rechazado
  final bool esActivo;
  final String? creado;
  final String? motivo;

  /// Fotos del vehiculo: campo → estado/archivo. Los 5 campos que exige el
  /// registro son: exterior frente/atras, interior frente/atras y circulacion.
  final Map<String, FotoVehiculo> fotos;

  /// Campos que TODAVIA no tienen foto subida.
  final List<String> fotosFaltantes;

  /// Ruta relativa de la foto exterior (delantera o trasera) que el backend
  /// publica en `/garaje/imagen/{archivo}`. Requiere token para descargarla.
  final String? fotoExteriorUrl;

  /// Foto exterior DELANTERA. Es la imagen protagonista de la tarjeta del
  /// garaje; si falta, la tarjeta pinta el icono genérico.
  final String? fotoExteriorDelante;

  const DriverVehicle({
    required this.id,
    required this.driverId,
    required this.estado,
    required this.esActivo,
    this.tipoVehiculo,
    this.marca,
    this.modelo,
    this.matricula,
    this.creado,
    this.motivo,
    this.fotos = const {},
    this.fotosFaltantes = const [],
    this.fotoExteriorUrl,
    this.fotoExteriorDelante,
  });

  /// Etiqueta de estado legible para la interfaz.
  String get estadoEtiqueta => switch (estado) {
        'aprobado' => 'Aprobado',
        'rechazado' => 'Rechazado',
        _ => 'Pendiente',
      };

  /// Solo un vehiculo aprobado puede marcarse como activo.
  bool get esAprobado => estado == 'aprobado';

  factory DriverVehicle.fromJson(Map<String, dynamic> j) => DriverVehicle(
        id: (j['id'] ?? '').toString(),
        driverId: (j['driver_id'] ?? '').toString(),
        estado: (j['estado'] ?? '').toString(),
        esActivo: (j['es_activo'] ?? false) == true,
        tipoVehiculo: _normalizarTipo(
            j['tipo_vehiculo'] ?? j['vehicle_type']),
        marca: _str(j, ['marca', 'Marca']),
        modelo: _str(j, ['modelo', 'model']),
        matricula: _str(j, ['matricula', 'chapa']),
        creado: j['creado']?.toString(),
        motivo: j['motivo']?.toString(),
        fotos: ((j['fotos'] ?? const {}) as Map).map(
          (k, v) => MapEntry(k.toString(),
              FotoVehiculo.fromJson((v as Map).cast<String, dynamic>())),
        ),
        fotosFaltantes: ((j['fotos_faltantes'] ?? const []) as List)
            .map((c) => c.toString())
            .toList(),
        fotoExteriorUrl: _str(j, ['foto_exterior_url']),
        fotoExteriorDelante: _str(j, ['foto_exterior_delante']),
      );
}

/// Estado de UNA foto del vehiculo (subida/aprobada/rechazada).
class FotoVehiculo {
  final String archivo;
  final String estado; // pendiente | aprobado | rechazado
  final String? motivo;

  const FotoVehiculo({
    required this.archivo,
    required this.estado,
    this.motivo,
  });

  factory FotoVehiculo.fromJson(Map<String, dynamic> j) => FotoVehiculo(
        archivo: (j['archivo'] ?? '').toString(),
        estado: (j['estado'] ?? 'pendiente').toString(),
        motivo: j['motivo']?.toString(),
      );
}

/// Normaliza un tipo de vehiculo: quita tildes, espacios y mayusculas.
///
/// Hace falta porque la base guarda 'básico' con tilde y la app escribe
/// 'basico'. Comparar sin normalizar haria que un chofer basico no viera sus
/// propias ofertas, que es el mismo fallo pero del lado opuesto, y igual de malo.
String? _normalizarTipo(Object? valor) {
  if (valor == null) return null;
  var texto = valor.toString().trim();
  if (texto.isEmpty) return null;
  // 'básico' -> 'basico'. Se recorre el mapa en vez de usar una libreria de
  // acentos porque son nueve letras y el proyecto no tiene esa dependencia.
  const acentos = {
    'á': 'a', 'é': 'e', 'í': 'i', 'ó': 'o', 'ú': 'u',
    'Á': 'a', 'É': 'e', 'Í': 'i', 'Ó': 'o', 'Ú': 'u', 'ü': 'u', 'Ü': 'u',
    'ñ': 'n',
  };
  texto = texto.split('').map((c) => acentos[c] ?? c).join();
  return texto.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
}

/// Extrae "Marca model" del dict `vehicle` (ej. "Lada 2105").
String _vehicleModelOf(Map<String, dynamic> j) {
  final v = j['vehicle'];
  if (v is Map) {
    final marca = v['Marca']?.toString() ?? '';
    final model = v['model']?.toString() ?? '';
    final s = '$marca $model'.trim();
    if (s.isNotEmpty) return s;
  }
  return _str(j, ['vehicle_model', 'vehicleModel']) ?? '';
}

String? _nested(Map<String, dynamic> j, String key, String sub) {
  final v = j[key];
  if (v is Map) return v[sub]?.toString();
  return null;
}

/// Normaliza el metodo de pago a las tres etiquetas que usa la app.
///
/// El backend guarda 'Efectivo', 'Billetera' o 'Transferencia'. Cualquier
/// valor viejo, vacio o desconocido se trata como efectivo: es el metodo por
/// defecto y evita que el chofer vea una etiqueta en blanco.
String _normalizarMetodoPago(dynamic valor) {
  final v = (valor ?? '').toString().trim().toLowerCase();
  if (v == 'billetera' || v.contains('wallet')) return 'Billetera';
  if (v == 'transferencia' || v.contains('transfer')) return 'Transferencia';
  return 'Efectivo';
}

/// Fecha ISO del backend interpretada como UTC.
///
/// PostgreSQL guarda estas columnas como TIMESTAMP sin zona y las serializa sin
/// sufijo. Si se parsean a secas, Dart las toma como hora local y el reloj se
/// descuadra por el desfase del pais.
DateTime? _utcDeTexto(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  final parsed = DateTime.tryParse(raw.trim());
  if (parsed == null) return null;
  if (parsed.isUtc) return parsed;
  return DateTime.utc(
    parsed.year,
    parsed.month,
    parsed.day,
    parsed.hour,
    parsed.minute,
    parsed.second,
    parsed.millisecond,
    parsed.microsecond,
  );
}

/// Viaje sin asignar (oferta) o viaje activo.
class TripOffer {
  final String tripId;
  final String? clientId;
  final LatLng? pickup;
  final LatLng? dropoff;
  final double? precioEstimado;
  final String vehicleType;
  final int numPasajes;
  final bool equipaje;
  final bool mascota;
  final double? distanciaChoferKm;
  final String? clientName;
  final String? clientPhone;
final String status;
  final String? requestedAt;

  /// Cuando el chófer marco "He llegado" al punto de recogida.
  ///
  /// Es el arranque del reloj de espera: hasta que el pasajero no pulse
  /// "Iniciar viaje", este tiempo es del pasajero. Los primeros
  /// `tiempo_espera_cortesia_minutos` no se cobran y el resto se le paga al
  /// chófer como si fuera tiempo de trayecto.
  final String? horaLlegada;

  /// Momento en que el chofer pulso "Iniciar viaje" (`started_at`).
  ///
  /// Es el origen del reloj de tiempo real del trayecto. El backend lo publica
  /// como `hora_inicio_viaje` en `GET /trips/{id}` y la app lo interpreta como
  /// UTC, igual que `horaLlegada`.
  final String? horaInicio;

  /// Segundos que el pasajero estuvo esperando, si el viaje ya empezo.
  ///
  /// Lo calcula el backend. Aqui no se cuenta con el reloj del telefono porque
  /// la hora de llegada y la de inicio las pone el servidor y son las que se
  /// cobran.
  final int? esperaSegs;

  /// De esos segundos, los que se cobran al pasajero por pasar de la cortesia.
  final int? excedenteEsperaSegs;

  /// Minutos de espera que regala la plataforma, para poder escribir
  /// "de los N min que lleva esperando, 2 son gratis".
  final int? cortesiaMin;
  final String? requestAddress;
  final String? dropoffAddress;
  final double? totalFare;

  /// Precio que se cobraria si el viaje se cerrara ahora, calculado por el
  /// backend con el tiempo real transcurrido. Solo informativo: el definitivo
  /// lo decide `complete_trip` al cerrar.
  final double? precioProvisional;

  /// Segundos de trayecto y segundos facturables (trayecto + excedente de
  /// espera) que el backend calculo en el ultimo sondeo.
  final int? tiempoTranscurridoSecs;
  final int? tiempoFacturableSecs;

  /// Duracion facturable guardada cuando el viaje ya esta cerrado.
  final int? durationSecs;

  final double? distanceKm;
  final String currency;
  final int? offerExpiresInSecs;

  /// Metodo con el que el pasajero paga el viaje.
  ///
  /// Se muestra en la oferta y en el panel del viaje en curso. Ya viene
  /// normalizado a 'Efectivo', 'Billetera' o 'Transferencia'.
  final String paymentMethod;

  /// Chofer adjudicado al viaje, si lo hay.
  ///
  /// Lo devuelve el backend en `driver_id` de `getTrip`. Se usa para saber si
  /// un viaje que desaparece del sondeo lo tomó otro chofer o lo ganó este:
  /// si el `driver_id` es el nuestro, no es un viaje perdido.
  final String? tripDriverId;

  /// True si la cotizacion trae aplicada la campana promocional del cliente.
  final bool campanaPromocional;

  /// Saldo de la bolsa promocional del cliente que se uso.
  final double saldoPromocionalUsado;

  /// Saldo real (Fondo) del cliente que se uso.
  final double saldoRealUsado;

  /// Pago virtual total (promo + real) cubierto por billeteras del cliente.
  final double pagoBilleteraTotal;

  /// Excedente que paga el cliente fuera de la billetera (mano/transferencia).
  final double montoExcedente;

  /// Metodo por el que se paga el excedente: Efectivo o Transferencia (o null).
  final String? metodoPagoExcedente;

  /// Abono total a la billetera del chofer (pago virtual + bono).
  final double montoBilleteraChofer;

  /// Excedente que paga el cliente fuera de la bolsa (compatibilidad).
  final double montoRestante;

  /// Bono extra que recibe el chofer al cerrar el viaje con campana.
  final double bonoChoferCampana;

  /// Multiplicador de demanda CONGELADO al pedirse el viaje (0.50-1.50).
  ///
  /// Lo calculo el backend en la zona de origen y quedo grabado con el
  /// viaje: si el panel edita la zona despues, este valor NO cambia.
  /// `null` = viaje sin politica aplicada (equivalente a 1.00).
  final double? surgeMultiplier;

  /// Municipio de La Habana donde quedo congelado el multiplicador.
  final String? surgeZoneId;

  TripOffer({
    required this.tripId,
    this.clientId,
    this.pickup,
    this.dropoff,
    this.precioEstimado,
    this.vehicleType = 'basico',
    this.numPasajes = 1,
    this.equipaje = false,
    this.mascota = false,
    this.distanciaChoferKm,
    this.clientName,
    this.clientPhone,
    this.status = 'requested',
    this.requestedAt,
    this.horaLlegada,
    this.horaInicio,
    this.esperaSegs,
    this.excedenteEsperaSegs,
    this.cortesiaMin,
    this.requestAddress,
    this.dropoffAddress,
    this.totalFare,
    this.precioProvisional,
    this.tiempoTranscurridoSecs,
    this.tiempoFacturableSecs,
    this.durationSecs,
    this.distanceKm,
this.currency = 'CUP',
    this.offerExpiresInSecs,
    this.paymentMethod = 'Efectivo',
    this.tripDriverId,
    this.campanaPromocional = false,
    this.saldoPromocionalUsado = 0,
    this.saldoRealUsado = 0,
    this.pagoBilleteraTotal = 0,
    this.montoExcedente = 0,
    this.metodoPagoExcedente,
    this.montoBilleteraChofer = 0,
    this.montoRestante = 0,
    this.bonoChoferCampana = 0,
    this.surgeMultiplier,
    this.surgeZoneId,
  });

  /// Hay desglose de pago a mostrar (abono virtual y/o excedente externo).
  bool get tieneDesglosePago => montoBilleteraChofer > 0 || montoExcedente > 0;

  /// Compatibilidad.
  bool get tieneCampana => campanaPromocional && saldoPromocionalUsado > 0;

  /// Dinero que el chofer cobra en mano al cerrar el viaje.
  double get efectivoACobrar {
    final metodo = metodoPagoExcedente ?? paymentMethod;
    if (montoExcedente > 0 && _normalizarMetodoPago(metodo) == 'Efectivo') {
      return montoExcedente;
    }
    return 0;
  }

  /// Abono total a la billetera del chofer (virtual + bono).
  double get abonoBilletera => montoBilleteraChofer > 0
      ? montoBilleteraChofer
      : (tieneCampana ? saldoPromocionalUsado : 0);

  /// Segundos de espera que se cobran al pasajero.
  ///
  /// Lo calcula el backend al cerrar el viaje y lo guarda en el viaje. Mientras
  /// el viaje sigue en marcha se usa este getter, que aplica la misma regla:
  /// gratis lo que quepa en la cortesía, pagado el resto. Se duplica aqui a
  /// proposito, para que el contador que ve el chófer vaya cambiando solo sin
  /// tener que pegarle al servidor cada segundo.
  int get excedenteEsperaVivo {
    if (excedenteEsperaSegs != null) return excedenteEsperaSegs!;
    final espera = esperaSegs ?? 0;
    if (espera <= 0) return 0;
    final gratis = cortesiaTotalSegs;
    final exceso = espera - gratis;
    return exceso > 0 ? exceso : 0;
  }

  /// Segundos de cortesía que regala la plataforma en este viaje.
  int get cortesiaTotalSegs => (cortesiaMin ?? 4) * 60;

  /// `hora_llegada` interpretada como UTC.
  DateTime? get horaLlegadaUtc => _utcDeTexto(horaLlegada);

  /// `hora_inicio_viaje` interpretada como UTC.
  DateTime? get horaInicioUtc => _utcDeTexto(horaInicio);

  /// Tiempo real transcurrido desde que empezó el trayecto.
  ///
  /// Se pinta con el reloj del servidor (`api.ahoraUtc`), no con el del
  /// teléfono. Entre sondeos se interpola con esa misma hora; si el backend
  /// todavía no mandó el dato, se usa el último valor que mandó.
  int tiempoEnViajeSegs(DateTime ahoraUtc) {
    final inicio = horaInicioUtc;
    if (inicio == null) return tiempoTranscurridoSecs ?? 0;
    final segundos = ahoraUtc.difference(inicio).inSeconds;
    if (segundos > 0) return segundos;
    return tiempoTranscurridoSecs ?? 0;
  }

  /// Espera en vivo: usa el dato del backend cuando el viaje ya empezó y, si
  /// el pasajero todavía no ha subido, el tiempo transcurrido desde
  /// `hora_llegada`. El reloj que se pasa es el del servidor (`ahoraUtc`), no
  /// el del teléfono.
  int esperaVivaSegs(DateTime ahoraUtc) {
    final llegada = horaLlegadaUtc;
    if (llegada == null) return esperaSegs ?? 0;

    // `esperaSegs` es una foto del ultimo sondeo: si se devuelve tal cual, el
    // contador se queda clavado en ese valor y la cortesia "no corre". Mientras
    // el pasajero no sube, se calcula cada segundo desde `hora_llegada` con el
    // reloj del servidor. Cuando el viaje ya empezo, el fin es `hora_inicio`:
    // ahi la espera es la que ocurrio antes de subir y no debe seguir subiendo.
    final fin = status == 'driver_arrived'
        ? ahoraUtc
        : (horaInicioUtc ?? ahoraUtc);
    final segundos = fin.difference(llegada).inSeconds;
    return segundos > 0 ? segundos : (esperaSegs ?? 0);
  }

  /// Segundos de cortesía que quedan. Cero cuando ya se agotó.
  int cortesiaRestanteSegs(DateTime ahoraUtc) {
    final restante = cortesiaTotalSegs - esperaVivaSegs(ahoraUtc);
    return restante > 0 ? restante : 0;
  }

  /// Excedente que se está cobrando ya, calculado en vivo con la misma regla
  /// que aplica el backend al cerrar el viaje.
  int excedenteVivo(DateTime ahoraUtc) {
    // Igual que la espera: mientras se espera al pasajero, el excedente se
    // recalcula con el reloj en vez de quedarse con el valor del ultimo sondeo.
    if (status == 'driver_arrived') {
      final excesoVivo = esperaVivaSegs(ahoraUtc) - cortesiaTotalSegs;
      return excesoVivo > 0 ? excesoVivo : 0;
    }
    if (excedenteEsperaSegs != null) return excedenteEsperaSegs!;
    final exceso = esperaVivaSegs(ahoraUtc) - cortesiaTotalSegs;
    return exceso > 0 ? exceso : 0;
  }

  /// `true` cuando el pasajero ya está esperando y todavía no ha subido.
  bool get esperandoPasajero =>
      status == 'driver_arrived' && horaLlegada != null;

  /// Espera formateada para pintar, por ejemplo "8 min" o "1:05".
  String get esperaLegible {
    final total = esperaSegs ?? 0;
    if (total <= 0) return '0 min';
    final minutos = total ~/ 60;
    final segundos = total % 60;
    if (minutos == 0) return '$segundos s';
    if (segundos == 0) return '$minutos min';
    return '$minutos:${segundos.toString().padLeft(2, '0')} min';
  }

  factory TripOffer.fromJson(Map<String, dynamic> j) => TripOffer(
        tripId: (j['trip_id'] ?? '').toString(),
        clientId: j['client_id']?.toString(),
        pickup: parseWktPoint(j['request_location']?.toString() ??
            j['pickup_location']?.toString()),
        dropoff: parseWktPoint(j['dropoff_location']?.toString()),
        precioEstimado: (j['precio_estimado'] ?? j['precioEstimado'])?.toDouble(),
        vehicleType: (j['vehicle_type'] ?? 'basico').toString(),
        numPasajes: (j['num_pasajes'] ?? 1).toInt(),
        equipaje: (j['equipaje'] ?? false) == true,
        mascota: (j['mascota'] ?? false) == true,
        distanciaChoferKm:
            (j['distance_from_driver_km'] ?? j['distance_from_driver_km'])?.toDouble(),
        clientName: j['client_name']?.toString(),
        clientPhone: j['client_phone']?.toString(),
        status: (j['status'] ?? 'requested').toString(),
        requestedAt: j['requested_at']?.toString(),
        horaLlegada: j['hora_llegada']?.toString(),
        horaInicio: j['hora_inicio_viaje']?.toString(),
        esperaSegs: (j['espera_segundos'])?.toInt(),
        excedenteEsperaSegs: (j['excedente_espera_segundos'])?.toInt(),
        cortesiaMin: (j['tiempo_espera_cortesia_minutos'])?.toInt(),
        requestAddress: j['request_address']?.toString(),
        dropoffAddress: j['dropoff_address']?.toString(),
        totalFare: (j['total_fare'])?.toDouble(),
        precioProvisional: (j['precio_provisional'])?.toDouble(),
        tiempoTranscurridoSecs: (j['tiempo_transcurrido_secs'])?.toInt(),
        tiempoFacturableSecs: (j['tiempo_facturable_secs'])?.toInt(),
        durationSecs: (j['duration_secs'])?.toInt(),
        distanceKm: (j['distance_km'])?.toDouble(),
currency: (j['currency'] ?? 'CUP').toString(),
        offerExpiresInSecs: (j['offer_expires_in_secs'])?.toInt(),
        paymentMethod: _normalizarMetodoPago(j['payment_method']),
        tripDriverId: j['driver_id']?.toString(),
        campanaPromocional: j['campana_promocional'] == true,
        saldoPromocionalUsado:
            (j['saldo_promocional_usado'] as num?)?.toDouble() ?? 0,
        saldoRealUsado: (j['saldo_real_usado'] as num?)?.toDouble() ?? 0,
        pagoBilleteraTotal:
            (j['pago_billetera_total'] as num?)?.toDouble() ?? 0,
        montoExcedente: (j['monto_excedente'] as num?)?.toDouble() ??
            (j['monto_restante'] as num?)?.toDouble() ??
            0,
        metodoPagoExcedente: j['metodo_pago_excedente']?.toString(),
        montoBilleteraChofer:
            (j['monto_billetera_chofer'] as num?)?.toDouble() ??
                (j['abono_billetera'] as num?)?.toDouble() ??
                0,
        montoRestante: (j['monto_restante'] as num?)?.toDouble() ??
            (j['monto_excedente'] as num?)?.toDouble() ??
            0,
        bonoChoferCampana:
            (j['bono_chofer_campana'] as num?)?.toDouble() ?? 0,
        surgeMultiplier: (j['surge_multiplier_applied'] as num?)?.toDouble(),
        surgeZoneId: j['surge_zone_id']?.toString(),
      );
}

/// Resultado de completar un viaje.
class CompletedTrip {
  final String tripId;
  final double distanceKm;
  final int durationSecs;
  final double baseFare;
  final double distanceFare;
  final double timeFare;
  final double tip;
  final double totalFare;
  final double commission;

  /// Tasa de comision aplicada: 0.15 normal, 0.10 en el 3er viaje del dia.
  final double commissionRate;

  /// Etiqueta lista para pintar, por ejemplo "15%" o "10%".
  final String commissionLabel;

  /// `true` cuando este viaje uso el descuento del 3er viaje del dia.
  final bool commissionDiscount;

  final String currency;
  final String? appliedRule;

  /// Metodo con el que se pago el viaje ('Efectivo', 'Billetera' o
  /// 'Transferencia'). El recibo lo muestra para que el chofer sepa de donde
  /// salio el dinero y si lleva recargo por transferencia.
  final String paymentMethod;

  /// Coeficiente por distancia que se aplicó a este viaje.
  ///
  /// El kilometraje se cobra multiplicado por este valor, así que por debajo
  /// del tramo corto el chofer percibe menos de lo que daría `price_per_km` a
  /// pelo. Se guarda y se muestra para que la cifra del recibo no aparezca sin
  /// explicación.
  final double? coeficienteAplicado;

  /// Lo que el kilometraje habría costado sin ese coeficiente.
  final double? distanceFareSinCoeficiente;

  /// Segundos que el pasajero estuvo esperando, y de ellos los que se pagaron.
  ///
  /// La espera de cortesía es el único momento del viaje en el que el chofer
  /// está parado y cobrando. Mostrarlo es la mitad del trabajo: sin esto, el
  /// chofer no tiene forma de saber si le ha tocado esperar de más.
  final int? esperaSegs;
  final int? excedenteEsperaSegs;
  final double descuentoCliente;
  final double descuentoReferido;

  /// Descuento automatico del 10 % del primer viaje del cliente. Va aparte
  /// para que el recibo del chofer muestre por que cobro menos.
  final double descuentoPrimerViaje;

  /// Descuento de la bonificacion al cliente por viajes completados.
  final double descuentoBonoCliente;
  final double recargoReintento;
  final double recargoTransferencia;
  final double montoCobrado;
  final bool campanaPromocional;
  final double saldoPromocionalUsado;
  final double saldoRealUsado;
  final double pagoBilleteraTotal;
  final double montoExcedente;
  final String? metodoPagoExcedente;
  final double efectivoCliente;
  final double bonoChoferCampana;
  final double montoBilleteraChofer;
  final double abonoBilletera;

  CompletedTrip({
    required this.tripId,
    required this.distanceKm,
    required this.durationSecs,
    required this.baseFare,
    required this.distanceFare,
    required this.timeFare,
    required this.tip,
    required this.totalFare,
    required this.commission,
    required this.currency,
    this.commissionRate = 0.15,
    this.commissionLabel = '15%',
    this.commissionDiscount = false,
    this.appliedRule,
    this.paymentMethod = 'Efectivo',
    this.coeficienteAplicado,
    this.distanceFareSinCoeficiente,
    this.esperaSegs,
    this.excedenteEsperaSegs,
    this.descuentoCliente = 0,
    this.descuentoReferido = 0,
    this.descuentoPrimerViaje = 0,
    this.descuentoBonoCliente = 0,
    this.recargoReintento = 0,
    this.recargoTransferencia = 0,
    this.montoCobrado = 0,
    this.campanaPromocional = false,
    this.saldoPromocionalUsado = 0,
    this.saldoRealUsado = 0,
    this.pagoBilleteraTotal = 0,
    this.montoExcedente = 0,
    this.metodoPagoExcedente,
    this.efectivoCliente = 0,
    this.bonoChoferCampana = 0,
    this.montoBilleteraChofer = 0,
    this.abonoBilletera = 0,
  });

  factory CompletedTrip.fromJson(Map<String, dynamic> j) => CompletedTrip(
        tripId: (j['trip_id'] ?? '').toString(),
        distanceKm: (j['distance_km'] ?? 0).toDouble(),
        durationSecs: (j['duration_secs'] ?? 0).toInt(),
        baseFare: (j['base_fare'] ?? 0).toDouble(),
        distanceFare: (j['distance_fare'] ?? 0).toDouble(),
        timeFare: (j['time_fare'] ?? 0).toDouble(),
        tip: (j['tip'] ?? 0).toDouble(),
        totalFare: (j['total_fare'] ?? 0).toDouble(),
        commission: (j['commission'] ?? 0).toDouble(),
        commissionRate: (j['commission_rate'] ?? 0.15).toDouble(),
        commissionLabel: (j['commission_label'] ?? '15%').toString(),
        commissionDiscount: (j['commission_discount'] ?? false) == true,
        currency: (j['currency'] ?? 'CUP').toString(),
        appliedRule: j['applied_rule']?.toString(),
        paymentMethod: _normalizarMetodoPago(
            j['metodo_pago'] ?? j['payment_method']),
        coeficienteAplicado: (j['coeficiente_aplicado'])?.toDouble(),
        distanceFareSinCoeficiente:
            (j['distance_fare_sin_coeficiente'])?.toDouble(),
        esperaSegs: (j['espera_segundos'] ?? j['espera_secs'])?.toInt(),
        excedenteEsperaSegs:
            (j['excedente_espera_segundos'] ?? j['excedente_espera_secs'])?.toInt(),
        descuentoCliente: (j['descuento_cliente'] ?? 0).toDouble(),
        descuentoReferido: (j['descuento_referido'] ?? 0).toDouble(),
        descuentoPrimerViaje: (j['descuento_primer_viaje'] ?? 0).toDouble(),
        descuentoBonoCliente:
            (j['descuento_bono_cliente'] ?? 0).toDouble(),
        recargoReintento: (j['recargo_reintento'] ?? 0).toDouble(),
        recargoTransferencia: (j['recargo_transferencia'] ?? 0).toDouble(),
        montoCobrado: (j['monto_cobrado'] ?? j['total_fare'] ?? 0).toDouble(),
        campanaPromocional: (j['campana_promocional'] ?? false) == true,
        saldoPromocionalUsado:
            (j['saldo_promocional_usado'] ?? 0).toDouble(),
        saldoRealUsado: (j['saldo_real_usado'] ?? 0).toDouble(),
        pagoBilleteraTotal: (j['pago_billetera_total'] ?? 0).toDouble(),
        montoExcedente: (j['monto_excedente'] ?? j['monto_restante'] ?? 0).toDouble(),
        metodoPagoExcedente: j['metodo_pago_excedente']?.toString(),
        efectivoCliente: (j['efectivo_cliente'] ?? 0).toDouble(),
        bonoChoferCampana: (j['bono_chofer_campana'] ?? 0).toDouble(),
        montoBilleteraChofer: (j['monto_billetera_chofer'] ?? j['abono_billetera'] ?? 0).toDouble(),
        abonoBilletera: (j['abono_billetera'] ?? j['monto_billetera_chofer'] ?? 0).toDouble(),
      );
}

/// Punto de la ruta trazada por Traccar: /trips/{id}/route.
class RoutePoint {
  final double lat;
  final double lng;
  final String? time;

  RoutePoint({required this.lat, required this.lng, this.time});

  factory RoutePoint.fromJson(Map<String, dynamic> j) => RoutePoint(
        lat: (j['lat'] ?? 0).toDouble(),
        lng: (j['lng'] ?? 0).toDouble(),
        time: j['time']?.toString(),
      );

  LatLng get point => LatLng(lat, lng);
}

/// Ganancias de un dia concreto (hora oficial de Cuba).
class DriverEarningsDay {
  /// Fecha `yyyy-mm-dd` tal como la devuelve el backend.
  final String date;
  final int trips;
  final double earnings;

  const DriverEarningsDay({
    required this.date,
    required this.trips,
    required this.earnings,
  });

  factory DriverEarningsDay.fromJson(Map<String, dynamic> j) =>
      DriverEarningsDay(
        date: (j['date'] ?? '').toString(),
        trips: (j['trips'] ?? 0).toInt(),
        earnings: (j['earnings'] ?? 0).toDouble(),
      );
}

/// Ganancias del conductor: /drivers/{id}/earnings.
class DriverEarnings {
  final int totalTrips;
  final double totalEarnings;
  final double avgFare;
  final double totalDistanceKm;
  final double totalDurationSecs;

  /// Desglose por dia (solo cuando se pide con `days`).
  final List<DriverEarningsDay> byDay;

  DriverEarnings({
    required this.totalTrips,
    required this.totalEarnings,
    required this.avgFare,
    required this.totalDistanceKm,
    required this.totalDurationSecs,
    this.byDay = const [],
  });

  factory DriverEarnings.fromJson(Map<String, dynamic> j) => DriverEarnings(
        totalTrips: (j['total_trips'] ?? 0).toInt(),
        totalEarnings: (j['total_earnings'] ?? 0).toDouble(),
        avgFare: (j['avg_fare'] ?? 0).toDouble(),
        totalDistanceKm: (j['total_distance_km'] ?? 0).toDouble(),
        totalDurationSecs: (j['total_duration_secs'] ?? 0).toDouble(),
        byDay: (j['by_day'] as List?)
                ?.whereType<Map<String, dynamic>>()
                .map(DriverEarningsDay.fromJson)
                .toList() ??
            const [],
      );
}
