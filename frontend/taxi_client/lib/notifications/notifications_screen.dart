import 'package:flutter/material.dart';

import 'notification_store.dart';

class NotificationsScreen extends StatefulWidget {
  const NotificationsScreen({super.key, this.store});
  final NotificationStore? store;

  @override
  State<NotificationsScreen> createState() => _NotificationsScreenState();
}

class _NotificationsScreenState extends State<NotificationsScreen> {
  late final NotificationStore _store;
  List<AppNotificationItem> _items = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? NotificationStore.instance;
    _load();
  }

  Future<void> _load() async {
    final items = await _store.load();
    if (!mounted) return;
    setState(() {
      _items = items;
      _loading = false;
    });
    await _store.markAllRead();
  }

  IconData _iconFor(String type) {
    switch (type) {
      case 'trip_completed':
        return Icons.check_circle_outline;
      case 'wallet_transfer':
        return Icons.account_balance_wallet_outlined;
      case 'offer_expired':
        return Icons.timer_off_outlined;
      case 'offer_taken':
        return Icons.directions_car_outlined;
      case 'bonus':
        return Icons.card_giftcard_outlined;
      case 'update':
        return Icons.system_update_outlined;
      case 'promo':
        return Icons.local_offer_outlined;
      default:
        return Icons.notifications_none_rounded;
    }
  }

  String _fmt(DateTime dt) {
    final l = dt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(l.day)}/${two(l.month)}/${l.year} ${two(l.hour)}:${two(l.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Notificaciones'),
        actions: [
          if (_items.isNotEmpty)
            IconButton(
              tooltip: 'Borrar todo',
              icon: const Icon(Icons.delete_outline),
              onPressed: () async {
                await _store.clear();
                if (!mounted) return;
                setState(() => _items = const []);
              },
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No tienes notificaciones.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 16),
                    ),
                  ),
                )
              : ListView.separated(
                  itemCount: _items.length,
                  separatorBuilder: (context, index) => const Divider(height: 1),
                  itemBuilder: (context, i) {
                    final n = _items[i];
                    return ListTile(
                      leading: CircleAvatar(
                        child: Icon(_iconFor(n.type)),
                      ),
                      title: Text(
                        n.title,
                        style: TextStyle(
                          fontWeight:
                              n.read ? FontWeight.w400 : FontWeight.w600,
                        ),
                      ),
                      subtitle: Text('${n.body}\n${_fmt(n.createdAt)}'),
                      isThreeLine: true,
                    );
                  },
                ),
    );
  }
}
