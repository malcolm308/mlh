import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl_phone_field/intl_phone_field.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api_config.dart';
import '../models/models.dart';
import '../services/api_service.dart';
import '../services/token_store.dart';
import '../services/update_service.dart';
import '../theme/app_theme.dart';
import 'client_home_screen.dart';
import 'forgot_password_screen.dart';
import 'register_screen.dart';
import 'verificacion_telefono_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _password = TextEditingController();
  bool _loading = false;
  String? _error;

  /// Telefono en E.164 (`+5359295207`): el login del pasajero es por NUMERO DE
  /// TELEFONO + contrasena, igual que el del chofer. El prefijo lo selecciona
  /// el usuario (Cuba por defecto).
  String? _telefonoCompleto;

  @override
  void initState() {
    super.initState();
    _restore();
    // OTA: se consulta al abrir la app, antes incluso de iniciar sesion. Un
    // parche se baja solo; si la version ya no es compatible, el aviso
    // bloqueante sale aqui. No hay viaje posible en esta pantalla.
    unawaited(_revisarActualizacion());
  }

  /// Consulta la version al backend y muestra el aviso si es obligatorio.
  Future<void> _revisarActualizacion() async {
    final update = UpdateService.instance;
    update.viajeActivo = false;
    await update.revisar();
    if (!mounted) return;
    await update.mostrarSiHaceFalta(context);
  }

  Future<void> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    // Access y refresh viven SOLO en flutter_secure_storage. Aqui no se toca
    // SharedPreferences para tokens: el resto de la app tambien los lee con
    // TokenStore.leerAccess().
    final token = await TokenStore.instance.leerAccess();
    final id = prefs.getString('client_id');
    if (token != null && id != null) {
      final api = ApiService();
      api.token = token;
      if (!mounted) return;
      setState(() => _loading = true);
      try {
        final profile = await api.getCliente(id);
        if (!mounted) return;
        _goHome(api, profile, id);
      } catch (_) {
        if (!mounted) return;
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _login() async {
    if (!_formKey.currentState!.validate()) return;
    final telefono = _telefonoCompleto;
    if (telefono == null || telefono.trim().length < 8) {
      setState(() => _error = 'Ingresa tu teléfono con su prefijo');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = ApiService();
      // El backend distingue telefono/email por su forma: la app del chófer
      // manda el teléfono en la misma clave `email` y aquí va igual.
      final token = await api.login(telefono.trim(), _password.text);
      final id = api.jwtId(token);
      if (id == null) throw ApiException('No se pudo obtener el id del token');
      final profile = await api.getCliente(id);
      if (profile.email.isEmpty) {
        throw ApiException('La cuenta no existe como cliente');
      }

      final prefs = await SharedPreferences.getInstance();
      // `api.login` ya guardo access + refresh en TokenStore.
      await prefs.setString('client_id', id);
      // El email real sale del perfil del backend (el login fue por teléfono,
      // el campo `profile.email` es el fiable para los flujos que lo usan).
      await prefs.setString('client_email', profile.email);

      if (!mounted) return;
      _goHome(api, profile, id);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  void _goHome(ApiService api, ClientProfile profile, String clientId) {
    // Verificacion obligatoria en todos los builds (incluido Google Play):
    // ningun pasajero entra al home sin confirmar su telefono con el bot.
    if (!profile.telefonoVerificado) {
      Navigator.of(context).pushReplacement(MaterialPageRoute(
        builder: (_) => VerificacionTelefonoScreen(
          api: api,
          profile: profile,
          clientId: clientId,
        ),
      ));
      return;
    }
    Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => ClientHomeScreen(
        api: api,
        profile: profile,
        clientId: clientId,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Fondo: la imagen ocupa la pantalla completa. Va con `cover` para
          // que llene el movil entero aunque el formato no coincida.
          Image.asset(
            'assets/images/login_bg.png',
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
          ),

          // Velo oscuro suave: sin esto los campos claros sobre una foto
          // nocturna pierden contraste y el texto de la imagen choca.
          Container(color: Colors.black.withValues(alpha: 0.25)),

          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                return SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                  child: ConstrainedBox(
                    // El alto minimo mantiene el contenido centrado en
                    // pantallas altas, pero deja que scrollee si el teclado
                    // sube y no cabe todo.
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight - 40,
                    ),
                    child: Form(
                      key: _formKey,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Hueco para el logo, que ya viene impreso en la
                          // foto de fondo. Es proporcional al alto util para
                          // que en un movil normal quede arriba del formulario.
                          SizedBox(height: constraints.maxHeight * 0.30),
                          const SizedBox(height: 16),

                          // Tarjeta de credenciales. Fondo casi opaco para
                          // que el texto se lea de sobra sobre la foto.
                          Container(
                            padding: const EdgeInsets.fromLTRB(18, 20, 18, 20),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.94),
                              borderRadius: BorderRadius.circular(26),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.7),
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x33000000),
                                  blurRadius: 24,
                                  offset: Offset(0, 10),
                                ),
                              ],
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                IntlPhoneField(
                                  initialCountryCode: 'CU',
                                  keyboardType: TextInputType.phone,
                                  decoration: const InputDecoration(
                                    labelText: 'Teléfono',
                                    hintText: 'Número con prefijo',
                                    prefixIcon: Icon(Icons.phone_outlined),
                                  ),
                                  invalidNumberMessage:
                                      'Número inválido para el país seleccionado',
                                  disableLengthCheck: false,
                                  searchText: 'Buscar país', // ignore: deprecated_member_use
                                  onCountryChanged: (_) {
                                    setState(() => _telefonoCompleto = null);
                                  },
                                  onChanged: (phone) {
                                    setState(() {
                                      _telefonoCompleto = phone.completeNumber;
                                    });
                                  },
                                ),
                                const SizedBox(height: 14),
                                TextFormField(
                                  controller: _password,
                                  obscureText: true,
                                  decoration: const InputDecoration(
                                    labelText: 'Contraseña',
                                    prefixIcon: Icon(Icons.lock_outline),
                                  ),
                                  validator: (v) => (v == null || v.isEmpty)
                                      ? 'Ingresa tu contraseña'
                                      : null,
                                  onFieldSubmitted: (_) => _login(),
                                ),
                                if (_error != null) ...[
                                  const SizedBox(height: 12),
                                  Text(
                                    _error!,
                                    style: TextStyle(
                                      color: scheme.error,
                                      fontWeight: FontWeight.w600,
                                      fontSize: 13,
                                    ),
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                                const SizedBox(height: 20),
                                FilledButton.icon(
                                  onPressed: _loading ? null : _login,
                                  icon: _loading
                                      ? const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(
                                              strokeWidth: 2),
                                        )
                                      : const Icon(Icons.login),
                                  label: Text(
                                    _loading ? 'Ingresando...' : 'Iniciar sesión',
                                  ),
                                  style: FilledButton.styleFrom(
                                    minimumSize: const Size.fromHeight(52),
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 16),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                OutlinedButton.icon(
                                  onPressed: _loading
                                      ? null
                                      : () => Navigator.of(context).push(
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  const RegisterScreen(),
                                            ),
                                          ),
                                  icon: const Icon(Icons.person_add_alt_1),
                                  label: const Text('Registrarse'),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size.fromHeight(48),
                                    foregroundColor: AppColors.tinta,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                TextButton(
                                  onPressed: _loading
                                      ? null
                                      : () => Navigator.of(context).push(
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  const ForgotPasswordScreen(),
                                            ),
                                          ),
                                  child: const Text(
                                    '¿Olvidaste tu contraseña?',
                                    style: TextStyle(
                                      color: AppColors.ambar,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            'Backend: ${ApiConfig.baseUrl}',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }
}