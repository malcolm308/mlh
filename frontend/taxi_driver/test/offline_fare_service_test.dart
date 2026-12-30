import 'package:flutter_test/flutter_test.dart';
import 'package:taxi_driver/services/offline_fare_service.dart';

Map<String, dynamic> _contrato({
  String metodo = 'Efectivo',
  Map<String, dynamic>? cliente,
  Map<String, dynamic>? promo,
}) {
  return {
    'version': 1,
    'vehicle_type': 'basico',
    'base_fare': 100.0,
    'price_per_km': 50.0,
    'price_per_minute': 5.0,
    'is_retry': false,
    'recargo_reintento_rate': 0.0,
    'payment_method': metodo,
    'cortesia_min': 4.0,
    'coef_corto_km': 3.0,
    'coef_corto_valor': 0.5,
    'coef_medio_km': 10.0,
    'coef_medio_valor': 0.6,
    'coef_largo_valor': 1.0,
    'zona_especial_aplicada': false,
    'zona_especial_precio_km': null,
    'promo': {
      'comision_porcentaje': 0.15,
      'comision_billetera': 0.05,
      'recargo_transferencia': 0.10,
      'descuento_cliente_porcentaje': 0.05,
      'descuento_aplicando': false,
      'referidos_activos': true,
      'promo_tope_corto': 0.5,
      'promo_tope_medio': 0.8,
      'promo_tope_largo': 1.0,
      ...?promo,
    },
    'cliente': cliente ?? {},
  };
}

Map<String, dynamic> _viaje() => {
      'trip_id': 't1',
      'started_at': '2026-12-01T10:00:00',
      'hora_llegada': '2026-12-01T09:58:00',
      'requested_at': '2026-12-01T09:50:00',
    };

void main() {
  final ahora = DateTime.utc(2026, 12, 1, 10, 10);

  test('efectivo sin descuentos: precio y neto del chofer', () {
    final r = OfflineFareService.calcular(
      contrato: _contrato(),
      viaje: _viaje(),
      traveledKm: 4.0,
      completedAtUtc: ahora,
    )!;
    expect(r['distance_fare'], 120.0);
    expect(r['time_fare'], 50.0);
    expect(r['precio_bruto'], 270.0);
    expect(r['total_fare'], 270.0);
    expect(r['metodo_pago_excedente'], 'Efectivo');
    expect(r['monto_excedente'], 270.0);
    expect(r['comision_cobrada'], 40.5);
    expect(r['neto_chofer'], 229.5);
  });

  test('bono cliente 20% con Billetera sin Fondo suficiente: excedente efectivo',
      () {
    final r = OfflineFareService.calcular(
      contrato: _contrato(
        metodo: 'Billetera',
        cliente: {
          'viajes_completados': 5,
          'Fondo': 100.0,
          'bono_descuento_porcentaje': 0.20,
          'bono_descuento_expira': '2026-12-02T10:00:00',
        },
      ),
      viaje: _viaje(),
      traveledKm: 4.0,
      completedAtUtc: ahora,
    )!;
    expect(r['tipo_descuento'], 'bono_cliente');
    expect(r['descuento_bono_cliente'], 54.0);
    expect(r['total_fare'], 216.0);
    expect(r['saldo_real_usado'], 100.0);
    expect(r['monto_excedente'], 116.0);
    expect(r['metodo_pago_excedente'], 'Efectivo');
    expect(r['comision_cobrada'], 10.8);
    expect(r['neto_chofer'], 205.2);
  });

  test('campana con tope por distancia corta y bono al chofer', () {
    final r = OfflineFareService.calcular(
      contrato: _contrato(
        metodo: 'Efectivo',
        cliente: {
          'viajes_completados': 3,
          'Fondo': 0.0,
          'saldo_promocional': 100.0,
          'fecha_expiracion_promocional': '2026-12-02T00:00:00',
          'campana_suspendida': false,
          'monto_bono_chofer_campana': 20.0,
        },
      ),
      viaje: _viaje(),
      traveledKm: 2.0,
      completedAtUtc: ahora,
    )!;
    expect(r['total_fare'], 200.0);
    expect(r['saldo_promocional_usado'], 100.0);
    expect(r['monto_excedente'], 100.0);
    expect(r['monto_billetera_chofer'], 120.0);
    expect(r['comision_cobrada'], 30.0);
    expect(r['neto_chofer'], 190.0);
  });

  test('sin contrato no inventa precio', () {
    final r = OfflineFareService.calcular(
      contrato: null,
      viaje: _viaje(),
      traveledKm: 4.0,
      completedAtUtc: ahora,
    );
    expect(r, isNull);
  });
}
