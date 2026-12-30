import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Cache local del viaje activo del cliente.
///
/// El viaje vivo deja de existir si la app se reinicia, Android mata el
/// proceso o se pierde la conexion. Aqui se guarda el ultimo JSON recibido de
/// `GET /trips/{id}` para restaurar la pantalla del viaje (o su recibo) sin
/// depender de la red. Se limpia cuando el pasajero finaliza el viaje o lo
/// cancela correctamente.
class ActiveTripStore {
  ActiveTripStore._();

  static const String _prefKey = 'cliente_viaje_activo_json';

  static const Set<String> estadosVivos = {
    'requested',
    'accepted',
    'driver_on_the_way',
    'driver_arrived',
    'in_progress',
  };

  static bool esVivo(String status) => estadosVivos.contains(status);

  static Future<void> guardar(Map<String, dynamic> json) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefKey, jsonEncode(json));
    } catch (_) {}
  }

  static Future<Map<String, dynamic>?> leer() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final crudo = prefs.getString(_prefKey);
      if (crudo == null || crudo.isEmpty) return null;
      final j = jsonDecode(crudo);
      if (j is Map) return Map<String, dynamic>.from(j);
    } catch (_) {}
    return null;
  }

  static Future<void> marcarCerradoLocal() async {
    final actual = await leer();
    if (actual == null) return;
    actual['cliente_cerro_local'] = true;
    await guardar(actual);
  }

  static Future<void> limpiar() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefKey);
    } catch (_) {}
  }
}
