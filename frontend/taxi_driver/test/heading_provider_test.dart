import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;
import 'package:taxi_driver/services/heading_filter.dart';
import 'package:taxi_driver/services/heading_provider.dart';

/// Pruebas de la cascada de rumbo: ruta -> calle anclada -> IMU -> GPS.
///
/// Todo entra por metodos o streams inyectados, asi que se puede simular un
/// giro de esquina sin GPS ni giroscopio reales.

const _lat = 23.14;
const _lng = -82.36;

/// Grados de latitud que son [metros].
LatLng _norte(double metros) => LatLng(_lat + metros / 111320.0, _lng);

/// Grados de longitud que son [metros] a la latitud de La Habana.
LatLng _este(double metros) => LatLng(
      _lat,
      _lng + metros / (111320.0 * math.cos(_lat * math.pi / 180.0)),
    );

/// Un fix en marcha con un rumbo GPS conocido.
void _fix(
  HeadingProvider p, {
  required LatLng posicion,
  required double? velocidadMps,
  double? rumboGps,
  required int ahoraMs,
  double? accuracyMetros,
}) {
  p.informarFix(
    posicion: posicion,
    velocidadMps: velocidadMps,
    rumboGps: rumboGps,
    ahoraMs: ahoraMs,
    accuracyMetros: accuracyMetros,
  );
}

void main() {
  group('cascada de prioridad (GPS -> IMU -> calle -> ruta)', () {
    test('en recta el curso GPS manda sobre ruta, calle e IMU', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 90, ahoraMs: 0);

      p.actualizarGeometria(
        rumboRuta: 180,
        rumboCalle: 45,
        distanciaAnclajeMetros: 5,
      );

      final lectura = p.leer(ahoraMs: 1000);
      expect(lectura.fuente, FuenteRumbo.gps);
      expect(lectura.rumbo, closeTo(90, 0.01));
    });

    test('sin curso GPS la ruta OSRM es el respaldo ordenado', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, ahoraMs: 0);

      p.actualizarGeometria(rumboRuta: 180);

      final lectura = p.leer(ahoraMs: 1000);
      expect(lectura.fuente, FuenteRumbo.ruta);
      expect(lectura.rumbo, closeTo(180, 0.01));
    });

    test('sin giroscopio la calle orienta si el anclaje esta cerca', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 90, ahoraMs: 0);

      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 12);

      final lectura = p.leer(ahoraMs: 1000);
      expect(lectura.fuente, FuenteRumbo.calle);
      expect(lectura.rumbo, closeTo(45, 0.01));
    });

    test('un anclaje a mas de 20 m se descarta y en recta manda el GPS', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 90, ahoraMs: 0);
      // Feed reciente del giroscopio: la IMU puede orientar.
      p.informarGiro(const MuestraGiro(0, 1000));
      p.informarGiro(const MuestraGiro(0, 1020));

      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 25);

      final lectura = p.leer(ahoraMs: 1030);
      expect(lectura.fuente, FuenteRumbo.gps);
      expect(lectura.rumbo, closeTo(90, 1));
    });

    test('en recta el GPS manda aunque la IMU este fresca', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 90, ahoraMs: 0);
      p.informarGiro(const MuestraGiro(0, 1000));
      p.informarGiro(const MuestraGiro(0, 1020));

      // El GPS no trae curso nuevo, pero el ultimo curso valido sigue mandando.
      _fix(p, posicion: _norte(30), velocidadMps: 10, ahoraMs: 1000);

      final lectura = p.leer(ahoraMs: 1030);
      expect(lectura.fuente, FuenteRumbo.gps);
      expect(lectura.rumbo, closeTo(90, 1));
    });

    test('sin fuentes nuevas conserva el ultimo rumbo valido', () {
      final p = HeadingProvider()..sembrar(90);
      expect(p.leer().rumbo, closeTo(90, 0.01));

      // Parado y sin giroscopio: no hay medicion nueva.
      _fix(p, posicion: _norte(0), velocidadMps: 0, ahoraMs: 2000);

      final lectura = p.leer(ahoraMs: 2010);
      expect(lectura.fuente, FuenteRumbo.retenido);
      expect(lectura.rumbo, closeTo(90, 0.01));
    });

    test('sembrar fija el rumbo y reiniciar lo olvida', () {
      final p = HeadingProvider()..sembrar(270);
      expect(p.leer().rumbo, closeTo(270, 0.01));

      p.reiniciar();
      final lectura = p.leer();
      expect(lectura.fuente, FuenteRumbo.retenido);
      expect(lectura.rumbo, isNull);
    });
  });

  group('GPS en recta, IMU en giro y calle como corrector', () {
    test('la calle con el geom invertido se endereza 180 grados', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 90, ahoraMs: 0);

      // OSM digito la via al reves: el bearing sale 270, 180 grados alreves
      // del rumbo real. La calle debe enderezarse sola.
      p.actualizarGeometria(rumboCalle: 270, distanciaAnclajeMetros: 8);

      final lectura = p.leer(ahoraMs: 100);
      expect(lectura.fuente, FuenteRumbo.calle);
      expect(lectura.rumbo, closeTo(90, 0.01));
    });

    test('a baja velocidad manda la IMU aunque la calle este viva', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 90, ahoraMs: 0);
      p.informarGiro(const MuestraGiro(0, 1000));
      p.informarGiro(const MuestraGiro(0, 1020));
      p.actualizarGeometria(rumboCalle: 90, distanciaAnclajeMetros: 8);

      final lectura = p.leer(ahoraMs: 1030);
      expect(lectura.fuente, FuenteRumbo.imu);
      expect(lectura.rumbo, closeTo(90, 1));
    });

    test('sin curso GPS la calle no siembra la IMU; el giro queda como delta', () {
      final p = HeadingProvider();
      // Coche lento y sin curso GPS. La calle ya NO siembra la IMU: es una
      // referencia absoluta y usarla de semilla confirmaba la calle equivocada.
      _fix(p, posicion: _norte(0), velocidadMps: 0.3, ahoraMs: 0);
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      expect(p.rumboImu, isNull);

      // Antes del giro la calle sigue siendo el respaldo valido.
      final antes = p.leer(ahoraMs: 500);
      expect(antes.fuente, FuenteRumbo.calle);
      expect(antes.rumbo, closeTo(45, 0.01));

      // 30 grados por segundo durante 1 s, muestreado a 50 Hz.
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(30, 1000 + i * 20));
      }

      // El giro se publica como cambio RELATIVO, no como yaw absoluto.
      expect(p.deltaYawReciente, closeTo(30, 5));
      expect(p.rumboImu, isNull);

      // Tras el giro la calle vieja queda bloqueada y, sin curso GPS que de un
      // angulo base, no hay yaw absoluto: se conserva el ultimo rumbo bueno. El
      // matcher recibe el giro por `deltaYawReciente`.
      final tras = p.leer(ahoraMs: 2000);
      expect(tras.fuente, FuenteRumbo.retenido);
      expect(tras.rumbo, closeTo(45, 0.01));
    });

    test('la calle no re-siembra una IMU ya sembrada', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0.3, ahoraMs: 0);
      p.sembrar(45);
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(30, 1000 + i * 20));
      }
      expect(p.rumboImu, closeTo(75, 3));

      // La calle sigue llegando con el rumbo viejo: no puede devolver la IMU a
      // 45 de golpe. Solo la corrige poco a poco cuando no hay giro.
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      final lectura = p.leer(ahoraMs: 2000);
      expect(lectura.fuente, FuenteRumbo.imu);
      expect(lectura.rumbo, closeTo(75, 3));
    });

    test('un giro real lento descarta la calle vieja', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0.3, ahoraMs: 0);
      p.sembrar(45);
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      expect(p.rumboImu, closeTo(45, 0.01));

      // Esquina lenta a 5 grados por segundo: no llega al umbral de 15 °/s del
      // estado "en giro", pero son 30 grados reales de cambio de calle.
      for (var i = 0; i <= 300; i++) {
        p.informarGiro(MuestraGiro(5, 1000 + i * 20));
      }
      expect(p.enGiro, isFalse);
      expect(p.rumboImu, closeTo(75, 3));

      // El anclaje sigue devolviendo la calle anterior. La calle quedo
      // descartada: no puede devolver el rumbo a 45 ni siquiera cuando expira
      // el bloqueo de 4 s.
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      for (var i = 0; i <= 250; i++) {
        p.informarGiro(MuestraGiro(0, 7100 + i * 20));
      }
      final lectura = p.leer(ahoraMs: 12100);
      expect(lectura.fuente, FuenteRumbo.imu);
      expect(lectura.rumbo, closeTo(75, 3));
    });

    test('la calle vieja no revierte aunque el bloqueo ya haya expirado', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0.3, ahoraMs: 0);
      p.sembrar(45);
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);

      // Giro rapido de 60 grados: entra en "en giro" y en el acumulador.
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(60, 1000 + i * 20));
      }
      // Calma suficiente para salir del estado de giro.
      for (var i = 0; i <= 40; i++) {
        p.informarGiro(MuestraGiro(0, 2050 + i * 20));
      }
      final trasGiro = p.rumboImu!;
      // 60 grados mas la cola de la EMA al soltar el giroscopio.
      expect(trasGiro, greaterThan(103));
      expect(trasGiro, lessThan(112));

      // Diez segundos despues la calle sigue siendo la de antes del giro.
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      for (var i = 0; i <= 150; i++) {
        p.informarGiro(MuestraGiro(0, 10000 + i * 20));
      }
      final lectura = p.leer(ahoraMs: 13000);
      expect(lectura.fuente, FuenteRumbo.imu);
      expect(lectura.rumbo, closeTo(trasGiro, 1));
    });

    test('tras el giro un anclaje con otro rumbo vuelve a orientar', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0.3, ahoraMs: 0);
      p.actualizarGeometria(rumboCalle: 45, distanciaAnclajeMetros: 6);
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(60, 1000 + i * 20));
      }

      // Pasado el bloqueo llega la calle nueva, que apunta como el giro. Ahora
      // si puede usarse. Sin IMU fresca la calle es la unica fuente.
      p.actualizarGeometria(rumboCalle: 105, distanciaAnclajeMetros: 6);
      final lectura = p.leer(ahoraMs: 12000);
      expect(lectura.fuente, FuenteRumbo.calle);
      expect(lectura.rumbo, closeTo(105, 0.01));
    });

    test('la calle ya no corrige la IMU: a baja velocidad integra sola', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 90, ahoraMs: 0);
      p.informarGiro(const MuestraGiro(0, 1000));
      p.informarGiro(const MuestraGiro(0, 1020));
      expect(p.rumboImu, closeTo(90, 0.01));

      // La calle apunta 20 grados a la derecha. El plan maestro elimino la
      // correccion complementaria: a baja velocidad la IMU integra libre y la
      // calle NO la arrastra.
      p.actualizarGeometria(rumboCalle: 110, distanciaAnclajeMetros: 8);
      for (var i = 1; i <= 50; i++) {
        p.informarGiro(MuestraGiro(0, 1020 + i * 20));
      }

      expect(p.rumboImu, closeTo(90, 0.5));
      final lectura = p.leer(ahoraMs: 2020);
      expect(lectura.fuente, FuenteRumbo.imu);
      expect(lectura.rumbo, closeTo(90, 0.5));
    });

    test('en marcha manda el GPS aunque la IMU integre el giro', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 90, ahoraMs: 0);

      // Giro sostenido de 60 grados por segundo durante 1 s: la IMU pasa de 90
      // a 150. Pero a 10 m/s manda el curso GPS, no la IMU.
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(60, 1000 + i * 20));
      }
      p.actualizarGeometria(rumboCalle: 90, distanciaAnclajeMetros: 8);

      expect(p.rumboImu, closeTo(150, 3));
      final lectura = p.leer(ahoraMs: 2000);
      expect(lectura.fuente, FuenteRumbo.gps);
      expect(lectura.rumbo, closeTo(90, 1));
    });

    test('forzar cambia la fuente en el acto', () {
      final a = HeadingArbiter();
      a.resolver(candidata: FuenteRumbo.calle, actualValida: true, ahoraMs: 0);
      expect(a.actual, FuenteRumbo.calle);

      a.forzar(FuenteRumbo.imu, 10);
      expect(a.actual, FuenteRumbo.imu);
    });
  });

  group('IMU + GPS', () {
    test('integra el giroscopio a alta frecuencia', () {
      final p = HeadingProvider();
      // Por debajo de 2,0 m/s manda la IMU: es el caso del puente a baja
      // velocidad. El giroscopio se muestrea a 50 Hz.
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 0, ahoraMs: 0);
      expect(p.rumboImu, closeTo(0, 0.01));
      expect(p.gpsManda, isFalse);

      // 90 grados por segundo durante 1 s, muestreado a 50 Hz.
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(90, 1000 + i * 20));
      }

      expect(p.rumboImu, closeTo(90, 2));
      final lectura = p.leer(ahoraMs: 2000);
      expect(lectura.fuente, FuenteRumbo.imu);
      expect(lectura.rumbo, closeTo(90, 2));
    });

    test('el reparto por velocidad y su histeresis no parpadean', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 2.6, rumboGps: 90, ahoraMs: 0);
      expect(p.gpsManda, isTrue);

      // 2,1 m/s esta por encima de la salida (2,0): el GPS sigue mandando.
      _fix(p, posicion: _norte(2), velocidadMps: 2.1, rumboGps: 90, ahoraMs: 1000);
      expect(p.gpsManda, isTrue);

      // 1,9 m/s ya suelta el GPS: manda la IMU.
      _fix(p, posicion: _norte(4), velocidadMps: 1.9, rumboGps: 90, ahoraMs: 2000);
      expect(p.gpsManda, isFalse);
    });

    test('la EMA del curso GPS salta en giros grandes y suaviza los pequenos', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 0, ahoraMs: 0);
      expect(p.rumboGpsEma, closeTo(0, 0.01));

      // +10 grados: EMA normal (alfa 0,4) => 4.
      _fix(p, posicion: _norte(10), velocidadMps: 10, rumboGps: 10, ahoraMs: 1000);
      expect(p.rumboGpsEma, closeTo(4, 0.5));

      // +86 grados: supera el umbral de 45 y salta directo al curso nuevo.
      _fix(p, posicion: _norte(20), velocidadMps: 10, rumboGps: 90, ahoraMs: 2000);
      expect(p.rumboGpsEma, closeTo(90, 0.5));
    });

    test('aprende el sesgo del giroscopio con el coche parado', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0, rumboGps: null, ahoraMs: 0);

      for (var i = 0; i < 400; i++) {
        p.informarGiro(MuestraGiro(2.0, 1000 + i * 20));
      }

      expect(p.sesgoGradosPorSegundo, closeTo(2.0, 0.1));
    });

    test('no integra giro por debajo del umbral de ruido', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 0, ahoraMs: 0);
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(0.2, 1000 + i * 20));
      }
      expect(p.rumboImu, closeTo(0, 0.01));
    });

    test('una muestra vieja del giroscopio no orienta el mapa', () {
      final p = HeadingProvider();
      // Baja velocidad: la IMU es la que gobierna, que es donde importa que una
      // muestra vieja no se siga usando como fresca.
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 0, ahoraMs: 0);
      p.informarGiro(const MuestraGiro(90, 1000));
      p.informarGiro(const MuestraGiro(90, 1020));
      expect(p.leer(ahoraMs: 1040).fuente, FuenteRumbo.imu);

      // Mas de 250 ms sin muestras: se cae al respaldo GPS / retenido.
      final vieja = p.leer(ahoraMs: 1400);
      expect(vieja.fuente, isNot(FuenteRumbo.imu));
    });

    test('un reloj distinto invalida la IMU en vez de dejarla fresca', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 0, ahoraMs: 0);
      // Muestra fechada con el reloj de pared (el del dispositivo).
      p.informarGiro(const MuestraGiro(0, 1700000000000));
      p.informarGiro(const MuestraGiro(0, 1700000000020));

      // Si alguien consulta con el reloj monotono del servicio, la diferencia
      // es enorme: la IMU no puede darse por buena y se usa el respaldo.
      expect(
        p.leer(ahoraMs: 5000).fuente,
        isNot(FuenteRumbo.imu),
      );
    });
  });

  group('respaldo GPS adaptativo', () {
    test('no genera rumbo por debajo de 0.8 m/s', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0.5, ahoraMs: 0);
      _fix(p, posicion: _norte(0.5), velocidadMps: 0.5, ahoraMs: 1000);

      expect(p.leer(ahoraMs: 1100).rumbo, isNull);
    });

    test('sin giroscopio el curso GPS entra en el acto', () {
      final p = HeadingProvider();

      // Recta al ESTE, 8 m por segundo, un fix por segundo.
      for (var i = 0; i <= 8; i++) {
        _fix(
          p,
          posicion: _este(8.0 * i),
          velocidadMps: 8,
          rumboGps: 90,
          ahoraMs: i * 1000,
        );
      }
      expect(p.leer(ahoraMs: 8000).rumbo, closeTo(90, 10));

      // La esquina: el coche dobla al NORTE. Sin giroscopio que puentee el
      // giro, manda el course-over-ground del GPS en cuanto llega el fix.
      final primero = <double>[];
      for (var i = 1; i <= 6; i++) {
        _fix(
          p,
          posicion: LatLng(_lat + 8.0 * i / 111320.0, _este(64).longitude),
          velocidadMps: 8,
          rumboGps: 0,
          ahoraMs: (8 + i) * 1000,
        );
        primero.add(p.leer(ahoraMs: (8 + i) * 1000).rumbo!);
      }

      expect(primero.first, lessThan(5),
          reason: 'el curso GPS ya apunta al norte en la primera muestra');
      for (final rumbo in primero) {
        expect(deltaCorto(rumbo, 0).abs(), lessThan(5));
      }
    });

    test('maneja speed y heading nulos sin romperse', () {
      final p = HeadingProvider();
      _fix(
        p,
        posicion: _norte(0),
        velocidadMps: null,
        rumboGps: null,
        ahoraMs: 0,
      );

      expect(p.leer(ahoraMs: 10).rumbo, isNull);

      // Despues si llega un fix valido, arranca sin arrastrar el nulo: en recta
      // manda el curso sobre el suelo que trae el GPS.
      _fix(p, posicion: _norte(10), velocidadMps: 10, rumboGps: 45, ahoraMs: 1000);
      expect(p.leer(ahoraMs: 1010).rumbo, closeTo(45, 5));
    });
  });

  group('arbitraje de fuentes', () {
    test('la primera fuente valida entra en el acto', () {
      final a = HeadingArbiter();
      expect(
        a.resolver(
          candidata: FuenteRumbo.imu,
          actualValida: false,
          ahoraMs: 0,
        ),
        FuenteRumbo.imu,
      );
    });

    test('exige dos ciclos separados 100 ms antes de promover', () {
      // Sin el minimo de 1 s, para aislar el requisito de los dos ciclos.
      final a = HeadingArbiter(intervaloMinimoCambioMs: 0);
      a.resolver(candidata: FuenteRumbo.gps, actualValida: false, ahoraMs: 0);

      // Primer ciclo de la ruta: todavia no.
      expect(
        a.resolver(candidata: FuenteRumbo.ruta, actualValida: true, ahoraMs: 100),
        FuenteRumbo.gps,
      );
      // Segundo ciclo separado 100 ms: ahora si.
      expect(
        a.resolver(candidata: FuenteRumbo.ruta, actualValida: true, ahoraMs: 200),
        FuenteRumbo.ruta,
      );
    });

    test('no cambia dos veces dentro del mismo segundo', () {
      final a = HeadingArbiter();
      a.resolver(candidata: FuenteRumbo.gps, actualValida: false, ahoraMs: 0);

      // La ruta gana todos los ciclos, pero el minimo de 1 s manda.
      for (var t = 100; t < 1000; t += 100) {
        expect(
          a.resolver(candidata: FuenteRumbo.ruta, actualValida: true, ahoraMs: t),
          FuenteRumbo.gps,
        );
      }
      expect(
        a.resolver(candidata: FuenteRumbo.ruta, actualValida: true, ahoraMs: 1000),
        FuenteRumbo.ruta,
      );
    });

    test('un fallo puntual del GPS no cambia a IMU', () {
      final a = HeadingArbiter();
      a.resolver(candidata: FuenteRumbo.gps, actualValida: true, ahoraMs: 0);

      // Un unico ciclo sin GPS: no basta para promover la IMU.
      expect(
        a.resolver(candidata: FuenteRumbo.imu, actualValida: false, ahoraMs: 1000),
        FuenteRumbo.gps,
      );
      // Vuelve el GPS: la candidata pendiente se descarta.
      expect(
        a.resolver(candidata: FuenteRumbo.gps, actualValida: true, ahoraMs: 1100),
        FuenteRumbo.gps,
      );
    });

    test('sin curso GPS la ruta cubre y al desaparecer se retiene el rumbo', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, ahoraMs: 0);

      p.actualizarGeometria(rumboRuta: 180);
      final conRuta = p.leer(ahoraMs: 0);
      expect(conRuta.fuente, FuenteRumbo.ruta);
      expect(conRuta.rumbo, closeTo(180, 0.01));

      // La ruta desaparece y no hay curso GPS: se conserva el ultimo rumbo.
      p.actualizarGeometria();
      final sinRuta = p.leer(ahoraMs: 1100);
      expect(sinRuta.fuente, FuenteRumbo.retenido);
      expect(sinRuta.rumbo, closeTo(180, 0.01));
      expect(p.fuenteArbitrada, FuenteRumbo.ruta);
    });
  });

  group('IMU: sesgo, EMA y estado de giro', () {
    test('sin velocidad conocida no aprende sesgo', () {
      final p = HeadingProvider();
      _fix(
        p,
        posicion: _norte(0),
        velocidadMps: null,
        rumboGps: null,
        ahoraMs: 0,
      );

      for (var i = 0; i < 300; i++) {
        p.informarGiro(MuestraGiro(2.0, 1000 + i * 20));
      }
      expect(p.sesgoGradosPorSegundo, 0);
    });

    test('no aprende sesgo hasta llevar 2 s parado', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0, rumboGps: null, ahoraMs: 0);

      // 1,9 s de muestras: aun no.
      for (var i = 0; i <= 95; i++) {
        p.informarGiro(MuestraGiro(2.0, 1000 + i * 20));
      }
      expect(p.sesgoGradosPorSegundo, 0);

      // Pasados los 2 s empieza a aprender (ganancia lenta del 2 %).
      for (var i = 96; i <= 130; i++) {
        p.informarGiro(MuestraGiro(2.0, 1000 + i * 20));
      }
      expect(p.sesgoGradosPorSegundo, greaterThan(0));
    });

    test('un giro lento y sostenido no se confunde con sesgo', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 0, rumboGps: null, ahoraMs: 0);

      // 5 grados/s durante 3 s: por encima del maximo que se aprende como
      // sesgo, aunque el coche marque parado.
      for (var i = 0; i <= 150; i++) {
        p.informarGiro(MuestraGiro(5.0, 1000 + i * 20));
      }
      expect(p.sesgoGradosPorSegundo, 0);
    });

    test('con menos de 0,5 m/s se integra el giro pero no se corrige con GPS', () {
      final p = HeadingProvider();
      // Referencia inicial en marcha.
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 0, ahoraMs: 0);

      // A paso de peatón: el GPS no corrige (rumboGps nulo) pero el giroscopio
      // sigue girando la flecha.
      _fix(p, posicion: _norte(1), velocidadMps: 0.3, rumboGps: null, ahoraMs: 1000);
      for (var i = 0; i <= 50; i++) {
        p.informarGiro(MuestraGiro(10, 1000 + i * 20));
      }
      expect(p.rumboImu, closeTo(10, 2));
      expect(p.sesgoGradosPorSegundo, 0);
    });

    test('el yawRate pasa por una EMA con alfa 0,3', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 0, ahoraMs: 0);

      p.informarGiro(const MuestraGiro(10, 1000));
      expect(p.yawRateSuavizado, closeTo(10, 0.01));

      p.informarGiro(const MuestraGiro(20, 1020));
      expect(p.yawRateSuavizado, closeTo(13, 0.01)); // 10*0.7 + 20*0.3

      p.informarGiro(const MuestraGiro(20, 1040));
      expect(p.yawRateSuavizado, closeTo(15.1, 0.01));
    });

    test('entra en giro con 150 ms por encima de 15 grados/s y sale con 300 ms de calma', () {
      final p = HeadingProvider();
      _fix(p, posicion: _norte(0), velocidadMps: 10, rumboGps: 0, ahoraMs: 0);

      for (var i = 0; i <= 10; i++) {
        p.informarGiro(MuestraGiro(20, 1000 + i * 20));
      }
      expect(p.enGiro, isTrue);

      for (var i = 11; i <= 40; i++) {
        p.informarGiro(MuestraGiro(0, 1000 + i * 20));
      }
      expect(p.enGiro, isFalse);
    });
  });

  group('respaldo GPS: pesos y reinicios', () {
    test('una posicion con peor precision pesa menos en el ajuste', () {
      double desvioCon(double accuracyMala) {
        final p = HeadingProvider();
        // Recta al este de 12 muestras cada 2 m, con un desvio lateral de 10 m
        // cerca del final. La ventana mete mas de tres puntos, asi que el peso
        // de cada uno si influye en la tangente ajustada.
        for (var i = 0; i < 12; i++) {
          final desvio = i == 9 ? 10.0 : 0.0;
          _fix(
            p,
            posicion: LatLng(
              _lat + desvio / 111320.0,
              _este(2.0 * i).longitude,
            ),
            velocidadMps: 8,
            ahoraMs: i * 1000,
            accuracyMetros: i == 9 ? accuracyMala : 10,
          );
        }
        return deltaCorto(90, p.leer(ahoraMs: 11000).rumbo!).abs();
      }

      // Mismo desvio lateral, pero con 20 m de error declarado en vez de 10:
      // debe arrastrar menos el rumbo.
      expect(desvioCon(20), lessThan(desvioCon(10)));
    });

    test('un empeoramiento brusco de la precision reinicia la ventana', () {
      final p = HeadingProvider();
      for (var i = 0; i <= 3; i++) {
        _fix(
          p,
          posicion: _este(8.0 * i),
          velocidadMps: 8,
          ahoraMs: i * 1000,
          accuracyMetros: 5,
        );
      }
      expect(p.leer(ahoraMs: 3000).rumbo, closeTo(90, 10));

      // 30 m (> 5 + 12): no se guarda ni como base de la ventana.
      _fix(
        p,
        posicion: LatLng(_lat + 8.0 / 111320.0, _este(24).longitude),
        velocidadMps: 8,
        ahoraMs: 4000,
        accuracyMetros: 30,
      );
      final tras = p.leer(ahoraMs: 4000);
      expect(tras.fuente, FuenteRumbo.retenido);
      expect(tras.rumbo, closeTo(90, 10));
    });

    test('un salto imposible reinicia la ventana', () {
      final p = HeadingProvider();
      for (var i = 0; i <= 3; i++) {
        _fix(
          p,
          posicion: _este(8.0 * i),
          velocidadMps: 8,
          ahoraMs: i * 1000,
          accuracyMetros: 5,
        );
      }

      // 100 m en 1 s = 360 km/h: no es movimiento, es un fix malo.
      _fix(
        p,
        posicion: LatLng(_lat + 100.0 / 111320.0, _este(24).longitude),
        velocidadMps: 8,
        ahoraMs: 4000,
        accuracyMetros: 5,
      );
      expect(p.leer(ahoraMs: 4000).fuente, FuenteRumbo.retenido);
    });

    test('un hueco de mas de 5 s reinicia la ventana', () {
      final p = HeadingProvider();
      for (var i = 0; i <= 3; i++) {
        _fix(
          p,
          posicion: _este(8.0 * i),
          velocidadMps: 8,
          ahoraMs: i * 1000,
          accuracyMetros: 5,
        );
      }

      // Reenganche tras un tunel: la ventana vieja no sirve para medir la
      // direccion de ahora.
      _fix(
        p,
        posicion: _este(32),
        velocidadMps: 8,
        ahoraMs: 10000,
        accuracyMetros: 5,
      );
      expect(p.leer(ahoraMs: 10000).fuente, FuenteRumbo.retenido);
    });
  });

  group('yawRateVertical', () {
    test('movil plano: gira en el plano del suelo', () {
      // Gravedad en +z y giro en +z (antihorario visto desde arriba).
      final yaw = HeadingProvider.yawRateVertical(
        gx: 0,
        gy: 0,
        gz: 0.1,
        ax: 0,
        ay: 0,
        az: 9.81,
      );
      // Rumbo geografico crece en sentido horario: signo negativo.
      expect(yaw, closeTo(-0.1 * 180 / math.pi, 0.01));
    });

    test('movil vertical: el eje de giro es otro, el resultado es el mismo', () {
      // Gravedad en +y (telefono de pie) y giro en +y.
      final yaw = HeadingProvider.yawRateVertical(
        gx: 0,
        gy: 0.1,
        gz: 0,
        ax: 0,
        ay: 9.81,
        az: 0,
      );
      expect(yaw, closeTo(-0.1 * 180 / math.pi, 0.01));
    });

    test('un giro perpendicular a la gravedad no cambia el rumbo', () {
      final yaw = HeadingProvider.yawRateVertical(
        gx: 0.1,
        gy: 0,
        gz: 0,
        ax: 0,
        ay: 0,
        az: 9.81,
      );
      expect(yaw, closeTo(0, 0.001));
    });

    test('sin gravedad valida devuelve cero', () {
      expect(
        HeadingProvider.yawRateVertical(
          gx: 1,
          gy: 1,
          gz: 1,
          ax: 0,
          ay: 0,
          az: 0,
        ),
        0.0,
      );
    });
  });

  group('streams inyectables', () {
    test('conectarGiroscopio alimenta la integracion', () async {
      final p = HeadingProvider();
      final control = StreamController<MuestraGiro>();
      addTearDown(control.close);

      p.conectarGiroscopio(control.stream);
      // Por debajo de 2,0 m/s manda la IMU: es el puente que esta prueba mide.
      _fix(p, posicion: _norte(0), velocidadMps: 1, rumboGps: 0, ahoraMs: 0);

      for (var i = 0; i <= 50; i++) {
        control.add(MuestraGiro(90, 1000 + i * 20));
      }
      // Deja que el stream entregue las muestras.
      await Future<void>.delayed(Duration.zero);

      expect(p.rumboImu, closeTo(90, 2));
      expect(p.giroscopioActivo, isTrue);

      await p.desconectarGiroscopio();
      expect(p.leer(ahoraMs: 2000).fuente, FuenteRumbo.imu);
    });
  });
}
