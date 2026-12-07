import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class AppNotificationItem {
  final String id;
  final String type;
  final String title;
  final String body;
  final DateTime createdAt;
  final bool read;
  final Map<String, dynamic> data;

  const AppNotificationItem({
    required this.id,
    required this.type,
    required this.title,
    required this.body,
    required this.createdAt,
    required this.read,
    this.data = const <String, dynamic>{},
  });

  AppNotificationItem copyWith({bool? read}) => AppNotificationItem(
        id: id,
        type: type,
        title: title,
        body: body,
        createdAt: createdAt,
        read: read ?? this.read,
        data: data,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type,
        'title': title,
        'body': body,
        'createdAt': createdAt.toIso8601String(),
        'read': read,
        'data': data,
      };

  static AppNotificationItem? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = raw['id']?.toString() ?? '';
    final title = raw['title']?.toString() ?? '';
    final body = raw['body']?.toString() ?? '';
    if (id.isEmpty || title.isEmpty) return null;
    final created = DateTime.tryParse(raw['createdAt']?.toString() ?? '') ??
        DateTime.now();
    final dataRaw = raw['data'];
    return AppNotificationItem(
      id: id,
      type: raw['type']?.toString() ?? 'info',
      title: title,
      body: body,
      createdAt: created,
      read: raw['read'] == true,
      data: dataRaw is Map
          ? dataRaw.map((k, v) => MapEntry(k.toString(), v))
          : const <String, dynamic>{},
    );
  }
}

class NotificationStore {
  NotificationStore._();
  static final NotificationStore instance = NotificationStore._();

  static const _key = 'local_notifications_v1';
  static const _max = 120;

  Future<List<AppNotificationItem>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return <AppNotificationItem>[];
    try {
      final todas = (jsonDecode(raw) as List)
          .map(AppNotificationItem.fromJson)
          .whereType<AppNotificationItem>()
          .where(_esValida)
          .toList();
      todas.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      // Limpieza de avisos rotos de versiones anteriores.
      if (todas.length != (jsonDecode(raw) as List).length) {
        await _save(todas);
      }
      return todas;
    } catch (_) {
      return <AppNotificationItem>[];
    }
  }

  Future<void> _save(List<AppNotificationItem> items) async {
    final prefs = await SharedPreferences.getInstance();
    items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final trimmed = items.take(_max).map((e) => e.toJson()).toList();
    await prefs.setString(_key, jsonEncode(trimmed));
  }

  Future<void> add(AppNotificationItem item) async {
    final items = await load();
    items.removeWhere((e) => e.id == item.id);
    items.insert(0, item);
    await _save(items);
  }

  /// Entrada válida. Descarta avisos legacy con texto roto (p. ej. viaje
  /// completado con `#` sin número) que quedaron guardados en versiones viejas.
  bool _esValida(AppNotificationItem n) {
    if (n.id == 'trip_completed_') return false;
    if (n.body.contains('Terminaste el viaje #')) return false;
    if (n.body.contains('# del dia')) return false;
    return true;
  }

  /// Agrega solo si no existe (para notificaciones 1-vez-al-dia / dedupe).
  /// Si ya existe, actualiza el contenido sin marcarla de nuevo como no leída.
  Future<bool> addOnce(AppNotificationItem item) async {
    final items = await load();
    final idx = items.indexWhere((e) => e.id == item.id);
    if (idx >= 0) {
      final previa = items[idx];
      items[idx] = AppNotificationItem(
        id: item.id,
        type: item.type,
        title: item.title,
        body: item.body,
        createdAt: previa.createdAt,
        read: previa.read,
        data: item.data,
      );
      await _save(items);
      return false;
    }
    items.insert(0, item);
    await _save(items);
    return true;
  }

  Future<int> unreadCount() async {
    final items = await load();
    return items.where((e) => !e.read).length;
  }

  Future<void> markAllRead() async {
    final items = await load();
    await _save(items.map((e) => e.copyWith(read: true)).toList());
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}
