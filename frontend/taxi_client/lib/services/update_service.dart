import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_patcher/flutter_patcher.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api_config.dart';

/// Tipo de actualizacion que devuelve `GET /app/version`.
enum UpdateKind { none, patch, apk }

/// Actualizaciones de la app del pasajero.
///
/// El backend decide con `version_actual` + `version_codigo`:
///
///  * `patch`: en APK de Render se descarga y se aplica en el proximo arranque.
///  * `apk`: la version esta demasiado atrasada. Se muestra un dialogo.
///
/// Regla de oro: si hay un viaje activo (`viajeActivo = true`) no se
/// interrumpe NUNCA. El aviso queda pendiente y se muestra al terminar el
/// viaje (el estado pasa a `completed`/`cancelled`).
///
/// Con el mismo esquema que la app del chofer: el aviso sale como maximo una
/// vez al dia y da 5 dias de gracia. Al sexto dia es obligatorio. En el build
/// de Play, "Actualizar ahora" abre la ficha de Google Play.
class UpdateService {
  UpdateService._();

  static final UpdateService instance = UpdateService._();

  /// Identificador que entiende el backend: `client` o `driver`.
  static const String appId = 'client';

  /// Dias de gracia desde el primer aviso antes de volverlo obligatorio.
  static const int diasGracia = 5;

  /// Preferencias del aviso: a que version corresponde, cuando se mostro por
  /// primera vez y cuando se mostro por ultima vez (AAAA-MM-DD).
  static const String _prefVersion = 'ota_apk_version';
  static const String _prefPrimera = 'ota_apk_primera';
  static const String _prefUltima = 'ota_apk_ultima';

  /// Reloj inyectable: las pruebas simulan el paso de los dias sin esperar.
  @visibleForTesting
  DateTime Function() reloj = DateTime.now;

  bool _dialogoAbierto = false;

  /// Contexto que abrio el dialogo. Se guarda para poder cerrarlo si una
  /// reconsulta dice que ya no hace falta actualizar.
  BuildContext? _dialogoContexto;

  /// `PopScope.canPop` del dialogo. Se pone en true antes de hacer `pop()`
  /// porque con `canPop: false` Flutter bloquea tambien el pop programatico.
  ValueNotifier<bool>? _puedeCerrarDialogo;

  /// Un viaje esta en curso: no se puede tapar la pantalla con el dialogo.
  bool viajeActivo = false;

  /// URL pendiente. `null` si no hace falta actualizacion forzada.
  String? _apkPendiente;

  /// Version pendiente. Si cambia, el contador de 5 dias se reinicia.
  String? _apkVersion;

  /// Parches ya intentados en esta ejecucion (evita descargas repetidas al
  /// recuperar la app o al reconsultar tras un viaje).
  final Set<String> _parchesIntentados = <String>{};

  /// Hay una actualizacion obligatoria esperando a que termine el viaje.
  bool get hayActualizacionPendiente => _apkPendiente != null;

  /// Solo para pruebas: fija la actualizacion pendiente sin consultar red.
  @visibleForTesting
  void depurarApkPendiente(String? url, {String? version}) {
    _apkPendiente = url;
    _apkVersion = version ?? url;
  }

  /// Solo para pruebas: olvida el estado del dialogo entre casos.
  @visibleForTesting
  void depurarReiniciarDialogo() {
    _consultaEnCurso = null;
    _dialogoAbierto = false;
    _dialogoContexto = null;
    _puedeCerrarDialogo = null;
    _apkVersion = null;
  }

  /// Solo para pruebas: simula que el backend dejo de pedir actualizacion.
  @visibleForTesting
  void depurarSinActualizacion() {
    _apkPendiente = null;
    _apkVersion = null;
    _cerrarDialogoSiNoHaceFalta();
  }

  /// Consulta el backend y aplica lo que corresponda.
  ///
  /// Nunca lanza: un fallo de red deja la app funcionando con la version que
  /// tiene. Se puede llamar al iniciar, al recuperar sesion y al volver del
  /// segundo plano.
  Future<void> revisar() async {
    final enCurso = _consultaEnCurso;
    if (enCurso != null) return enCurso;
    late final Future<void> nueva;
    nueva = _revisarAhora().whenComplete(() {
      if (identical(_consultaEnCurso, nueva)) _consultaEnCurso = null;
    });
    _consultaEnCurso = nueva;
    return nueva;
  }

  Future<void>? _consultaEnCurso;

  Future<void> _revisarAhora() async {
    try {
      final info = await PackageInfo.fromPlatform();
      final codigo = int.tryParse(info.buildNumber) ?? 0;
      // En Play no hay parches: la ABI no es necesaria y evitamos pedir el
      // plugin cuando no va a usarse.
      final abi = ApiConfig.playStoreBuild ? '' : await FlutterPatcher.deviceAbi;
      final parametros = <String, String>{
        'version_actual': info.version,
        'version_codigo': '$codigo',
        'app': appId,
      };
      if (abi.isNotEmpty) parametros['abi'] = abi;
      final uri = Uri.parse(
        ApiConfig.appVersion(),
      ).replace(queryParameters: parametros);
      final respuesta = await http
          .get(uri)
          .timeout(const Duration(seconds: 25));
      if (respuesta.statusCode != 200) {
        debugPrint('[OTA] /app/version respondio ${respuesta.statusCode}');
        return;
      }
      final datos = jsonDecode(respuesta.body);
      if (datos is! Map<String, dynamic>) return;

      final tipo = (datos['tipo_actualizacion'] ?? '').toString();
      final versionUltima =
          (datos['version_ultima'] ?? '').toString().trim();
      if (ApiConfig.playStoreBuild) {
        // Play prohibe descargar APKs externos. Si el backend pide un parche
        // o un APK, lo tratamos como "hay version nueva": el boton abre la
        // ficha de la tienda, que es quien instala de verdad.
        if (tipo == 'apk' || tipo == 'patch') {
          _apkPendiente = ApiConfig.appDownloadUrl;
          _apkVersion = versionUltima.isEmpty
              ? ApiConfig.appDownloadUrl
              : versionUltima;
        } else {
          _apkPendiente = null;
          _apkVersion = null;
        }
      } else {
        switch (tipo) {
          case 'patch':
            // Si venia una actualizacion pendiente de una sesion anterior y el
            // backend ya sirve un parche, el parche lo resuelve.
            _apkPendiente = null;
            _apkVersion = null;
            await _aplicarParche(datos, codigo);
          case 'apk':
            final url = (datos['url_apk'] ?? datos['url'] ?? '').toString();
            _apkPendiente = url.isEmpty ? null : url;
            _apkVersion = versionUltima.isEmpty
                ? _apkPendiente
                : versionUltima;
          default:
            _apkPendiente = null;
            _apkVersion = null;
        }
      }
      if (_apkPendiente == null) _cerrarDialogoSiNoHaceFalta();
    } catch (e) {
      // Sin red, con Render dormido o con un JSON raro: se reintenta en la
      // proxima apertura. No se molesta al usuario.
      debugPrint('[OTA] no se pudo consultar la version: $e');
    }
  }

  /// Aplica el parche en segundo plano (efecto en el proximo arranque).
  Future<void> _aplicarParche(
    Map<String, dynamic> datos,
    int codigoInstalado,
  ) async {
    final bloque = datos['patch'];
    final parche = bloque is Map<String, dynamic> ? bloque : datos;

    final version = (parche['version'] ?? datos['patch_version'] ?? '')
        .toString();
    final url = (parche['patch_url'] ?? datos['patch_url'] ?? '').toString();
    final md5 = (parche['md5'] ?? datos['patch_md5'] ?? '').toString();
    final destinoCrudo =
        parche['target_version_code'] ?? datos['target_version_code'];

    if (version.isEmpty || url.isEmpty) return;

    // Un parche solo vale para el APK base exacto con el que se compilo. Si
    // el backend se equivoca de destino, se ignora: jamas se corrompe la app.
    final destino = destinoCrudo is num
        ? destinoCrudo.toInt()
        : int.tryParse('$destinoCrudo');
    if (destino != null && destino != codigoInstalado) {
      debugPrint(
        '[OTA] parche $version es para vc=$destino, '
        'instalado vc=$codigoInstalado: ignorado',
      );
      return;
    }
    if (_parchesIntentados.contains(version)) return;
    if (await FlutterPatcher.currentVersion == version) return;

    _parchesIntentados.add(version);
    final resultado = await FlutterPatcher.applyPatch(
      PatchInfo(
        version: version,
        patchUrl: url,
        md5: md5,
        targetVersionCode: codigoInstalado,
      ),
    );
    if (resultado.ok) {
      debugPrint(
        '[OTA] parche $version instalado. '
        'Se aplicara al reabrir la app.',
      );
    } else {
      // Plan B: si el parche no se puede instalar (md5, base distinta o fallo
      // del plugin), se avisa con el APK completo que ya manda el backend
      // para esta ABI. Sin esto la app se quedaba atascada en silencio.
      final urlApk = (datos['url_apk'] ?? '').toString();
      if (urlApk.isNotEmpty) _apkPendiente = urlApk;
      debugPrint(
        '[OTA] parche $version fallo: '
        '${resultado.error?.name} ${resultado.message ?? ''} '
        '-> APK de respaldo: $urlApk',
      );
    }
  }

  /// Muestra el aviso si toca hoy y no hay viaje en curso.
  ///
  /// Sale como maximo UNA VEZ AL DIA. Los primeros [diasGracia] dias se puede
  /// aplazar con "Actualizar mas tarde"; despues el dialogo es obligatorio.
  Future<void> mostrarSiHaceFalta(BuildContext context) async {
    final url = _apkPendiente;
    if (url == null || viajeActivo || _dialogoAbierto) return;
    if (!context.mounted) return;

    final aviso = await _apuntarAvisoDeHoy(_apkVersion ?? url);
    if (aviso == null || !context.mounted) return;

    final puedeCerrar = ValueNotifier<bool>(false);
    _puedeCerrarDialogo = puedeCerrar;
    _dialogoContexto = context;
    _dialogoAbierto = true;
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        useRootNavigator: true,
        builder: (ctx) => ValueListenableBuilder<bool>(
          valueListenable: puedeCerrar,
          builder: (contextoDialogo, permitir, child) => PopScope(
            // Aplazable: el boton atras equivale a "mas tarde". Obligatorio:
            // solo se cierra si el backend deja de exigir la actualizacion.
            canPop: permitir || !aviso.obligatorio,
            child: AlertDialog(
              title: Text(
                aviso.obligatorio
                    ? 'Actualización requerida'
                    : 'Actualización disponible',
              ),
              content: Text(
                aviso.obligatorio
                    ? 'Tu versión ya no es compatible con el servicio. '
                          'Actualiza la app para seguir usando RapiTaxi. '
                          'Tus datos y tu cuenta no se pierden.'
                    : 'Hay una versión nueva con mejoras y correcciones. '
                          'Puedes actualizar ahora o más tarde. '
                          '${aviso.textoRestante}',
              ),
              actions: [
                if (!aviso.obligatorio)
                  TextButton(
                    onPressed: () {
                      puedeCerrar.value = true;
                      Navigator.of(contextoDialogo, rootNavigator: true).pop();
                    },
                    child: const Text('Actualizar más tarde'),
                  ),
                FilledButton(
                  onPressed: () => _abrirDescarga(contextoDialogo, url),
                  child: const Text('Actualizar ahora'),
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      _dialogoAbierto = false;
      _dialogoContexto = null;
      _puedeCerrarDialogo = null;
      puedeCerrar.dispose();
    }
  }

  /// Cierra el aviso si una reconsulta (`none` o `patch`) dejo sin efecto la
  /// exigencia de actualizar.
  void _cerrarDialogoSiNoHaceFalta() {
    final contexto = _dialogoContexto;
    final puedeCerrar = _puedeCerrarDialogo;
    if (!_dialogoAbierto || contexto == null || puedeCerrar == null) return;
    if (!contexto.mounted) return;

    puedeCerrar.value = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!contexto.mounted || !_dialogoAbierto) return;
      Navigator.of(contexto, rootNavigator: true).pop();
    });
  }

  static String _fecha(DateTime valor) =>
      '${valor.year.toString().padLeft(4, '0')}-'
      '${valor.month.toString().padLeft(2, '0')}-'
      '${valor.day.toString().padLeft(2, '0')}';

  static DateTime _soloFecha(DateTime valor) =>
      DateTime(valor.year, valor.month, valor.day);

  /// Anota el aviso de hoy y decide si toca mostrarlo.
  ///
  /// Devuelve `null` si ya se mostro hoy (una vez al dia). La primera vez
  /// arranca el contador de [diasGracia]; a partir del sexto dia el aviso es
  /// obligatorio. Cambiar de version reinicia el contador.
  Future<_AvisoApk?> _apuntarAvisoDeHoy(String version) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_prefVersion) != version) {
      await prefs.setString(_prefVersion, version);
      await prefs.remove(_prefPrimera);
      await prefs.remove(_prefUltima);
    }

    final hoy = _fecha(reloj());
    if (prefs.getString(_prefUltima) == hoy) return null;

    var primera = prefs.getString(_prefPrimera);
    if (primera == null || DateTime.tryParse(primera) == null) {
      primera = hoy;
      await prefs.setString(_prefPrimera, hoy);
    }
    await prefs.setString(_prefUltima, hoy);

    final inicio = _soloFecha(DateTime.parse(primera));
    final transcurridos = _soloFecha(reloj()).difference(inicio).inDays;
    final restantes = diasGracia - transcurridos;
    return _AvisoApk(restantes: restantes, obligatorio: restantes <= 0);
  }

  Future<void> _abrirDescarga(BuildContext context, String url) async {
    // En Play no se descarga APK externo: se abre la ficha de la tienda.
    final destino =
        ApiConfig.playStoreBuild ? ApiConfig.appDownloadUrl : url;
    final uri = Uri.tryParse(destino);
    if (uri == null) return;
    final abierto = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!abierto && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('No se pudo abrir la descarga. Enlace: $destino'),
        ),
      );
    }
  }
}

/// Resultado de decidir si hoy toca el aviso y si ya es obligatorio.
class _AvisoApk {
  /// Dias de gracia que quedan (0 o negativo = obligatorio).
  final int restantes;

  /// Ya vencio el plazo: sin "Actualizar mas tarde".
  final bool obligatorio;

  const _AvisoApk({required this.restantes, required this.obligatorio});

  /// Frase del contador que se muestra en el dialogo aplazable.
  String get textoRestante {
    if (obligatorio) return '';
    if (restantes == 1) {
      return 'Te queda 1 día antes de que la actualización sea obligatoria.';
    }
    return 'Te quedan $restantes días antes de que la actualización sea '
        'obligatoria.';
  }
}
