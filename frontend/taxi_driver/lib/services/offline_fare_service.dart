import 'dart:math' as math;

/// Calculo local del recibo definitivo para cerrar un viaje sin conexion.
///
/// Usa el `fare_contract` congelado que el backend entrega en `GET /trips/{id}`
/// al iniciar el viaje. El backend aplica exactamente las mismas reglas al
/// sincronizar, por lo que el precio que ve el chofer es el que se cobra.
class OfflineFareService {
  OfflineFareService._();

  static double _num(dynamic v, [double def = 0]) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? def;
    return def;
  }

  static bool _bool(dynamic v, [bool def = false]) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final s = v.trim().toLowerCase();
      if (s == 'true' || s == '1') return true;
      if (s == 'false' || s == '0') return false;
    }
    return def;
  }

  static double _money(double v) =>
      ((v * 100.0) + (v >= 0 ? 0.5 : -0.5)).floor() / 100.0;

  static DateTime? _utc(String? s) {
    if (s == null || s.trim().isEmpty) return null;
    final t = DateTime.tryParse(s.trim().replaceFirst('Z', '+00:00'));
    if (t == null) return null;
    if (t.isUtc) return t;
    if (s.contains('Z') || s.contains('+')) return t.toUtc();
    return DateTime.utc(t.year, t.month, t.day, t.hour, t.minute,
        t.second, t.millisecond, t.microsecond);
  }

  static Map<String, dynamic>? calcular({
    required Map<String, dynamic>? contrato,
    required Map<String, dynamic> viaje,
    required double traveledKm,
    required DateTime completedAtUtc,
    double tip = 0,
  }) {
    if (contrato == null) return null;
    final promo = Map<String, dynamic>.from(
        (contrato['promo'] as Map?) ?? const {});
    final cliente = Map<String, dynamic>.from(
        (contrato['cliente'] as Map?) ?? const {});

    final started = _utc(viaje['started_at']?.toString()) ??
        _utc(viaje['requested_at']?.toString());
    final llegada = _utc(viaje['hora_llegada']?.toString());
    var ahora = completedAtUtc.toUtc();
    if (started != null && ahora.isBefore(started)) ahora = started;
    final durationSecs =
        started == null ? 0 : math.max(0, ahora.difference(started).inSeconds);
    final esperaSecs = (started != null && llegada != null)
        ? math.max(0, started.difference(llegada).inSeconds)
        : 0;
    final cortesiaMin = _num(contrato['cortesia_min'], 4.0);
    final excedenteSecs =
        math.max(0, esperaSecs - (cortesiaMin * 60).round());
    final duracionFacturable = durationSecs + excedenteSecs;
    final durationMin = duracionFacturable / 60.0;

    final km = traveledKm > 0 ? traveledKm : 0.0;
    bool zona = _bool(contrato['zona_especial_aplicada']);
    double coef;
    final cortoKm = _num(contrato['coef_corto_km'], 3.0);
    final medioKm = _num(contrato['coef_medio_km'], 10.0);
    if (zona) {
      coef = 1.0;
    } else if (km <= cortoKm) {
      coef = _num(contrato['coef_corto_valor'], 0.5);
    } else if (km <= medioKm) {
      coef = _num(contrato['coef_medio_valor'], 0.6);
    } else {
      coef = _num(contrato['coef_largo_valor'], 1.0);
    }
    final baseFare = _num(contrato['base_fare']);
    final pricePerKm = _num(contrato['price_per_km']);
    final pricePerMinute = _num(contrato['price_per_minute']);
    final distanceFare = km * pricePerKm * coef;
    final distanceFareSinCoef = km * pricePerKm;
    final timeFare = durationMin * pricePerMinute;
    final precioBaseViaje = baseFare + distanceFare + timeFare;

    final recargoReintento = _bool(contrato['is_retry'])
        ? _money(precioBaseViaje *
            _num(contrato['recargo_reintento_rate'], 0.10))
        : 0.0;
    final precioBruto =
        _money(precioBaseViaje + recargoReintento + tip);
    final baseDescuento = _money(precioBaseViaje + recargoReintento);

    final clienteViajes = (cliente['viajes_completados'] as num?)?.toInt() ??
        int.tryParse('${cliente['viajes_completados'] ?? 0}') ??
        0;
    final esPrimerViaje = cliente.isNotEmpty && clienteViajes == 0;
    final referidosActivos = _bool(promo['referidos_activos'], true);
    final descuentosDisponibles =
        (cliente['descuentos_disponibles'] as num?)?.toInt() ??
            int.tryParse('${cliente['descuentos_disponibles'] ?? 0}') ??
            0;
    final bonoPct = _num(cliente['bono_descuento_porcentaje']);
    final bonoExp = _utc(cliente['bono_descuento_expira']?.toString());
    final bonoVigente = bonoPct > 0 &&
        bonoExp != null &&
        bonoExp.isAfter(ahora);
    final comision = _num(promo['comision_porcentaje'], 0.15);

    double descPrimer = 0, descBono = 0, descRef = 0, descPromo = 0;
    String tipo = 'ninguno';
    double porcentaje = 0;
    if (esPrimerViaje) {
      descPrimer = _money(baseDescuento * 0.10);
      tipo = 'primer_viaje';
      porcentaje = 0.10;
    } else if (bonoVigente) {
      descBono = _money(baseDescuento * bonoPct);
      tipo = 'bono_cliente';
      porcentaje = bonoPct;
    } else if (referidosActivos && descuentosDisponibles > 0) {
      descRef = _money(baseDescuento * 0.10);
      tipo = 'referido';
      porcentaje = 0.10;
    } else if (_bool(promo['descuento_aplicando']) &&
        _num(promo['descuento_cliente_porcentaje']) > 0) {
      final pct = _num(promo['descuento_cliente_porcentaje']);
      final tope = _money(baseDescuento * comision);
      final d = _money(baseDescuento * pct);
      descPromo = d > tope ? tope : d;
      tipo = 'promocion';
      porcentaje = pct;
    }
    final descuentoTotal =
        _money(descPrimer + descBono + descRef + descPromo);
    final precioNeto = precioBruto - descuentoTotal;

    final metodo = (contrato['payment_method'] ?? 'Efectivo').toString();
    final recargoTransferencia = metodo == 'Transferencia'
        ? _money(precioNeto *
            _num(promo['recargo_transferencia'], 0.10))
        : 0.0;
    final totalFare = _money(precioNeto + recargoTransferencia);

    // Saldo promocional del cliente congelado al inicio del viaje.
    double promoDisp = _num(cliente['saldo_promocional']);
    final promoExp = _utc(cliente['fecha_expiracion_promocional']?.toString());
    if (_bool(cliente['campana_suspendida']) ||
        (promoExp != null && !promoExp.isAfter(ahora))) {
      promoDisp = 0;
    }
    double factorTope = 1.0;
    if (km <= cortoKm) {
      factorTope = _num(promo['promo_tope_corto'], 0.5);
    } else if (km <= medioKm) {
      factorTope = _num(promo['promo_tope_medio'], 0.8);
    } else {
      factorTope = _num(promo['promo_tope_largo'], 1.0);
    }
    factorTope = factorTope.clamp(0.0, 1.0).toDouble();
    final promoUsado = _money(
        math.min(_money(promoDisp), _money(totalFare * factorTope)));
    final resto = _money(totalFare - promoUsado);
    final fondo = _money(math.max(0.0, _num(cliente['Fondo'])));
    double realUsado = 0;
    double excedente;
    String? metodoExcedente;
    if (metodo == 'Billetera') {
      realUsado = _money(math.min(resto, fondo));
      excedente = _money(resto - realUsado);
      metodoExcedente = excedente > 0 ? 'Efectivo' : null;
    } else {
      excedente = resto;
      metodoExcedente = excedente > 0 ? metodo : null;
    }
    final pagoBilleteraTotal = _money(promoUsado + realUsado);
    final bonoCampana = promoUsado > 0
        ? _num(cliente['monto_bono_chofer_campana'])
        : 0.0;
    final montoBilleteraChofer =
        _money(pagoBilleteraTotal + bonoCampana);

    final tasa = metodo == 'Billetera'
        ? _num(promo['comision_billetera'], 0.0)
        : comision;
    final comisionNominal = _money(precioBruto * tasa);
    double comisionCobrada = comisionNominal > descuentoTotal
        ? _money(comisionNominal - descuentoTotal)
        : _money(totalFare * tasa);
    comisionCobrada = math.max(0.0, math.min(comisionCobrada, totalFare));
    final efectivoCliente =
        metodoExcedente == 'Efectivo' ? excedente : 0.0;
    final netoChofer =
        _money(excedente + montoBilleteraChofer - comisionCobrada);

    return {
      'trip_id': viaje['trip_id'],
      'distance_km': _money(km),
      'distance_source': 'recorrida_app',
      'duration_secs': duracionFacturable,
      'duration_secs_viaje': durationSecs,
      'espera_secs': esperaSecs,
      'excedente_espera_secs': excedenteSecs,
      'espera_segundos': esperaSecs,
      'excedente_espera_segundos': excedenteSecs,
      'espera_cortesia_minutos': cortesiaMin,
      'tiempo_espera_cortesia_minutos': cortesiaMin,
      'base_fare': _money(baseFare),
      'tarifa_base': _money(baseFare),
      'distance_fare': _money(distanceFare),
      'costo_distancia': _money(distanceFare),
      'distance_fare_sin_coeficiente': _money(distanceFareSinCoef),
      'coeficiente_aplicado': coef,
      'coeficiente_distancia': coef,
      'time_fare': _money(timeFare),
      'costo_tiempo': _money(timeFare),
      'precio_km_aplicable': pricePerKm,
      'precio_por_minuto': pricePerMinute,
      'tip': _money(tip),
      'precio_bruto': precioBruto,
      'precio_original': precioBruto,
      'precio_final': totalFare,
      'total_fare': totalFare,
      'descuento_cliente': _money(descPromo),
      'descuento_bono_cliente': _money(descBono),
      'descuento_bono_cliente_aplicado': descBono > 0,
      'descuento_referido': _money(descRef),
      'descuento_primer_viaje': _money(descPrimer),
      'descuento_aplicado': descuentoTotal > 0,
      'descuento_total': descuentoTotal,
      'descuento_porcentaje': porcentaje,
      'tipo_descuento': tipo,
      'recargo_reintento': recargoReintento,
      'recargo_transferencia': recargoTransferencia,
      'payment_method': metodo,
      'metodo_pago': metodo,
      'currency': 'CUP',
      'commission': comisionCobrada,
      'commission_nominal': comisionNominal,
      'comision_cobrada': comisionCobrada,
      'commission_rate': tasa,
      'commission_label':
          '${(tasa * 100).toStringAsFixed(0)}%',
      'commission_discount': false,
      'monto_cobrado': _money(excedente),
      'monto_excedente': _money(excedente),
      'monto_restante': _money(excedente),
      'metodo_pago_excedente': metodoExcedente,
      'efectivo_cliente': _money(efectivoCliente),
      'saldo_promocional_usado': _money(promoUsado),
      'saldo_real_usado': _money(realUsado),
      'pago_billetera_total': pagoBilleteraTotal,
      'campana_promocional': promoUsado > 0,
      'bono_chofer_campana': _money(bonoCampana),
      'monto_billetera_chofer': montoBilleteraChofer,
      'abono_billetera': montoBilleteraChofer,
      'neto_chofer': netoChofer,
      'vehicle_type':
          (contrato['vehicle_type'] ?? viaje['vehicle_type'] ?? 'basico')
              .toString(),
      'completed_at': ahora.toIso8601String(),
      'offline_pending': true,
    };
  }
}
