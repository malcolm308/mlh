import 'package:latlong2/latlong.dart';

/// Texto opcional de un JSON. Devuelve `null` si falta, no es un String o
/// viene vacio. Nunca lanza: escribir `j['x'] as String` sobre un `null`
/// rompe el login completo con "type 'Null' is not a subtype of type
/// 'String' in type cast".
String? _textoOpcional(dynamic valor) {
  if (valor is! String) return null;
  final texto = valor.trim();
  return texto.isEmpty ? null : texto;
}

/// Numero opcional de un JSON. Acepta `num` y tambien cadenas numericas
/// (algunos documentos viejos guardan el saldo como texto). Cualquier otra
/// cosa (null, "", fecha, objeto) cae al valor por defecto.
double _numeroOpcional(dynamic valor, {double porDefecto = 0}) {
  if (valor is num) return valor.toDouble();
  if (valor is String) {
    final texto = valor.trim();
    if (texto.isEmpty) return porDefecto;
    return double.tryParse(texto) ?? porDefecto;
  }
  return porDefecto;
}

/// Fecha ISO opcional de un JSON. `null`/vacio/objetos no textuales se
/// devuelven como `null`; el dialogo de la promo exige fecha no nula.
String? _fechaOpcional(dynamic valor) {
  if (valor is DateTime) return valor.toIso8601String();
  if (valor is! String) return null;
  final texto = valor.trim();
  return texto.isEmpty ? null : texto;
}

/// Perfil del cliente que entra en la app de pasajeros.
class ClientProfile {
  final String id;
  final String fullName;
  final String email;
  final String? telefono;

  /// Saldo de la billetera del pasajero (`Fondo` en Mongo). Se usa para pagar
  /// viajes con Billetera y para transferir a otro pasajero.
  final double fondo;

  /// Campana "Sabado de RapiTaxi": saldo promocional vigente (bolsa virtual).
  final double saldoPromocional;

  /// Fecha de vencimiento del saldo promocional (ISO UTC), si la campana esta
  /// vigente. `null` si no hay campana.
  final String? fechaExpiracionPromocional;

  /// True si la campana promocional sigue vigente para este cliente.
  final bool campanaPromocionalActiva;

  /// Bono que la campana paga al chofer por viaje, si sigue vigente.
  final double montoBonoChoferCampana;

  /// Titulo/mensaje de la campana, editable desde el panel web. `null` si no
  /// hay campana vigente o si el backend es anterior a este campo.
  final String? tituloPromo;

  /// Codigo con el que este pasajero invita a otros. El backend lo devuelve en
  /// el perfil y crea uno si la cuenta es anterior al sistema de referidos.
  final String? codigoReferido;

  /// `true` si el telefono se confirmo por el bot de Telegram. Las cuentas
  /// anteriores no tienen el campo: se tratan como no verificadas.
  final bool telefonoVerificado;

  const ClientProfile({
    required this.id,
    required this.fullName,
    required this.email,
    this.telefono,
    this.fondo = 0,
    this.saldoPromocional = 0,
    this.fechaExpiracionPromocional,
    this.campanaPromocionalActiva = false,
    this.montoBonoChoferCampana = 0,
    this.tituloPromo,
    this.codigoReferido,
    this.telefonoVerificado = false,
  });

  factory ClientProfile.fromJson(Map<String, dynamic> j) => ClientProfile(
        id: j['_id']?.toString() ?? '',
        fullName: '${j['Nombre'] ?? ''} ${j['Apellidos'] ?? ''}'.trim(),
        email: j['email']?.toString() ?? '',
        telefono: j['numero_de_telefono']?.toString(),
        fondo: _numeroOpcional(j['fondo'] ?? j['Fondo']),
        saldoPromocional: _numeroOpcional(j['saldo_promocional']),
        fechaExpiracionPromocional:
            _fechaOpcional(j['fecha_expiracion_promocional']),
        campanaPromocionalActiva:
            j['campana_promocional_activa'] == true,
        montoBonoChoferCampana:
            _numeroOpcional(j['monto_bono_chofer_campana']),
        tituloPromo: _textoOpcional(j['titulo_promo']),
        codigoReferido: _textoOpcional(j['codigo_referido']),
        telefonoVerificado: j['telefono_verificado'] == true,
      );
}

/// Viaje visto desde la app del cliente.
class ClientTrip {
  final String tripId;
  final String status;
  final String vehicleType;
  final String currency;
  final String? requestedAt;
  final String? requestAddress;
  final String? dropoffAddress;
  final LatLng? requestLocation;
  final LatLng? pickupLocation;
  final LatLng? dropoffLocation;
  final double? distanciaKm;
  final double? precioEstimado;
  final double? baseFare;
  final double? distanceFare;
  final double? timeFare;
  final double? totalFare;
  final double? commission;
  final double? tip;
  final double? descuentoCliente;
  final double? descuentoReferido;

  /// Descuento automatico del 10 % del primer viaje (cliente nuevo). El
  /// backend lo separa del de promocion/referido para mostrarlo en el recibo.
  final double? descuentoPrimerViaje;

  /// Descuento de la bonificacion al cliente por viajes completados.
  final double? descuentoBonoCliente;
  final double? recargoReintento;
  final double? recargoTransferencia;
  final double? montoCobrado;
  final bool campanaPromocional;
  final double? saldoPromocionalUsado;
  final double? efectivoCliente;
  final double? bonoChoferCampana;
  final String? paymentMethod;
  final String? driverId;

  /// Nombre legible del chofer (Mongo), para el recibo y el panel.
  final String? driverName;

  /// Telefono del chofer: botones Llamar / WhatsApp del pasajero.
  final String? driverPhone;

  /// URL (relativa) de la foto de perfil del chofer. El backend solo la manda
  /// cuando la foto de rostro del registro existe de verdad.
  final String? driverProfilePictureUrl;

  /// Marca + modelo del vehiculo del chofer, para la tarjeta del pasajero.
  final String? driverVehicleModel;

  /// Matricula del vehiculo del chofer.
  final String? driverVehiclePlate;

  /// `requested_at` ya formateado en hora de Cuba por el backend, listo para
  /// pintar (el reloj del telefono no interviene).
  final String? requestedAtLocal;

  /// Segundos que le quedan a la búsqueda de chófer, calculados por el
  /// servidor. Solo viene mientras el viaje sigue en `requested`; el contador
  /// del panel inferior se sincroniza con este valor en cada sondeo.
  final int? busquedaExpiraEnSecs;

  /// Rumbo del vehiculo (0 = norte, sentido horario) tal como lo reporto el
  /// chofer con su GPS. `null` = sin dato (chofer parado o sin viaje).
  final double? driverBearing;

  /// Ultima posicion conocida del chofer, cacheada por el backend. Es el
  /// respaldo del WebSocket para que la camara 3D no se congele si el push
  /// falla (el sondeo de 3 s sigue actualizando).
  final double? driverLat;
  final double? driverLng;
  final double? driverSpeed;

  /// Motivo y quien cancelo: `driver` = chofer cancelo en el paso intermedio.
  final String? cancelledBy;
  final String? cancellationReason;

  const ClientTrip({
    required this.tripId,
    required this.status,
    required this.vehicleType,
    required this.currency,
    this.requestedAt,
    this.requestAddress,
    this.dropoffAddress,
    this.requestLocation,
    this.pickupLocation,
    this.dropoffLocation,
    this.distanciaKm,
    this.precioEstimado,
    this.baseFare,
    this.distanceFare,
    this.timeFare,
    this.totalFare,
    this.commission,
    this.tip,
    this.descuentoCliente,
    this.descuentoReferido,
    this.descuentoPrimerViaje,
    this.descuentoBonoCliente,
    this.recargoReintento,
    this.recargoTransferencia,
    this.montoCobrado,
    this.campanaPromocional = false,
    this.saldoPromocionalUsado,
    this.efectivoCliente,
    this.bonoChoferCampana,
    this.paymentMethod,
    this.driverId,
    this.driverName,
    this.driverPhone,
    this.driverProfilePictureUrl,
    this.driverVehicleModel,
    this.driverVehiclePlate,
    this.requestedAtLocal,
    this.busquedaExpiraEnSecs,
    this.driverBearing,
    this.driverLat,
    this.driverLng,
    this.driverSpeed,
    this.cancelledBy,
    this.cancellationReason,
  });

  factory ClientTrip.fromJson(Map<String, dynamic> j) => ClientTrip(
        tripId: j['trip_id']?.toString() ?? '',
        status: j['status']?.toString() ?? '',
        vehicleType: j['vehicle_type']?.toString() ?? '',
        currency: j['currency']?.toString() ?? 'CUP',
        requestedAt: j['requested_at']?.toString(),
        requestAddress: j['request_address']?.toString(),
        dropoffAddress: j['dropoff_address']?.toString(),
        requestLocation: _parsePoint(j['request_location']),
        pickupLocation: _parsePoint(j['pickup_location']),
        dropoffLocation: _parsePoint(j['dropoff_location']),
        distanciaKm: (j['distance_km'] as num?)?.toDouble(),
        precioEstimado: (j['precio_estimado'] as num?)?.toDouble(),
        baseFare: (j['base_fare'] as num?)?.toDouble(),
        distanceFare: (j['distance_fare'] as num?)?.toDouble(),
        timeFare: (j['time_fare'] as num?)?.toDouble(),
        totalFare: (j['total_fare'] as num?)?.toDouble(),
        commission: (j['commission'] as num?)?.toDouble(),
        tip: (j['tip'] as num?)?.toDouble(),
        descuentoCliente: (j['descuento_cliente'] as num?)?.toDouble(),
        descuentoReferido: (j['descuento_referido'] as num?)?.toDouble(),
        descuentoPrimerViaje:
            (j['descuento_primer_viaje'] as num?)?.toDouble(),
        descuentoBonoCliente:
            (j['descuento_bono_cliente'] as num?)?.toDouble(),
        recargoReintento: (j['recargo_reintento'] as num?)?.toDouble(),
        recargoTransferencia: (j['recargo_transferencia'] as num?)?.toDouble(),
        montoCobrado: (j['monto_cobrado'] as num?)?.toDouble(),
        campanaPromocional: j['campana_promocional'] == true,
        saldoPromocionalUsado:
            (j['saldo_promocional_usado'] as num?)?.toDouble(),
        efectivoCliente: (j['efectivo_cliente'] as num?)?.toDouble(),
        bonoChoferCampana:
            (j['bono_chofer_campana'] as num?)?.toDouble(),
        paymentMethod: (j['payment_method'] ?? j['metodo_pago'])?.toString(),
        driverId: j['driver_id']?.toString(),
        driverName: j['driver_name']?.toString(),
        driverPhone: j['driver_phone']?.toString(),
        driverProfilePictureUrl: j['driver_profile_picture_url']?.toString(),
        driverVehicleModel: j['driver_vehicle_model']?.toString(),
        driverVehiclePlate: j['driver_vehicle_plate']?.toString(),
        requestedAtLocal: j['requested_at_local']?.toString(),
        busquedaExpiraEnSecs: (j['busqueda_expira_en_secs'] as num?)?.toInt(),
        driverBearing: (j['driver_bearing'] as num?)?.toDouble(),
        driverLat: (j['driver_lat'] as num?)?.toDouble(),
        driverLng: (j['driver_lng'] as num?)?.toDouble(),
        driverSpeed: (j['driver_speed'] as num?)?.toDouble(),
        cancelledBy: j['cancelled_by']?.toString(),
        cancellationReason: j['cancellation_reason']?.toString(),
      );

  /// El backend entrega las coordenadas como "POINT(lng lat)".
  static LatLng? _parsePoint(dynamic raw) {
    if (raw == null) return null;
    final s = raw.toString();
    final m = RegExp(r'POINT\(\s*([-.0-9]+)\s+([-.0-9]+)\s*\)').firstMatch(s);
    if (m != null) {
      return LatLng(double.parse(m.group(2)!), double.parse(m.group(1)!));
    }
    final parts = s.split(',');
    if (parts.length == 2) {
      final lat = double.tryParse(parts[0].trim());
      final lng = double.tryParse(parts[1].trim());
      if (lat != null && lng != null) return LatLng(lat, lng);
    }
    return null;
  }
}

/// Punto de una ruta devuelta por el backend (OSRM).
class RoutePoint {
  final double lat;
  final double lng;
  final String? time;

  const RoutePoint({required this.lat, required this.lng, this.time});

  factory RoutePoint.fromJson(Map<String, dynamic> j) => RoutePoint(
        lat: (j['lat'] as num?)?.toDouble() ?? 0,
        lng: (j['lng'] as num?)?.toDouble() ?? 0,
        time: j['time']?.toString(),
      );

  LatLng get point => LatLng(lat, lng);
}