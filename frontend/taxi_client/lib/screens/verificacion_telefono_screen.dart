import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/models.dart';
import '../services/api_service.dart';
import '../theme/app_theme.dart';
import 'client_home_screen.dart';

/// Verificación del teléfono del pasajero con el bot de Telegram.
///
/// Solo se muestra en el build de prueba (`ApiConfig.clientePrueba`) y bloquea
/// el acceso al home hasta que el backend marca `telefono_verificado`.
class VerificacionTelefonoScreen extends StatefulWidget {
  final ApiService api;
  final ClientProfile profile;
  final String clientId;

  const VerificacionTelefonoScreen({
    super.key,
    required this.api,
    required this.profile,
    required this.clientId,
  });

  @override
  State<VerificacionTelefonoScreen> createState() =>
      _VerificacionTelefonoScreenState();
}

class _VerificacionTelefonoScreenState
    extends State<VerificacionTelefonoScreen> {
  final _codigo = TextEditingController();
  bool _iniciando = false;
  bool _verificando = false;
  bool _codigoSolicitado = false;
  String? _error;
  String? _info;

  @override
  void dispose() {
    _codigo.dispose();
    super.dispose();
  }

  Future<void> _abrirTelegram() async {
    setState(() {
      _iniciando = true;
      _error = null;
    });
    try {
      final r = await widget.api.verificacionIniciar();
      if (!mounted) return;
      if (r['telefono_verificado'] == true) {
        await _entrarAlHome();
        return;
      }
      final url = (r['telegram_url'] ?? '').toString();
      if (url.isEmpty) {
        throw ApiException('El servidor no devolvió el enlace de Telegram.');
      }
      final ok = await launchUrl(Uri.parse(url),
          mode: LaunchMode.externalApplication);
      if (!mounted) return;
      setState(() {
        _iniciando = false;
        _codigoSolicitado = ok;
        _info = 'Pide el código en Telegram con el botón «Compartir mi número» '
            'y escríbelo aquí.';
      });
      if (!ok) {
        setState(() => _error = 'No se pudo abrir Telegram.');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _iniciando = false;
        _error = '$e';
      });
    }
  }

  Future<void> _verificar() async {
    final codigo = _codigo.text.trim();
    if (codigo.length != 6) {
      setState(() => _error = 'Escribe el código de 6 dígitos.');
      return;
    }
    setState(() {
      _verificando = true;
      _error = null;
    });
    try {
      await widget.api.verificacionConfirmar(codigo);
      if (!mounted) return;
      await _entrarAlHome();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _verificando = false;
        _error = '$e';
      });
    }
  }

  Future<void> _entrarAlHome() async {
    ClientProfile perfil = widget.profile;
    try {
      perfil = await widget.api.getCliente(widget.clientId);
    } catch (_) {
      // Si falla la relectura seguimos con el perfil que ya teníamos.
    }
    if (!mounted) return;
    Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => ClientHomeScreen(
        api: widget.api,
        profile: perfil,
        clientId: widget.clientId,
      ),
    ));
  }

  String _telefonoBonito(String? raw) {
    final digitos = (raw ?? '').replaceAll(RegExp(r'\D'), '');
    if (digitos.length == 8) {
      return '+53 $digitos';
    }
    if (digitos.length == 10 && digitos.startsWith('53')) {
      return '+53 ${digitos.substring(2)}';
    }
    return (raw ?? '').trim().isEmpty ? 'tu teléfono registrado' : raw!;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ocupado = _iniciando || _verificando;
    return Scaffold(
      appBar: AppBar(title: const Text('Verificar teléfono')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(Icons.verified_user_outlined,
                  size: 60, color: AppColors.ambar),
              const SizedBox(height: 10),
              Text(
                'Verifica tu teléfono',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Vamos a confirmar que el número ${_telefonoBonito(widget.profile.telefono)} '
                'es tuyo para evitar cuentas duplicadas o suplantaciones.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.secundario),
              ),
              const SizedBox(height: 22),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.borde),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text('1. Solicita tu código en Telegram',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: ocupado ? null : _abrirTelegram,
                      icon: _iniciando
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.telegram),
                      label: Text(_codigoSolicitado
                          ? 'Abrir Telegram de nuevo'
                          : 'Abrir Telegram y solicitar código'),
                    ),
                    const SizedBox(height: 18),
                    const Text('2. Escribe el código que te envió el bot',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _codigo,
                      keyboardType: TextInputType.number,
                      maxLength: 6,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w800,
                          letterSpacing: 4),
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                      ],
                      decoration: const InputDecoration(
                        hintText: '000000',
                        counterText: '',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _verificar(),
                    ),
                    const SizedBox(height: 10),
                    FilledButton(
                      onPressed: ocupado ? null : _verificar,
                      child: _verificando
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Verificar código'),
                    ),
                  ],
                ),
              ),
              if (_info != null) ...[
                const SizedBox(height: 14),
                Text(
                  _info!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AppColors.secundario),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 14),
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.redAccent),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
