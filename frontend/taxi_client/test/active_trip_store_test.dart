import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taxi_client/services/active_trip_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('guarda, lee, marca cierre local y limpia el viaje activo', () async {
    await ActiveTripStore.guardar({
      'trip_id': 't-1',
      'status': 'in_progress',
      'precio_estimado': 750.0,
    });
    final leido = await ActiveTripStore.leer();
    expect(leido?['trip_id'], 't-1');
    expect(leido?['status'], 'in_progress');
    expect(ActiveTripStore.esVivo('in_progress'), isTrue);
    expect(ActiveTripStore.esVivo('completed'), isFalse);

    await ActiveTripStore.marcarCerradoLocal();
    final cerrado = await ActiveTripStore.leer();
    expect(cerrado?['cliente_cerro_local'], isTrue);
    expect(cerrado?['trip_id'], 't-1');

    await ActiveTripStore.limpiar();
    expect(await ActiveTripStore.leer(), isNull);
  });

  test('lectura tolera cache corrupta', () async {
    SharedPreferences.setMockInitialValues({
      'cliente_viaje_activo_json': '{no-json',
    });
    expect(await ActiveTripStore.leer(), isNull);
  });
}
