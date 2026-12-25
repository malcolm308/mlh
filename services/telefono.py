"""
Normalizacion de telefonos.

Vive aqui y no dentro de un router porque lo necesitan tres sitios que no se
pueden importar entre si: el login, el registro y el bot de Telegram. Si cada
uno tuviera su propia copia, cualquier correccion a uno dejaria a los otros dos
con el bug.

Por que normalizar: en la base el telefono se guarda tal cual lo escribio la
persona, porque `documentos.py` solo hace `.strip()`. Conviven `59295207`,
`+5359295207` y valores de relleno como `00000000`. Sin normalizar, la misma
persona se registra dos veces con el mismo numero y el indice unico no sirve de
nada, porque las dos cadenas son distintas.
"""
import re
from typing import Any, Dict, List, Optional

# Numeros de relleno que se han visto en la base. No son una persona: se
# rechazan antes de buscar o de crear nada.
TELEFONOS_DE_RELLENO = {"00000000", "11111111", "12345678", "99999999"}

# Cuba: 8 digitos. Con el pais delante son 10, y con el 0 inicial 11.
LARGO_NACIONAL = 8

# Prefijos telefonicos internacionales (codigos de pais E.164). Se usan solo
# para mostrar un numero que llega sin separador entre pais y local, por
# ejemplo "+5359295207" o "+34612345678"; nunca se inventa un pais que no este
# registrado en el numero.
PREFIJOS_PAIS = frozenset({
    "1", "7",
    "20", "27",
    "30", "31", "32", "33", "34", "36", "39",
    "40", "41", "43", "44", "45", "46", "47", "48", "49",
    "51", "52", "53", "54", "55", "56", "57", "58",
    "60", "61", "62", "63", "64", "65", "66",
    "81", "82", "84", "86",
    "90", "91", "92", "93", "94", "95", "98",
    "211", "212", "213", "216", "218",
    "220", "221", "222", "223", "224", "225", "226", "227", "228", "229",
    "230", "231", "232", "233", "234", "235", "236", "237", "238", "239",
    "240", "241", "242", "243", "244", "245", "246", "247", "248", "249",
    "250", "251", "252", "253", "254", "255", "256", "257", "258",
    "260", "261", "262", "263", "264", "265", "266", "267", "268", "269",
    "290", "291", "297", "298", "299",
    "350", "351", "352", "353", "354", "355", "356", "357", "358", "359",
    "370", "371", "372", "373", "374", "375", "376", "377", "378",
    "380", "381", "382", "383", "385", "386", "387", "389",
    "420", "421", "423",
    "500", "501", "502", "503", "504", "505", "506", "507", "508", "509",
    "590", "591", "592", "593", "594", "595", "596", "597", "598", "599",
    "670", "672", "673", "674", "675", "676", "677", "678", "679",
    "680", "681", "682", "683", "685", "686", "687", "688", "689",
    "690", "691", "692", "696",
    "850", "852", "853", "855", "856",
    "880", "886",
    "960", "961", "962", "963", "964", "965", "966", "967", "968",
    "970", "971", "972", "973", "974", "975", "976", "977",
    "992", "993", "994", "995", "996", "998",
})


def _solo_digitos(texto: Any) -> str:
    return "".join(ch for ch in str(texto or "") if ch.isdigit())


def _separar_prefijo(digitos: str) -> tuple[str, str]:
    """Parte un numero internacional sin separador en (prefijo, resto)."""
    for largo in (3, 2, 1):
        if len(digitos) > largo and digitos[:largo] in PREFIJOS_PAIS:
            return digitos[:largo], digitos[largo:]
    return "", digitos


def formato_telefono(raw: Any) -> Optional[str]:
    """Telefono para mostrar respetando el prefijo internacional registrado.

    La base guarda el numero como lo escribio cada persona (`59295207`,
    `+5359295207`, `+34 612 345 678`, `+1 305-123-4567`...). El prefijo que
    traiga el registro se conserva tal cual; solo se pone un espacio entre el
    prefijo y el resto de los digitos para leerlo comodo:

        "59295207"        -> "+53 59295207"   (local cubano sin prefijo)
        "+5359295207"     -> "+53 59295207"
        "+34 612 345 678" -> "+34 612345678"
        "+52 55 1234 5678" -> "+52 5512345678"
        "+1 305-123-4567" -> "+1 3051234567"

    Nunca se cambia un prefijo registrado por +53: el +53 solo se agrega a los
    numeros de 8 digitos que vienen sin prefijo (locales cubanos).
    """
    if raw is None:
        return None
    texto = str(raw).strip()
    if not texto:
        return None

    es_internacional = texto.startswith("+") or texto.startswith("00")
    if texto.startswith("+"):
        cuerpo = texto[1:].strip()
    elif texto.startswith("00"):
        cuerpo = texto[2:].strip()
    else:
        cuerpo = texto

    if es_internacional:
        # Si el registro separa el prefijo ("+53 59295207", "+1 (305)..."),
        # ese primer grupo es el prefijo tal cual lo escribio la persona.
        coincidencia = re.match(r"^(\d{1,3})(\D+)", cuerpo)
        if coincidencia:
            resto = _solo_digitos(cuerpo[coincidencia.end():])
            if resto:
                return "+%s %s" % (coincidencia.group(1), resto)
        digitos = _solo_digitos(cuerpo)
        if not digitos:
            return None
        if len(digitos) <= 8:
            return "+" + digitos
        prefijo, resto = _separar_prefijo(digitos)
        if not prefijo:
            return "+" + digitos
        return "+%s %s" % (prefijo, resto)

    digitos = _solo_digitos(cuerpo)
    if not digitos:
        return None
    if digitos.startswith("0") and len(digitos) > LARGO_NACIONAL:
        # Marcacion nacional con 0 delante (053 59295207): no es un prefijo.
        digitos = digitos.lstrip("0")
    if len(digitos) == LARGO_NACIONAL:
        # Local cubano sin prefijo: el +53 es el unico que se agrega.
        return "+53 %s" % digitos
    if len(digitos) > LARGO_NACIONAL:
        if digitos.startswith("53") and len(digitos) == LARGO_NACIONAL + 2:
            return "+53 %s" % digitos[2:]
        prefijo, resto = _separar_prefijo(digitos)
        if prefijo:
            return "+%s %s" % (prefijo, resto)
        return "+" + digitos
    return digitos


def telefono_whatsapp(raw: Any) -> Optional[str]:
    """Telefono en digitos internacionales para WhatsApp (`wa.me/<numero>`).

    Usa el mismo formato visible que el panel (`+53 59295207`) y quita los
    separadores: 59295207 -> 5359295207; +1 305-123-4567 -> 13051234567.
    No inventa prefijos: respeta el que traiga el registro.
    """
    visible = formato_telefono(raw)
    if not visible:
        return None
    digitos = _solo_digitos(visible)
    return digitos or None


def normalizar_telefono(raw: Any) -> str:
    """Deja solo los digitos y quita el prefijo de Cuba.

        "+53 5 9295207" -> "59295207"
        "5359295207"    -> "59295207"
        "59295207"      -> "59295207"
        "05359295207"   -> "59295207"

    El `53` solo se quita cuando el numero tiene 10 digitos, que es el largo real
    de un movil cubano con el pais delante. Asi un fijo de 8 digitos que empiece
    por 53 no se mutila.
    """
    digitos = "".join(ch for ch in str(raw or "") if ch.isdigit())
    if digitos.startswith("053") and len(digitos) == LARGO_NACIONAL + 3:
        digitos = digitos[1:]
    if digitos.startswith("53") and len(digitos) == LARGO_NACIONAL + 2:
        digitos = digitos[2:]
    return digitos


def es_telefono_valido(raw: Any) -> bool:
    """Si el numero es utilizable como identidad de una persona."""
    digitos = normalizar_telefono(raw)
    if len(digitos) < LARGO_NACIONAL:
        return False
    return digitos not in TELEFONOS_DE_RELLENO


def variantes(digitos: str) -> List[str]:
    """Como puede estar escrito ese mismo numero en la base."""
    if not digitos:
        return []
    return [digitos, "53" + digitos, "+53" + digitos, "0" + "53" + digitos,
            "53 " + digitos, "+53 " + digitos]


def buscar_por_telefono(coleccion, raw: Any, excluding_id=None) -> List[Dict[str, Any]]:
    """Todos los documentos cuyo telefono, ya normalizado, coincide.

    No se usa `find_one`: si el numero esta en dos cuentas hay que saberlo. Tres
    pasos, porque el campo esta sin normalizar:

      1. Literal sobre las formas habituales. Es el camino rapido y acierta cada
         vez mas, porque al registrar y al vincular el telefono queda normalizado.
      2. Expresion regular sobre los ultimos 8 digitos, para espacios y guiones.
      3. Barrido acotado de la coleccion, normalizando en Python.

    El paso 3 hace falta porque ninguna expresion regular puede encontrar
    `59295207` dentro de `+53 5 9295207`: los digitos estan partidos por los
    separadores y ningun patron los vuelve a juntar. La comparacion final siempre
    es sobre el valor normalizado, asi que un coincidente de mas se descarta.
    """
    digitos = normalizar_telefono(raw)
    if len(digitos) < LARGO_NACIONAL or digitos in TELEFONOS_DE_RELLENO:
        return []

    # Formas literales del input. Con el registro internacional llega el numero
    # en E.164 ("+34612345678"): `variantes` solo cubre el caso cubano, asi que
    # el valor TAL COMO SE GUARDO tiene que probarse primero, o el login de un
    # usuario extranjero acabaria en el barrido lento de overflow.
    digitos_formas = variantes(digitos)
    raw_limpio = str(raw or "").strip()
    formas = [raw_limpio] if raw_limpio and raw_limpio not in digitos_formas \
        else []
    mas_mas = "+" + digitos
    if mas_mas not in digitos_formas:
        digitos_formas.append(mas_mas)
    formas.extend(digitos_formas)

    encontrados: Dict[str, Dict[str, Any]] = {}

    for documento in coleccion.find({"numero_de_telefono": {"$in": formas}},
                                    {"password": 0}):
        encontrados[str(documento["_id"])] = documento

    if not encontrados:
        patron = re.compile(r"(^|\D)(%s)(\D|$)" % re.escape(digitos[-LARGO_NACIONAL:]))
        for documento in coleccion.find({"numero_de_telefono": patron}, {"password": 0}):
            if normalizar_telefono(documento.get("numero_de_telefono")) == digitos:
                encontrados[str(documento["_id"])] = documento

    if not encontrados:
        for documento in coleccion.find({}, {"password": 0}).limit(5000):
            if normalizar_telefono(documento.get("numero_de_telefono")) == digitos:
                encontrados[str(documento["_id"])] = documento

    if excluding_id is not None:
        for documento in list(encontrados.values()):
            if str(documento["_id"]) == str(excluding_id):
                del encontrados[str(documento["_id"])]

    return list(encontrados.values())