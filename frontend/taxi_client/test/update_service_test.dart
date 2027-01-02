import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taxi_client/services/update_service.dart';

/// El aviso de actualizacion del pasajero usa el mismo esquema del chofer:
/// maximo una vez al dia, 5 dias de gracia y luego obligatorio. Nunca
/// interrumpe un viaje activo.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final update = UpdateService.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
    update.reloj = () => DateTime(2027, 1, 1, 9);
    update
      ..viajeActivo = false
      ..depurarApkPendiente(null)
      ..depurarReiniciarDialogo();
  });

  tearDown(() {
    update.reloj = DateTime.now;
    update
      ..viajeActivo = false
      ..depurarApkPendiente(null)
      ..depurarReiniciarDialogo();
  });

  Future<void> disparar(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => update.mostrarSiHaceFalta(context),
              child: const Text('revisar'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('revisar'));
    await tester.pumpAndSettle();
  }

  void conPendiente({String version = '1.0.65'}) {
    update
      ..depurarApkPendiente(
        'https://example.com/static/app_latest.apk',
        version: version,
      )
      ..viajeActivo = false;
  }

  testWidgets('con viaje activo no muestra el dialogo', (tester) async {
    conPendiente();
    update.viajeActivo = true;

    await disparar(tester);

    expect(find.text('Actualización disponible'), findsNothing);
    expect(find.text('Actualización requerida'), findsNothing);
    // Sigue pendiente para cuando termine el viaje.
    expect(update.hayActualizacionPendiente, isTrue);
  });

  testWidgets('el primer dia se puede aplazar y muestra el contador',
      (tester) async {
    conPendiente();

    await disparar(tester);

    expect(find.text('Actualización disponible'), findsOneWidget);
    expect(find.text('Actualizar ahora'), findsOneWidget);
    expect(find.text('Actualizar más tarde'), findsOneWidget);
    expect(find.textContaining('Te quedan 5 días'), findsOneWidget);

    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();
    expect(find.text('Actualización disponible'), findsNothing);
    expect(update.hayActualizacionPendiente, isTrue);
  });

  testWidgets('no vuelve a salir el mismo dia', (tester) async {
    conPendiente();

    await disparar(tester);
    expect(find.text('Actualización disponible'), findsOneWidget);
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();

    await disparar(tester);
    expect(find.text('Actualización disponible'), findsNothing);
  });

  testWidgets('al sexto dia el aviso es obligatorio', (tester) async {
    conPendiente();

    await disparar(tester);
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();

    update.reloj = () => DateTime(2027, 1, 6, 9);
    await disparar(tester);

    expect(find.text('Actualización requerida'), findsOneWidget);
    expect(find.text('Actualizar más tarde'), findsNothing);
    expect(find.text('Actualizar ahora'), findsOneWidget);

    // El boton atras ya no lo puede cerrar.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Actualización requerida'), findsOneWidget);
  });

  testWidgets('una version nueva reinicia el contador', (tester) async {
    conPendiente();

    await disparar(tester);
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();

    update.reloj = () => DateTime(2027, 1, 6, 9);
    conPendiente(version: '1.0.66');
    await disparar(tester);

    expect(find.text('Actualización disponible'), findsOneWidget);
    expect(find.textContaining('Te quedan 5 días'), findsOneWidget);
  });

  testWidgets('cuando el backend deja de pedirla el cartel se cierra solo',
      (tester) async {
    conPendiente();

    await disparar(tester);
    expect(find.text('Actualización disponible'), findsOneWidget);

    update.depurarSinActualizacion();
    await tester.pumpAndSettle();

    expect(find.text('Actualización disponible'), findsNothing);
    expect(update.hayActualizacionPendiente, isFalse);
  });
}
