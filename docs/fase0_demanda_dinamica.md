# Fase 0 — Demanda dinámica por municipio (La Habana)

**Estado: IMPLEMENTADO (1.0.58).** Resumen de lo aplicado:

- Backend: migracion `0006_zone_surges.sql` (tabla `zone_surges` + historial +
  columnas `surge_*` en `trips`), carga de los 15 municipios con
  `scripts/cargar_zonas_habana.py` (fuente `static/zonas_habana_raw.geojson`),
  router `routers/surge.py` (`GET /demand/zones` para la app test y
  `/admin/surge/...` para el panel) y servicio `services/surge_zonas.py`.
  Multiplicador aplicado SOLO en `base_fare` dentro de `_price_breakdown`;
  congelado en `create_trip` (`surge_multiplier_applied`, `surge_zone_id`,
  `surge_locked_at`) y reutilizado por `complete_trip` (nunca se recalcula).
- Rango del multiplicador: **0.50 a 1.50, paso 0.01** (el suelo de 0.50 lo
  decidio el administrador despues del informe). El modo automatico mapea
  `score` a `0.50 + 1.00 x score`; las zonas manuales conservan su valor.
- App chofer test (`--dart-define=CHOFER_PRUEBA=true`, mismo proyecto
  `taxi_driver`): capa de calor + etiquetas por municipio en
  `navigation_map_view.dart` (source GeoJSON + fill + symbol, debajo de ruta y
  marcadores), interruptor debajo del TopBar (`driver_home_screen.dart`,
  persistente, apagado por defecto, oculto y la capa borrada con viaje
  activo), FAB de modo navegacion (ON por defecto: camara sigue al chofer con
  zoom 19; OFF libera zoom y arrastre) y chip con el multiplicador congelado
  en la tarjeta de oferta y el detalle del viaje.
- Panel: pestana "Multiplicadores por zona" (`web_admin/tabs/multiplicadores.py`)
  con los 15 municipios, edicion manual (0.50-1.50), cambio de modo por zona,
  metricas de choferes/carreras, historial y boton de recalcular.
- Ajuste de calle (map matching): en `map_matching_service.dart` el cambio de
  arista en un cruce se confirma tambien con la REGLA DE CRUCE
  (`posteriorConfirmacionCruce = 0.45`): si el coche ya salio del nodo hacia
  la arista conectada, va en marcha y el GPS no declara precision mala, el
  cambio se acepta aunque el posterior sea bajo o la decision ambigua. Antes
  el gate estricto (0.8 y sin ambiguo) mantenia la arista previa 3 fixes
  despues de que el coche ya habia girado.

---

## A. Diagnóstico previo: map-matching / ajuste a calle en app chofer

**Síntoma:** en maniobras rápidas en intersecciones el marcador no se ajusta de todo a la
calle y al moverse parece estar fuera de la vía.

**Arquitectura actual**

- La decisión lógica de calle/arista/progreso vive en
  `frontend/taxi_driver/lib/services/trace_matcher.dart` (HMM/Viterbi: `DecisorTraza`,
  `MatchTraza`, `_cand`, `_transicion`, `_candidatas`).
- El marcador visible NO lo mueve el matcher: lo mueve
  `frontend/taxi_driver/lib/services/cinematica_visual.dart` (`CinematicaVisual.aplicarMedicion`,
  `avanzar`, `_cruzaNodo`, `_extraM`, `modoPose`).
- El servicio que conecta GPS → filtro → matcher → cinemática es
  `frontend/taxi_driver/lib/services/navigation_mode_service.dart`
  (`_aplicarCinematica`, `_calcularPosicionAnclada`, `_recalcularObjetivo`).

**Evidencia de trazas previas**

- En cruces se ve:
  - `MATCH matcher=grafo geom=2/89m d=27.9 sigma=48.0/48.0 rumboGps=? rumboImu=? giroImu=no precisionMala=si posterior=0.24 congelado=si`
  - `motivo=cruce ambiguo: se mantiene la arista previa`
- Esto indica tres condiciones a la vez:
  1. GPS con precisión mala (`sigma=48 m`), posiblemente en un cruce con reflexión/multipath.
  2. Sin rumbo GPS ni rumbo IMU utilizable en ese instante.
  3. Posterior bajo (`0.24`) y arista ambigua; el matcher decide conservar la arista previa
     por diseño, para no cambiar a ciegas.

**Dónde aparece el desajuste visual**

1. `trace_matcher.dart` calcula:
   ```dart
   final ambiguo = p2 >= 0.25 || pElegida < 0.55;
   ```
   Con posterior `0.24` y candidata alternativa cercana, el servicio mantiene la arista
   anterior. En una maniobra rápida eso significa que la lógica sigue en la calle vieja
   mientras el coche ya giró.
2. `CinematicaVisual.lateralMaximoM = 3.0` acota el lateral dibujado a ±3 m. Si el GPS
   real está a 27.9 m de la arista mantenida, el marcador se dibuja a 3 m de esa arista,
   no donde está el coche real. Ese clamp es lo que evita dibujar en la acera/manzana,
   pero también genera la sensación de “no está del todo en la calle”.
3. En cruces, si la arista nueva no se confirma rápido, `CinematicaVisual` entra en
   `modoPose=cruce` y avanza con el vector velocidad/rumbo del último fix hasta que
   llegue la nueva geometría. Con rumbo pobre, esa extrapolación puede seguir la dirección
   de la calle anterior en vez de la nueva curva del cruce.

**Diagnóstico resultante**

No es un problema de la cámara ni del zoom. Es una interacción de:

- matcher con datos degradados en intersección (posterior bajo y ambiguo);
- retención de arista previa por diseño;
- pose visual acotada lateralmente a 3 m respecto de la geometría mantenida.

**Causa probable y primer ajuste recomendado**

- Usar el matching de **ruta** como prioridad en viaje cuando el matching de grafo dé
  posterior bajo/ambiguo. La ruta ya sabe que el coche va a girar y no depende de la red
  local incompleta.
- Si la ruta actual incluye el giro y el matcher de ruta da una arista siguiente
  conectada, preferir `modo=ruta` temporalmente en lugar de mantener la arista del grafo.
- No tocar la cámara ni el pose visual hasta confirmar con una traza nueva:
  `[NAV] cinem ... modoPose=... arista=... calle=... posterior=...`.

Este ajuste debe ir a la app chofer real y test, porque el matching es común. El requisito
 dice que en esta fase la app real no se toca, así que lo correcto es **documentarlo y
 aplicar el fix después de confirmación**, o aplicarlo con flag solo en test si se puede
 separar el build.

---

## B. Aclaración sobre `app-chofer-test`

En el repositorio **no existe hoy un proyecto llamado `app-chofer-test`**. Existe:

- app chofer real: `frontend/taxi_driver`, paquete `com.taxirapid.driver`;
- app chofer DEV/test: misma base de código, compilada con
  `scripts/compilar_apks_dev.ps1` y `RAPITAXI_DEV=true`, paquete
  `com.taxirapid.driver.dev`.

Para respetar “la app real no se toca”, hay dos opciones:

1. Crear un proyecto real `frontend/taxi_driver_test` (más limpio, pero duplica código).
2. Usar la base `frontend/taxi_driver` con un flag de build tipo
   `CHOFER_PRUEBA=true`, igual que ya existe en cliente con `CLIENTE_PRUEBA=true`,
   y gatear toda la UI nueva detrás de ese flag. El APK real seguiría compilado sin
   el flag y no llevaría la UI.

Recomendación: usar el flag `CHOFER_PRUEBA=true` para el build test. Es menos duplicación
y respeta el requisito visual.

---

## C. Inventario — mapa y SDK en app chofer test

### SDK

- SDK de mapa: **MapLibre GL**, paquete `maplibre_gl`.
- Versión exacta: `0.27.1`
  (`frontend/taxi_driver/pubspec.yaml:41`,
  `frontend/taxi_driver/pubspec.lock:499-506`).

### Widget del mapa

- Widget contenedor: `NavigationMapView`
  (`frontend/taxi_driver/lib/widgets/navigation_map_view.dart:31`).
- Instancia del mapa: `MapLibreMap` en
  `navigation_map_view.dart:1239-1287`.
- Estilo: `ApiConfig.mapStyleUrl` / `mapStyleUrlOverride`
  (`frontend/taxi_driver/lib/api_config.dart:69-92`).

### Zoom

- Configuración actual:
  - `ApiConfig.defaultZoom = 19`
  - `ApiConfig.minZoom = 10`
  - `ApiConfig.maxZoom = 22`
  - `ApiConfig.zoomIdle = 19`
  - `ApiConfig.zoomRecogida = 19`
  - `ApiConfig.zoomEsperando = 19`
  - `ApiConfig.zoomTraslado = 19`
  - `ApiConfig.zoomSueloNavegacion = 19`
  - `ApiConfig.zoomTechoNavegacion = 19`
  - `ApiConfig.zoomRecentrar = 19`
  - `ApiConfig.zoomPorDistancia(...) => 19`
  (`frontend/taxi_driver/lib/api_config.dart:153-207`, `477-500`).
- El `MapLibreMap` establece:
  ```dart
  minMaxZoomPreference: MinMaxZoomPreference(
    ApiConfig.minZoom.toDouble(),
    ApiConfig.maxZoom.toDouble(),
  )
  ```
  en `navigation_map_view.dart:1265-1278`.
- La cámara se aplica con `moveCamera` en
  `NavigationMapView._aplicarCamara()` (`navigation_map_view.dart:350-394`).

### Seguimiento de cámara

- Servicio de navegación:
  `NavigationModeService`
  (`frontend/taxi_driver/lib/services/navigation_mode_service.dart`).
- Modo libre:
  `frontend/taxi_driver/lib/services/camara_libre.dart`
  (`CamaraLibre.zoomParaVelocidad(...) => ApiConfig.zoomIdle`).
- `NavigationModeService.recentrar()` fuerza tilt/zoom
  (`navigation_mode_service.dart:619-633`).
- El mapa recibe `center`, `zoom`, `tilt`, `bearing` desde la pantalla
  (`driver_home_screen.dart:3657-3665`) y los aplica el widget.

### Capas / overlays actuales

En `navigation_map_view.dart` hay fuentes/layers GeoJSON para:

- disco/fondo del vehículo;
- borde blanco del vehículo;
- flecha azul del vehículo;
- ruta y halo/route line.

Orden aproximado:

1. mapa base / estilo;
2. halo y línea de ruta;
3. fondo blanco del vehículo;
4. borde del vehículo;
5. flecha azul del vehículo.

La capa de demanda debería ir después del mapa base y antes de la ruta/vehicle layers.

### Gestos

- El código no bloquea gestos manualmente.
- `myLocationEnabled: false`,
  `myLocationTrackingMode: MyLocationTrackingMode.none`,
  `trackCameraPosition: false`
  (`navigation_map_view.dart:1279-1286`).
- Los gestos nativos de MapLibre están habilitados por defecto; por eso puede hacer zoom
  manual aunque el servicio luego reajuste la cámara a 19.

### Botones/toggles existentes sobre el mapa

- GPS flotante con viaje:
  `driver_home_screen.dart:3738-3759` (`Positioned`, `top: MediaQuery.padding.top + 24`,
  `right: 8`, `_circularButton(...)`).
- `LocationFab` sin viaje:
  `driver_home_screen.dart:3818-3828`
  (`Positioned(right: 16, bottom: 200, child: LocationFab(...))`).
- Barra superior:
  `driver_home_screen.dart:3775-3787`
  (`Positioned(top: MediaQuery.padding.top + 8, left: 16, right: 16, child: TopBar(...))`).
- Overlay de red:
  `driver_home_screen.dart:3865-3874`.

No existe hoy un toggle de capa de demanda.

### Posición para el nuevo interruptor

La barra superior está en:

```dart
Positioned(
  top: MediaQuery.of(context).padding.top + 8,
  left: 16,
  right: 16,
  child: TopBar(...),
)
```

El nuevo interruptor debe ir justo debajo, recomendado:

```dart
Positioned(
  top: MediaQuery.of(context).padding.top + 72,
  left: 16,
  right: 16,
  child: DemandaZonasSwitch(...),
)
```

El valor exacto puede ajustarse a la altura real del `TopBar`, pero no debe solaparse con
el GPS flotante (top + 24, right 8) ni con el `LocationFab`.

---

## D. Inventario — precio y tarifa

### Función principal

- `routers/Solicitud_de_viajes_v4.py:985`
  ```python
  def _price_breakdown(distance_km, vehicle_type, pickup_lat=None, pickup_lng=None,
                       dropoff_lat=None, dropoff_lng=None) -> dict
  ```
- Fórmula documentada:
  ```python
  Precio_Final =
      Tarifa_Base
      + Distancia_Km * Precio_Km_Aplicable * Coeficiente_Distancia
      + Tiempo_Total_Minutos * Precio_Por_Minuto
  ```

### Precio base y precio por km

- Las tarifas base/vigentes vienen de:
  - `get_tariff(vehicle_type)` (`routers/tariffs.py`, tabla `tariffs`);
  - `get_applicable_time_rule(...)` para reglas horarias;
  - `leer_promocion()` para ajustes globales.

Campos usados por `_price_breakdown`:

- `base_fare`;
- `price_per_km`;
- `price_per_minute`.

En la tabla `promociones` existen también campos de zona especial:

- `precio_km_zona_basico`;
- `precio_km_zona_confort`;
- `precio_km_zona_triciclo`;
- `precio_km_zona_moto`;
- `zona_especial_activa`;
- `zona_especial_coords`.

Ver `routers/promociones.py:188-206` y `280-342`.

### Tipos de vehículo actuales

- `basico`
- `confort`
- `triciclo`
- `moto`

Constantes/normalización:

- `services/tipo_vehiculo.py`
  (`TIPOS_CONOCIDOS`, `normalizar_tipo_vehiculo`, `resolver_tipo_vehiculo`).
- También aparecen en `routers/vehiculos.py` y en el panel (`web_admin/tabs/configuracion.py`).

### Coeficientes y resto de la fórmula

- Coeficiente por distancia:
  `routers/promociones.py:449`
  ```python
  def coeficiente_por_distancia(distancia_km, promo)
  ```
  Tramos: corto, medio, largo.
- Descuentos de promo/referido/primer viaje:
  `routers/Solicitud_de_viajes_v4.py:1112`
  ```python
  def calcular_descuentos_cotizacion(precio, cliente_doc, promo)
  ```
- Cotizaciones por tipo:
  `routers/Solicitud_de_viajes_v4.py:1569`
  ```python
  def estimate_trip_price(...)
  ```
  y `:1613`
  ```python
  def estimate_all_vehicles(...)
  ```
- Creación del viaje:
  `routers/Solicitud_de_viajes_v4.py:1735`
  ```python
  def create_trip(...)
  ```
- Cierre/cálculo definitivo:
  `routers/Solicitud_de_viajes_v4.py:2116`
  ```python
  def complete_trip(...)
  ```
- Pago mixto:
  `routers/Solicitud_de_viajes_v4.py:1342`
  ```python
  def calcular_pago_mixto(...)
  ```
- Reparto:
  `routers/Solicitud_de_viajes_v4.py:1407`
  ```python
  def _calcular_reparto_viaje(...)
  ```

### Zonas existentes

- Sí existe infraestructura de zonas con **PostGIS**:
  - migración `migrations/0002_zones_postgis.sql`;
  - tabla `zones` con:
    - `code`, `name`, `active`;
    - `geom geography(MultiPolygon, 4326)`;
    - `precio_km_zona_basico`, `precio_km_zona_confort`,
      `precio_km_zona_triciclo`, `precio_km_zona_moto`;
    - `properties JSONB`, `source`, `created_at`, `updated_at`.
  - índice GiST `idx_zones_geom`.
- Resolución actual por punto:
  - `routers/Solicitud_de_viajes_v4.py:138`
    ```python
    def _buscar_zona_postgis(lat, lng)
    ```
    con `ST_Contains(geom::geometry, ST_SetSRID(ST_MakePoint(lat? — ver orden), 4326))`.
  - `routers/Solicitud_de_viajes_v4.py:176`
    ```python
    def _punto_en_zona_especial(lat, lng, promo=None)
    ```
  - `routers/Solicitud_de_viajes_v4.py:188`
    ```python
    def _zona_especial_precio(...)
    ```
- Endpoint admin de zonas:
  - `routers/admin_panel.py:1421`
    ```python
    @router.get("/zones")
    async def zonas(...)
    ```
  - `routers/admin_panel.py:1465`
    ```python
    @router.put("/zones/{code}/active")
    async def activar_zona(...)
    ```

La tabla `zones` hoy contiene la zona especial de aeropuerto. Los 15 municipios no están
cargados como zonas con multiplicador.

### Persistencia del viaje

Tabla PostgreSQL `trips`. Campos relevantes existentes:

- `trip_id`;
- `client_id`, `driver_id`;
- `status`;
- `request_location`, `pickup_location`, `dropoff_location`
  (`geography(Point,4326)`);
- `vehicle_type`;
- `precio_estimado`, `total_fare`, `base_fare`, `distance_fare`, `time_fare`;
- `distance_km`, `duration_secs`;
- `payment_method`, `currency`, `tip`;
- `requested_at`, `started_at`, `completed_at`;
- `comision_nominal`, `comision_cobrada`, `comision_billetera`;
- `monto_cobrado`, `saldo_promocional_usado`, `efectivo_cliente`;
- `bono_chofer_campana`, `campana_promocional`;
- snapshot inmutable `fare_snapshot JSONB` y `monto_cents BIGINT`
  (`migrations/0001_wallet_core.sql:99-115`).

No existen hoy: `surge_multiplier_applied`, `surge_zone_id`, `surge_locked_at`.

---

## E. Inventario — ciclo de vida del viaje

### Estados

En `migrations/0001_wallet_core.sql:76-92`, `trips.status` admite:

- `requested`
- `accepted`
- `driver_on_the_way`
- `driver_arrived`
- `in_progress`
- `completed`
- `cancelled`
- `expired`

En la app chofer, los estados activos usados son los mismos.

### Detección de viaje activo en app

- Estado de la pantalla:
  `TripOffer? _activeTrip` en `_DriverHomeScreenState`
  (`frontend/taxi_driver/lib/screens/driver_home_screen.dart`).
- Restauración al abrir:
  `_restaurarViajeActivo()`
  (`driver_home_screen.dart`).
- Oferta aceptada:
  `_acceptOffer(...)`
  y aceptación backend en
  `routers/Solicitud_de_viajes_v4.py:5046`
  ```python
  @router.post("/trips/{trip_id}/accept")
  async def api_accept_trip(...)
  ```

### Eventos al crear/solicitar

- Creación:
  `routers/Solicitud_de_viajes_v4.py:4371`
  ```python
  @router.post("/trips")
  async def api_create_trip(...)
  ```
- Al crear, se llama a `create_trip(...)` y luego a:
  `offer_trip_to_nearby_drivers(...)`
  en `routers/Solicitud_de_viajes_v4.py:3968`.
- Oferta push:
  canal `driver:{driver_id}:offers`, evento `trip_offer`.
- Reintentos con radio creciente:
  `_retry_offer_trip(...)` en `routers/Solicitud_de_viajes_v4.py:4523`
  (3 km → 5.5 km → 8 km).

---

## F. Inventario — comunicación backend

### REST

- Backend FastAPI: `main_v2.py`.
- Routers incluidos en `main_v2.py:289-332`.
- Endpoints relevantes:
  - `POST /trips`
  - `GET /trips/requested-nearby`
  - `GET /trips/{trip_id}`
  - `POST /trips/{trip_id}/accept`
  - `POST /trips/{trip_id}/decline`
  - `PATCH /trips/{trip_id}/status`
  - `POST /drivers/{id}/status`
  - `POST /drivers/{id}/location`
  - `POST /api/routing/recalculate`
  - `POST /api/routing/navegacion`
  - `POST /api/routing/match`
  - `GET /admin/zones`
  - `PUT /admin/zones/{code}/active`

### WebSocket

- WebSocket chofer:
  `routers/tiempo_real.py`
  ```python
  @router.websocket("/ws/{rol}/{user_id}")
  async def ws_tiempo_real(...)
  ```
- Canales Redis/Garnet:
  - `driver:{driver_id}:offers`
  - `trip:{trip_id}:events`
  - `ws:{rol}:{user_id}`
- Publicación:
  `routers/Solicitud_de_viajes_v4.py:3748`
  ```python
  async def publish_trip_event(...)
  ```

### Modelo de errores

- La app usa `ApiClient._errorLegible(...)`
  (`frontend/taxi_driver/lib/services/api_client.dart:189`).
- Backend usa `HTTPException` con `detail`.

### Geolocalización

- Custom GPS nativo:
  `MainActivity.kt` (`taxirapid/location`);
- Dart wrapper:
  `frontend/taxi_driver/lib/services/location_service.dart`;
- Filtro GPS:
  `frontend/taxi_driver/lib/services/filtro_gps.dart`
  (Kalman, `_ruidoProcesoM2PorSegundo = 800`);
- Heading:
  `heading_provider.dart`, `gyro_source.dart`;
- Reporte al backend:
  `POST /drivers/{id}/location`
  y desde 1.0.57 también el servicio en primer plano
  (`ofertas_background_service.dart`).

Formato interno: `LatLng(lat, lng)`; backend usa `lat`/`lng` JSON y Postgres geografía.

---

## G. Inventario — estado/UI

### Estado en app chofer test

- No usa Provider/Riverpod/Bloc. El estado está en `StatefulWidget`
  `_DriverHomeScreenState` y en servicios `ChangeNotifier`:
  - `NavigationModeService`;
  - `RouteRecalculationService`;
  - `AsistenteRutaService`;
  - `OfertasBackgroundService`.
- Refresco de mapa:
  `ValueNotifier<int> _mapTick`
  y `ListenableBuilder` en `driver_home_screen.dart:3657-3665`.

### Notificaciones y posición UI

- Barra superior con campana:
  `TopBar`
  en `driver_home_screen.dart:3775-3787`.
- Pantalla de notificaciones:
  `frontend/taxi_driver/lib/notifications/notifications_screen.dart`.
- Overlay de estado de red:
  `EstadoFlotanteOverlay`
  en `driver_home_screen.dart:3760-3770`.
- Overlay de GPS:
  `driver_home_screen.dart:3738-3759`.
- `LocationFab`:
  `driver_home_screen.dart:3818-3828`.

Para el toggle debajo de notificaciones: `Positioned(top: padding.top + 72,
left: 16, right: 16)`.

### Panel admin

- Stack: **Streamlit**, no React/Next.
- App:
  `web_admin/app.py`;
  pestañas en `web_admin/tabs/*`.
- Navegación:
  `TABS_BASE`, `TABS_POR_ROL`, `TAB_SLUGS`, `GRUPOS_NAV`
  (`web_admin/app.py:45-120`).
- Endpoint client:
  `web_admin/api_client.py` (`ApiClient`).
- Pestaña de zonas existente:
  `web_admin/tabs/configuracion.py:372`
  (`_zonas(api)`).
- Pestaña de marketing:
  `web_admin/tabs/configuracion.py`,
  `web_admin/tabs/campana.py`.

Nuevo apartado recomendado:

- Nueva pestaña `web_admin/tabs/multiplicadores.py`;
- añadir en `TABS_BASE` como
  `("Multiplicadores por zona", multiplicadores.render)`;
- slug `multiplicadores`;
- grupo “Marketing y sistema” o una entrada dedicada en “Reglas de la plataforma”.

### Paleta de app chofer

- Tema global:
  `frontend/taxi_driver/lib/theme/app_theme.dart`.
- `AppColors.acento = 0xFFFFD100`
- `AppColors.tinta = 0xFF1C1E21`
- `AppColors.panel = 0xF2FFFFFF`
- `AppColors.error = 0xFFB3261E`

La capa de demanda usará el rojo de demanda: `0xFFFF0000` con alpha variable.

---

## H. Datos para modo automático

### Choferes activos y cercanos

Ya existe:

- Redis/Garnet:
  `drivers:geo`;
  actualizado por `POST /drivers/{id}/location`
  en `routers/Solicitud_de_viajes_v4.py:3716`.
- Consulta actual:
  `routers/Solicitud_de_viajes_v4.py:3718`
  ```python
  async def get_nearby_drivers(lon, lat, radius_km=3.0)
  ```
- Mapa admin:
  `routers/admin_panel.py:1010`
  ```python
  @router.get("/drivers/live")
  ```
  usando:
  - `driver:pos:{id}` TTL 120 s;
  - `driver:status:{id}`;
  - `driver:bearing:{id}`.

No existe hoy una tabla Postgres de posiciones de choferes; la posición activa vive en Redis.

### Carreras por zona

Sí se puede calcular con PostGIS/Postgres:

- tabla `trips`;
- campo `request_location::geometry` o `pickup_location::geometry`;
- `requested_at`, `started_at`, `completed_at`;
- `vehicle_type`.

Aggregación actual de analytics:

- `routers/admin_panel.py:1224` usa `zones` con `ST_Contains(...)`.
- `routers/admin_panel.py:1359-1365` une `trips` con `zones`.

Se puede implementar el conteo con una query tipo:

```sql
SELECT z.code, COUNT(t.trip_id)
FROM trips t
JOIN zones z
  ON ST_Contains(z.geom::geometry, t.request_location::geometry)
WHERE z.code IN (...)
  AND t.status IN ('requested','accepted','driver_on_the_way',
                   'driver_arrived','in_progress')
  AND t.requested_at > NOW() - INTERVAL '60 minutes'
GROUP BY z.code
```

Para choferes por zona, como la posición está en Redis, se puede:

1. leer posiciones desde Redis/Garnet;
2. resolver punto-en-municipio con la misma tabla `zones` PostGIS;
3. o cachear el resultado por `zone_id` en Mongo/Postgres.

---

## I. Riesgos y dependencias

### Archivos que tocará la implementación

Backend:

- `routers/Solicitud_de_viajes_v4.py`
- `routers/promociones.py` o nuevo `routers/surge.py`
- migración nueva Postgres para `zone_surges`
- `main_v2.py`
- `routers/admin_panel.py` o nuevo router admin
- `app_init.py` si la app test necesita zonas
- `static/` si se publica GeoJSON

App chofer test:

- `frontend/taxi_driver/lib/api_config.dart`
- `frontend/taxi_driver/lib/screens/driver_home_screen.dart`
- `frontend/taxi_driver/lib/widgets/navigation_map_view.dart`
- nuevo `demand_zones_service.dart`
- nuevo widget `demand_zones_layer.dart`
- nuevo `surge_multiplier_screen` o tarjeta de oferta/detalle
- build/flavor o flag `CHOFER_PRUEBA=true`

Panel:

- `web_admin/api_client.py`
- nuevo `web_admin/tabs/multiplicadores.py`
- `web_admin/app.py`

### Conflictos detectados

1. **`app-chofer-test` no existe como proyecto separado.** Debe decidirse flag o proyecto.
2. **La app real comparte matching/cinemática con el build test.** Un fix de matching en
   `trace_matcher.dart`/`cinematica_visual.dart` afectaría ambas a menos que se gateé.
3. **El botón GPS flotante ya ocupa top + 24, right 8.** El nuevo toggle debe ir debajo de
   la barra superior y no solaparlo.
4. **El zoom está bloqueado a 19 en navegación.** El modo navegación requerido es
   esencialmente la política actual; la diferencia es el botón visible y el modo OFF que
   libera zoom manual.
5. **La fórmula de precio ya tiene varios ajustes previos:**
   - zona especial aeropuerto;
   - coeficiente por distancia;
   - reglas horarias;
   - descuentos.
   El multiplicador debe inyectarse solo en `base_fare` y no multiplicar el precio final.
6. **El congelamiento es crítico.** `create_trip` es el punto correcto para bloquear
   multiplicador y zona; `complete_trip` no debe recalcularlo.
7. **La tabla `zones` ya existe** con semántica de precio por km. Los municipios nuevos
   pueden ir en esa misma tabla con un código nuevo, o en una tabla nueva `zone_surges`.
   Recomendado: extensión en `zones` + tabla `zone_surges` para no romper precios km.
8. **La app cliente no debe cambiar.** El backend debe devolver `total_fare` ya ajustado.
9. **PostGIS ya está disponible**, no hay que introducir otra librería geoespacial.
10. **El matching se puede confundir con la capa de polígonos.** La capa de demanda debe ir
    debajo de la ruta y del vehículo.

---

## J. Propuesta exacta de inyección del multiplicador

### 1. Zonas

Crear/cargar 15 municipios en la tabla `zones`:

- `habana_playa`
- `habana_plaza_rev`
- `habana_centro`
- `habana_vieja`
- `habana_regla`
- `habana_este`
- `habana_guanabacoa`
- `habana_san_miguel`
- `habana_diez_octubre`
- `habana_cerro`
- `habana_marianao`
- `habana_la_lisa`
- `habana_boyeros`
- `habana_arroyo_naranjo`
- `habana_cotorro`

Con `geom geography(MultiPolygon,4326)` y `active`.

### 2. Tabla de multiplicador

```sql
CREATE TABLE zone_surges (
    zone_code TEXT PRIMARY KEY,
    multiplier NUMERIC(4,2) NOT NULL CHECK (multiplier >= 0 AND multiplier <= 1.5),
    mode TEXT NOT NULL CHECK (mode IN ('manual','automatic')),
    active BOOLEAN NOT NULL DEFAULT TRUE,
    weights JSONB NOT NULL DEFAULT '{}'::jsonb,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_by TEXT
);
```

Historial opcional:

```sql
CREATE TABLE zone_surge_history (
    id BIGSERIAL PRIMARY KEY,
    zone_code TEXT NOT NULL,
    multiplier NUMERIC(4,2) NOT NULL,
    mode TEXT NOT NULL,
    reason TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    created_by TEXT
);
```

### 3. Resolución de zona de origen

Agregar función:

```python
def zona_municipio_origen(lat: float, lng: float) -> Optional[dict]:
    return _buscar_zona_postgis(lat, lng)
```

Si la tabla no existe o el punto no cae en ningún municipio: multiplicador `1.00`.

### 4. Aplicar multiplicador en `_price_breakdown`

Punto exacto:

```python
base_fare = float(tariff["base_fare"])
```

Después de aplicar `time_rule` y antes de calcular `precio_final`:

```python
if pickup_lat is not None and pickup_lng is not None:
    surge = surge_para_zona_origen(pickup_lat, pickup_lng)
    base_fare = base_fare * float(surge["multiplier"])
```

Devolver en el dict:

```python
"surge_multiplier": float(surge["multiplier"]),
"surge_zone_id": surge["zone_id"],
```

No aplicar a:

- `price_per_km`;
- `price_per_minute`;
- coeficiente por distancia;
- descuentos;
- resultado final.

### 5. Congelar al crear viaje

En `create_trip(...)`:

1. Calcular `fare` con `_price_breakdown(...)`.
2. Extraer `surge_multiplier`, `surge_zone_id`.
3. Guardar en `trips`:

```sql
ALTER TABLE trips
    ADD COLUMN IF NOT EXISTS surge_multiplier_applied NUMERIC(4,2),
    ADD COLUMN IF NOT EXISTS surge_zone_id TEXT,
    ADD COLUMN IF NOT EXISTS surge_locked_at TIMESTAMPTZ;
```

4. Guardar en `fare_snapshot` también:
   ```json
   {
     "surge_multiplier": 1.25,
     "surge_zone_id": "habana_playa",
     "surge_locked_at": "2026-12-26T..."
   }
   ```

El cierre `complete_trip` debe usar el precio guardado/`fare_snapshot` y **no** volver a
consultar el multiplicador actual.

---

## K. Contrato propuesto

```json
{
  "zone_id": "habana_playa",
  "name": "Playa",
  "geometry": { "type": "Polygon", "coordinates": [...] },
  "center": [23.110000, -82.400000],
  "demand_level": 0.42,
  "multiplier": 0.75,
  "mode": "automatic",
  "active": true,
  "drivers_in_zone": 12,
  "rides_last_hour": 34,
  "updated_at": "2026-12-26T19:00:00Z"
}
```

Endpoint propuesto:

- `GET /admin/zones/demand`
- `PUT /admin/zones/{zone_id}/multiplier`
- `PUT /admin/zones/{zone_id}/mode`
- `POST /admin/zones/demand/recalculate`
- `GET /driver-test/zones/demand` para app test
- `GET /app-init/chofer-test/zones` si se agrupa con arranque.

---

## L. Estado actual respecto a Fase 0

- No se ha implementado el multiplicador ni la capa de calor.
- No se ha creado el apartado de panel.
- No se han cargado los 15 municipios en `zones`.
- Existe infraestructura PostGIS y endpoints admin de zonas.
- La tarifa base está en `tariffs`, y la zona especial de aeropuerto en `zones`.
- Los cambios de GPS en segundo plano y la 1.0.57 ya están publicados, pero no están
  relacionados con esta fase.

**No se avanzará a codificación hasta confirmar el punto K/J y la decisión sobre
`app-chofer-test` (flag vs proyecto separado).**
