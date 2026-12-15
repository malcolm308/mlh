import 'dart:async';

import 'package:sensors_plus/sensors_plus.dart';

import 'heading_provider.dart';
import 'traza_fichero.dart';

/// Puente entre `sensors_plus` y [HeadingProvider].
///
/// El giroscopio de Android mide velocidad angular en coordenadas del
/// dispositivo, pero lo que interesa es el giro alrededor de la vertical del
/// mundo (el eje por el que gira un coche). Para no obligar a que el telefono
/// vaya plano ni en una orientacion concreta, se proyecta el vector del
/// giroscopio sobre la gravedad medida por el acelerometro: asi funciona con el
/// movil vertical, inclinado o tumbado.
///
/// El acelerometro incluye la gravedad y ademas la aceleracion del coche; se
/// suaviza con paso bajo para quedarse solo con la direccion "arriba".
class GiroscopioDispositivo {
  GiroscopioDispositivo._();

  static Stream<MuestraGiro>? _cache;

  /// Cuanto pesa cada muestra nueva en la gravedad suavizada (a 50 Hz).
  static const double _alfaGravedad = 0.05;

  /// Stream unico de variacion de rumbo, compartido por toda la app.
  static Stream<MuestraGiro> get muestras => _cache ??= _crear();

  static Stream<MuestraGiro> _crear() {
    final control = StreamController<MuestraGiro>.broadcast();
    StreamSubscription<AccelerometerEvent>? subAcelerometro;
    StreamSubscription<GyroscopeEvent>? subGiroscopio;

    // Direccion "arriba" en coordenadas del dispositivo, suavizada.
    var ax = 0.0;
    var ay = 0.0;
    var az = 1.0;
    var gravedadLista = false;

    // Ultimo log de la proyeccion, para escribir ~1 linea por segundo y no
    // inundar la traza a 50 Hz.
    int? ultimoLogProyeccionMs;

    void parar() {
      subAcelerometro?.cancel();
      subGiroscopio?.cancel();
      subAcelerometro = null;
      subGiroscopio = null;
      gravedadLista = false;
    }

    control.onListen = () {
      if (subAcelerometro != null) return;

      subAcelerometro = accelerometerEventStream(
        samplingPeriod: SensorInterval.gameInterval,
      ).listen(
        (e) {
          ax = ax * (1 - _alfaGravedad) + e.x * _alfaGravedad;
          ay = ay * (1 - _alfaGravedad) + e.y * _alfaGravedad;
          az = az * (1 - _alfaGravedad) + e.z * _alfaGravedad;
          gravedadLista = true;
        },
        onError: (_) {},
        cancelOnError: false,
      );

      subGiroscopio = gyroscopeEventStream(
        samplingPeriod: SensorInterval.gameInterval,
      ).listen(
        (e) {
          if (!gravedadLista) return;
          final grados = HeadingProvider.yawRateVertical(
            gx: e.x,
            gy: e.y,
            gz: e.z,
            ax: ax,
            ay: ay,
            az: az,
          );

          // Traza de la proyeccion sobre gravedad (~1 Hz). Es la prueba de que
          // el giroscopio se esta descomponiendo en el eje vertical del mundo y
          // no girando en coordenadas del telefono: se ven el giro crudo, el
          // vector "arriba" suavizado y el yaw resultante.
          final ahoraMs = e.timestamp.millisecondsSinceEpoch;
          final ultimo = ultimoLogProyeccionMs;
          if (ultimo == null || ahoraMs - ultimo >= 1000) {
            ultimoLogProyeccionMs = ahoraMs;
            TrazaFichero.instancia.escribir(
              '[NAV] giro '
              'gyro=(${e.x.toStringAsFixed(3)},'
              '${e.y.toStringAsFixed(3)},'
              '${e.z.toStringAsFixed(3)}) '
              'up=(${ax.toStringAsFixed(3)},'
              '${ay.toStringAsFixed(3)},'
              '${az.toStringAsFixed(3)}) '
              'yaw=${grados.toStringAsFixed(2)}',
            );
          }

          // `e.timestamp` es el instante en que el sensor MIDIO la muestra, no
          // el de la llamada. sensors_plus lo entrega en microsegundos de reloj
          // de pared, asi que la integracion usa el dt real del sensor y no el
          // retraso variable del canal de eventos.
          control.add(MuestraGiro(grados, e.timestamp.millisecondsSinceEpoch));
        },
        onError: (_) {},
        cancelOnError: false,
      );
    };

    control.onCancel = parar;

    return control.stream;
  }
}
