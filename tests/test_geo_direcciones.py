"""Formato de la direccion inversa: barrio correcto y municipio de respaldo."""
import unittest

from routers.geo import (
    _arma_texto,
    _barrio_mostrable,
    _municipio_nominatim,
    _provincia_contextos,
    _provincia_nominatim,
)


class TestArmaTexto(unittest.TestCase):
    def test_termina_en_el_barrio_y_no_repite_municipio(self):
        texto = _arma_texto(
            "Calle 23", None, ["11", "12"], "Vedado",
            "Plaza de la Revolucion")
        self.assertEqual(texto, "Calle 23 entre 11 y 12, Vedado")
        self.assertNotIn("Plaza de la Revolucion", texto)

    def test_sin_barrio_termina_en_el_municipio(self):
        texto = _arma_texto(
            "Calle 23", None, ["11", "12"], None, "Plaza de la Revolucion")
        self.assertEqual(
            texto, "Calle 23 entre 11 y 12, Plaza de la Revolucion")

    def test_villa_i_se_ignora_y_se_usa_guanabacoa(self):
        self.assertIsNone(_barrio_mostrable("Villa I"))
        texto = _arma_texto("Calle 10", None, [], "Villa II", "Guanabacoa")
        self.assertEqual(texto, "Calle 10, Guanabacoa")

    def test_barrio_repetido_en_la_calle_no_se_duplica(self):
        texto = _arma_texto("Centro Habana", None, [], "Centro Habana",
                            "Centro Habana")
        self.assertEqual(texto, "Centro Habana")


class TestMunicipioNominatim(unittest.TestCase):
    def _addr(self, **extra):
        base = {"city": "La Habana", "ISO3166-2-lvl4": "CU-03",
                "country": "Cuba"}
        base.update(extra)
        return base

    def test_cayo_hueso_pertenece_a_centro_habana(self):
        # OSM trae municipality=Diez de Octubre, que es incorrecto.
        addr = self._addr(
            suburb="Cayo Hueso",
            neighbourhood="Cayo Hueso",
            city_district="Centro Habana",
            municipality="Diez de Octubre",
        )
        self.assertEqual(_municipio_nominatim(addr), "Centro Habana")

    def test_villa_i_pertenece_a_guanabacoa(self):
        addr = self._addr(
            suburb="Villa I",
            neighbourhood="Cruz Verde",
            town="Guanabacoa",
            municipality="Habana del Este",
        )
        self.assertEqual(_municipio_nominatim(addr), "Guanabacoa")

    def test_marianao_se_toma_del_suburb_cuando_municipality_esta_mal(self):
        addr = self._addr(
            suburb="Marianao",
            neighbourhood="Los Quemados",
            municipality="Diez de Octubre",
        )
        self.assertEqual(_municipio_nominatim(addr), "Marianao")

    def test_vedado_usa_el_municipality_correcto(self):
        addr = self._addr(
            suburb="Vedado",
            municipality="Plaza de la Revolucion",
        )
        self.assertEqual(
            _municipio_nominatim(addr), "Plaza de la Revolucion")

    def test_fuera_de_la_habana_mantiene_la_prioridad_anterior(self):
        addr = {
            "city": "Santiago de Cuba",
            "municipality": "Santiago de Cuba",
            "town": "Algun Pueblo",
            "country": "Cuba",
        }
        self.assertEqual(_municipio_nominatim(addr), "Santiago de Cuba")


class TestProvinciaNominatim(unittest.TestCase):
    def test_la_habana_sin_state_usa_el_iso(self):
        # Nominatim deja `state` vacio en La Habana.
        self.assertEqual(
            _provincia_nominatim({"ISO3166-2-lvl4": "CU-03",
                                  "country": "Cuba"}),
            "La Habana")

    def test_artemisa_usa_el_iso(self):
        self.assertEqual(
            _provincia_nominatim({"state": "Artemisa",
                                  "ISO3166-2-lvl4": "CU-15"}),
            "Artemisa")

    def test_santiago_sin_state_usa_el_iso(self):
        self.assertEqual(
            _provincia_nominatim({"ISO3166-2-lvl4": "CU-13"}),
            "Santiago de Cuba")

    def test_fuera_de_cuba_cae_al_state(self):
        self.assertEqual(
            _provincia_nominatim({"state": "Florida",
                                  "ISO3166-2-lvl4": "US-FL"}),
            "Florida")

    def test_sin_datos_no_inventa_provincia(self):
        self.assertIsNone(_provincia_nominatim({}))


class TestProvinciaMapTiler(unittest.TestCase):
    def test_usa_el_contexto_etiquetado_como_provincia(self):
        ctx = [
            {"kind": "place", "text": "Centro Habana",
             "place_designation": "municipality"},
            {"kind": "place", "text": "La Habana",
             "place_designation": "province"},
        ]
        self.assertEqual(_provincia_contextos(ctx), "La Habana")

    def test_reconoce_la_provincia_por_el_texto(self):
        ctx = [
            {"kind": "place", "text": "Guanabacoa"},
            {"kind": "place", "text": "Artemisa"},
        ]
        self.assertEqual(_provincia_contextos(ctx), "Artemisa")

    def test_sin_contexto_no_inventa_provincia(self):
        self.assertIsNone(_provincia_contextos([]))


if __name__ == "__main__":
    unittest.main()
