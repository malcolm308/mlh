import 'package:latlong2/latlong.dart';

import '../api_config.dart';
import 'api_client.dart';
import 'geocode_service.dart';

/// Direccion de calle con las dos calles que la cruzan.
///
/// El backend tiene las calles de La Habana descargadas y resuelve
/// "Calle 23 entre 11 y 12" en local. Si el backend no responde (por ejemplo
/// si la app se usa sin el servidor) se cae a [GeocodeService], que solo
/// consulta Nominatim y devuelve la calle sin las secundarias.
class Direccion {
  final String texto;
  final String? calle;
  final String? numero;
  final String? barrio;
  final String? municipio;
  final String? provincia;

  /// Las dos calles que cruzan, ya abreviadas ("11", "12").
  final List<String> entre;

  /// De donde salio: 'backend', 'nominatim' o 'cache'.
  final String origen;

  const Direccion({
    required this.texto,
    this.calle,
    this.numero,
    this.barrio,
    this.municipio,
    this.provincia,
    this.entre = const [],
    this.origen = 'backend',
  });

  bool get vacia => texto.isEmpty;

  /// true si vino con las calles secundarias.
  bool get tieneEntre => entre.length >= 2;
}

class AddressService {
  AddressService._();

  static final Map<String, Direccion> _cache = {};
  static const int _cacheMax = 300;

  /// Barrios que OSM inventa para repartos y que al pasajero no le dicen nada.
  /// Si aparecen, la direccion se acota al municipio (Guanabacoa, etc.).
  static const Set<String> _barriosIgnorados = {
    'villa', 'villa i', 'villa ii', 'villa iii', 'villa iv',
  };

  /// Correcciones barrio -> municipio cuando OSM trae el municipio mal.
  static const Map<String, String> _municipioPorBarrio = {
    'cayo hueso': 'Centro Habana',
    'villa': 'Guanabacoa',
    'villa i': 'Guanabacoa',
    'villa ii': 'Guanabacoa',
    'villa iii': 'Guanabacoa',
    'villa iv': 'Guanabacoa',
  };

  static String _normalizar(String? texto) {
    const con = 'áàäâãéèëêíìïîóòöôõúùüûñç';
    const sin = 'aaaaaeeeeiiiiooooouuuunc';
    final sb = StringBuffer();
    for (final rune in (texto ?? '').toLowerCase().runes) {
      final ch = String.fromCharCode(rune);
      final idx = con.indexOf(ch);
      sb.write(idx >= 0 ? sin[idx] : ch);
    }
    return sb
        .toString()
        .replaceAll(RegExp(r'[^a-z0-9 ]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  /// Acota "calle, barrio, municipio, provincia, pais" hasta el barrio (o el
  /// municipio si no hay barrio) y agrega la provincia al final.
  ///
  /// El backend ya devuelve el texto acotado, pero se recorta tambien aqui
  /// para que una version vieja del servidor no muestre la cadena completa.
  static String _acotar(String texto, String? barrio, String? municipio,
      [String? provincia]) {
    final partes = texto
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (partes.isEmpty) return texto;

    final b = _normalizar(barrio);
    final m = _normalizar(municipio);
    final usarBarrio = b.isNotEmpty && !_barriosIgnorados.contains(b);
    if (usarBarrio) {
      final i = partes.indexWhere((p) => _normalizar(p) == b);
      if (i >= 0) {
        return _conProvincia(partes.sublist(0, i + 1).join(', '), provincia);
      }
      // El texto no traia el barrio: se inserta antes del municipio.
      final corte = m.isEmpty
          ? -1
          : partes.indexWhere((p) => _normalizar(p) == m);
      final conBarrio = corte >= 0
          ? [...partes.sublist(0, corte), barrio!.trim()]
          : [...partes, barrio!.trim()];
      return _conProvincia(conBarrio.join(', '), provincia);
    }

    // Base: todo lo anterior al barrio o al municipio viejos.
    final base = <String>[];
    for (final p in partes) {
      final np = _normalizar(p);
      if ((b.isNotEmpty && np == b) || (m.isNotEmpty && np == m)) break;
      base.add(p);
    }

    final destino = _municipioPorBarrio[b] ?? municipio?.trim();
    if (destino != null &&
        destino.isNotEmpty &&
        _normalizar(destino) != b) {
      return _conProvincia([...base, destino].join(', '), provincia);
    }

    // Ultimo recurso: quitar provincia/pais.
    final limpio = List<String>.from(partes);
    while (limpio.length > 1) {
      final u = _normalizar(limpio.last);
      if (u == 'cuba' || u == 'la habana' || u == 'havana') {
        limpio.removeLast();
      } else {
        break;
      }
    }
    return _conProvincia(limpio.join(', '), provincia);
  }

  /// Agrega la provincia al final sin duplicarla si ya esta.
  static String _conProvincia(String texto, String? provincia) {
    final p = (provincia ?? '').trim();
    if (p.isEmpty || texto.isEmpty) return texto;
    final partes = texto
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (partes.isEmpty) return texto;
    if (_normalizar(partes.last) == _normalizar(p)) return texto;
    return '${partes.join(', ')}, $p';
  }

  static String _clave(LatLng p) =>
      '${p.latitude.toStringAsFixed(5)},${p.longitude.toStringAsFixed(5)}';

  /// Direccion del punto, esperando lo que se pueda.
  ///
  /// No se descarta por caer fuera del area de tiles: el backend responde con
  /// MapTiler/Nominatim en el resto del pais y, si aun asi no hay calle, el
  /// llamador usa su texto de respaldo. Antes un punto fuera de La Habana
  /// devolvia vacio y el panel mostraba siempre "Ubicacion seleccionada".
  static Future<Direccion> de(LatLng p) async {
    final guardada = _cache[_clave(p)];
    if (guardada != null) return guardada;

    final d = await _delBackend(p) ?? await _deNominatim(p);
    if (_cache.length > _cacheMax) _cache.clear();
    _cache[_clave(p)] = d;
    return d;
  }

  /// Pide la direccion al backend, que ya sabe las calles que cruzan.
  static Future<Direccion?> _delBackend(LatLng p) async {
    final url =
        '${ApiConfig.baseUrl}/geo/direccion'
        '?lat=${p.latitude}&lon=${p.longitude}';
    try {
      // ApiClient usa 15 s de timeout: mientras el backend esta importando
      // calles puede tener que preguntar a Overpass, y ese camino tarda. Con
      // el import completo esto no pasa y responde en un par de segundos.
      final j = await ApiClient.get(url);
      final barrio = j['barrio']?.toString();
      final municipio = j['municipio']?.toString();
      final provincia = j['provincia']?.toString();
      final texto = _acotar(
          (j['texto'] ?? '').toString(), barrio, municipio, provincia);
      if (texto.isEmpty) return null;
      return Direccion(
        texto: texto,
        calle: j['calle']?.toString(),
        numero: j['numero']?.toString(),
        barrio: barrio,
        municipio: municipio,
        provincia: provincia,
        entre: ((j['entre'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
        origen: (j['origen'] ?? 'backend').toString(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Respaldo: Nominatim desde el telefono (calle, sin las secundarias).
  static Future<Direccion> _deNominatim(LatLng p) async {
    final addr = await GeocodeService.reverse(p);
    if (addr == null || addr.texto.isEmpty) {
      return const Direccion(texto: '', origen: 'nominatim');
    }
    return Direccion(
      texto: _acotar(addr.texto, null, null, addr.provincia),
      provincia: addr.provincia,
      origen: 'nominatim',
    );
  }
}
