import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Persistencia local del viaje activo y de los cierres pendientes del chofer.
///
/// Permite cerrar un viaje sin conexion, mostrar el recibo definitivo y
/// sincronizar despues, aunque la app se reinicie o Android mate el proceso.
class OfflineTripStore {
  OfflineTripStore._();

  static const String _kViaje = 'chofer_viaje_activo_json';
  static const String _kCierres = 'chofer_cierres_pendientes_json';
  static const String _kKm = 'chofer_viaje_km_';

  static Future<void> guardarViajeRaw(Map<String, dynamic> raw) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kViaje, jsonEncode(raw));
    } catch (_) {}
  }

  static Future<Map<String, dynamic>?> leerViajeRaw() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final crudo = prefs.getString(_kViaje);
      if (crudo == null || crudo.isEmpty) return null;
      final j = jsonDecode(crudo);
      if (j is Map) return Map<String, dynamic>.from(j);
    } catch (_) {}
    return null;
  }

  static Future<void> limpiarViaje() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kViaje);
    } catch (_) {}
  }

  static Future<void> guardarKm(String tripId, double km) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble('$_kKm$tripId', km);
    } catch (_) {}
  }

  static Future<double> leerKm(String tripId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getDouble('$_kKm$tripId') ?? 0.0;
    } catch (_) {
      return 0.0;
    }
  }

  static Future<void> limpiarKm(String tripId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('$_kKm$tripId');
    } catch (_) {}
  }

  static Future<List<Map<String, dynamic>>> leerCierres() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final crudo = prefs.getString(_kCierres);
      if (crudo == null || crudo.isEmpty) return const [];
      final j = jsonDecode(crudo);
      if (j is List) {
        return j
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {}
    return const [];
  }

  static Future<void> guardarCierres(List<Map<String, dynamic>> lista) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kCierres, jsonEncode(lista));
    } catch (_) {}
  }

  static Future<void> encolarCierre(Map<String, dynamic> payload) async {
    final lista = await leerCierres();
    final clave = payload['idempotency_key']?.toString();
    final filtrada = lista
        .where((c) => clave == null || c['idempotency_key']?.toString() != clave)
        .toList();
    filtrada.add(payload);
    await guardarCierres(filtrada);
  }

  static Future<void> quitarCierre(String idempotencyKey) async {
    final lista = await leerCierres();
    final filtrada = lista
        .where((c) => c['idempotency_key']?.toString() != idempotencyKey)
        .toList();
    await guardarCierres(filtrada);
  }
}
