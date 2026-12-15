import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taxi_driver/services/update_service.dart';

/// El aviso de actualizacion por APK NUNCA puede interrumpir un viaje, sale
/// como maximo una vez al dia y da 5 dias de gracia antes de volverse
/// obligatorio. Tampoco puede quedarse pegado cuando el backend ya no lo exige.
void main() {
  final update = UpdateService.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    update.reloj = () => DateTime(2026, 12, 14, 9);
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

  /// Monta una pantalla con un boton que dispara el aviso y lo pulsa.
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

  void conApkPendiente({String version = '1.0.53'}) {
    update
      ..depurarApkPendiente(
        'https://example.com/static/RapiTaxi_Chofer.apk',
        version: version,
      )
      ..viajeActivo = false;
  }

  testWidgets('con viaje activo no muestra el dialogo', (tester) async {
    conApkPendiente();
    update.viajeActivo = true;

    await disparar(tester);

    expect(find.text('Actualización disponible'), findsNothing);
    expect(find.text('Actualización requerida'), findsNothing);
    // Sigue pendiente para cuando termine el viaje.
    expect(update.hayActualizacionPendiente, isTrue);
  });

  testWidgets('el primer dia se puede aplazar y muestra el contador',
      (tester) async {
    conApkPendiente();

    await disparar(tester);

    expect(find.text('Actualización disponible'), findsOneWidget);
    expect(find.text('Actualizar ahora'), findsOneWidget);
    expect(find.text('Actualizar más tarde'), findsOneWidget);
    expect(
      find.textContaining('Te quedan 5 días'),
      findsOneWidget,
    );

    // Aplazar cierra el aviso y deja seguir trabajando.
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();
    expect(find.text('Actualización disponible'), findsNothing);
    expect(update.hayActualizacionPendiente, isTrue);
  });

  testWidgets('no vuelve a salir el mismo dia', (tester) async {
    conApkPendiente();

    await disparar(tester);
    expect(find.text('Actualización disponible'), findsOneWidget);
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();

    // Segunda apertura del dia: ya no se molesta al chofer.
    await disparar(tester);
    expect(find.text('Actualización disponible'), findsNothing);
  });

  testWidgets('al sexto dia el aviso es obligatorio', (tester) async {
    conApkPendiente();

    // Dia 0: se aplaza.
    await disparar(tester);
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();

    // Dia 5: vencieron los 5 dias de gracia.
    update.reloj = () => DateTime(2026, 12, 19, 9);
    await disparar(tester);

    expect(find.text('Actualización requerida'), findsOneWidget);
    expect(find.text('Actualizar más tarde'), findsNothing);
    expect(find.text('Actualizar ahora'), findsOneWidget);

    // El boton atras ya no lo puede cerrar.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Actualización requerida'), findsOneWidget);
  });

  testWidgets('una version nueva reinicia el contador de 5 dias',
      (tester) async {
    conApkPendiente();

    await disparar(tester);
    await tester.tap(find.text('Actualizar más tarde'));
    await tester.pumpAndSettle();

    // Pasan 5 dias, pero mientras tanto se publica otra version.
    update.reloj = () => DateTime(2026, 12, 19, 9);
    update.depurarApkPendiente(
      'https://example.com/static/RapiTaxi_Chofer.apk',
      version: '1.0.54',
    );
    await disparar(tester);

    expect(find.text('Actualización disponible'), findsOneWidget);
    expect(find.textContaining('Te quedan 5 días'), findsOneWidget);
  });

  testWidgets('cuando el backend deja de pedirla el cartel se cierra solo',
      (tester) async {
    conApkPendiente();

    await disparar(tester);
    expect(find.text('Actualización disponible'), findsOneWidget);

    // El chofer instalo el APK por su cuenta y el backend ya dice "none".
    update.depurarSinActualizacion();
    await tester.pumpAndSettle();

    expect(find.text('Actualización disponible'), findsNothing);
    expect(update.hayActualizacionPendiente, isFalse);
  });
}
