# RapiTaxi — Backend

API FastAPI del backend de RapiTaxi (clientes, choferes, viajes, billetera y
trazado de rutas con Traccar), junto a las dos apps Flutter del servicio
(RapiTaxi para pasajeros y RapiTaxi Chofer para conductores) y el servidor de
mapas vectoriales.

## Estructura

Es un monorepo: el backend vive en la raiz y las apps en subcarpetas.

```
.
├── main_v2.py                     FastAPI, punto de entrada
├── routers/                       Endpoints (viajes, choferes, billetera, Traccar)
├── services/                      traccar_listener.py: WebSocket de posiciones
├── db/                            Conexiones Mongo/Garnet/PostgreSQL
├── tests/                         Tests del backend
├── frontend/
│   ├── taxi_client/               App del pasajero (MapLibre + Martin)
│   └── taxi_driver/               App del chofer (navegacion MapLibre)
├── tileserver/
│   ├── styles/taxi.json           Estilo de mapa compartido por ambas apps
│   └── fonts/                     Fuentes que necesita el estilo
└── tiles/
    ├── tilesets/cuba.mbtiles      Cuba completo, vectorial (75,9 MB)
    └── backup/cuba_habana_*.mbtiles  Recortes de prueba (vectoriales)
```

Las tres MBTiles son vectoriales (`format=pbf`, zoom 8–16). Los ficheros
`.mbtiles` y el ejecutable de Martin local (`tileserver/martin.exe`) están en
`.gitignore`: no se versionan.

## Arrancar el backend

```powershell
python -X utf8 -m uvicorn main_v2:app --host 127.0.0.1 --port 18000
```

Servicios externos que deben estar levantados: PostgreSQL (5432), MongoDB
(27017), Garnet/Redis (6379) y Traccar (8082).

## Tests

Backend (usa la Mongo y la Garnet reales de desarrollo):

```powershell
python -X utf8 -W ignore::ResourceWarning -m unittest tests.test_traccar_device -v
```

Apps Flutter (cada una en su carpeta `frontend/taxi_client` o `frontend/taxi_driver`):

```powershell
flutter test
```

Estado actual: backend 9 tests, chofer 113 pasan + 1 omitido, pasajero 1 pasa.

## Configuracion por entorno (apps Flutter)

Las dos apps leen su configuracion de `--dart-define`, nunca de codigo fijo:

| dart-define | Que es | Default |
|---|---|---|
| `API_BASE_URL` | Base de la API FastAPI | `https://rapitaxi-api-fws6.onrender.com` |
| `MARTIN_URL` | Base del servidor de mapas Martin | `https://mlh-tdyg.onrender.com` |
| `MAP_STYLE_URL` | URL completa del estilo (opcional) | vacio = `$MARTIN_URL/style/taxi` |
| `OTA_BASE_URL` | Base para el OTA (opcional) | el de la API |

El mapa **no** usa MapTiler. Por defecto `ApiConfig.mapStyleUrl` apunta a
`$MARTIN_URL/style/taxi`. Para desarrollo local:

```powershell
flutter run --dart-define=MARTIN_URL=http://10.0.2.2:8010
```

Si hace falta actualizar el estilo sin redeployar Martin, se publica una copia
con URLs absolutas en `static/styles/taxi.json`
(`python scripts/exportar_estilo_publico.py`) y la app apunta ahi:

```powershell
flutter build apk --release --dart-define=MAP_STYLE_URL=https://<api>/static/styles/taxi.json
```

En produccion los valores llegan por variables de entorno; no se escriben
credenciales ni URLs privadas en el repositorio.

## Sesion: access + refresh token

El login (`POST /login`) devuelve dos JWT:

| Token | Vida | Para que |
|---|---|---|
| `access_token` | 2 h | Va en `Authorization: Bearer` de cada peticion |
| `refresh_token` | 30 dias | Solo para `POST /auth/refresh` |

Cuando una peticion devuelve `401`, la app pide un access nuevo a
`/auth/refresh` y **repite la peticion original**; el usuario no ve nada. Varias
peticiones que fallan a la vez comparten un unico refresh (single-flight). Si el
refresh tambien caduca o el backend lo rechaza, se borran los tokens y se vuelve
al Login. Si el fallo es de red, la sesion **no** se borra: se reintenta luego.

Flutter guarda el access y el refresh en el almacenamiento seguro del sistema
(`flutter_secure_storage`), y mantiene una copia del access en
`SharedPreferences` (`client_token` / `driver_token`) para el resto de la app y
para el servicio de ofertas del chofer. Esa copia en claro es del access (2 h),
nunca del refresh.

Variables opcionales en Render:

| Variable | Default | Efecto |
|---|---|---|
| `JWT_SECRET_KEY` | valor historico | Cambiarla invalida todas las sesiones |
| `ACCESS_TOKEN_EXPIRE_MINUTES` | `120` | Vida del access |
| `REFRESH_TOKEN_EXPIRE_DAYS` | `30` | Vida del refresh |

`/healthz`, `/readyz` y `/app/version` siguen **sin autenticacion**: la app
puede comprobar actualizaciones aunque la sesion haya caducado.

Los tokens emitidos antes de este cambio no tienen refresh ni el claim `type`;
siguen valiendo como access hasta que caduquen. Al desplegar, esos usuarios
tendran que iniciar sesion una vez para recibir el par nuevo.

> **Ojo con OTA:** `flutter_secure_storage` es un plugin nativo. La version que
> lo introduce (1.0.4) debe publicarse como **APK completo**, no como parche
> Dart.

## Recuperacion de contrasena por correo (SMTP)

Los endpoints `POST /auth/forgot-password` y `POST /auth/reset-password`
envian un codigo de 6 digitos al correo de la cuenta. El envio usa `smtplib`
(libreria estandar de Python) y estas variables de entorno, que deben
configurarse en Render (**Environment > Environment Variables**):

| Variable | Valor | Obligatoria |
|---|---|---|
| `SMTP_SERVER` | `smtp.gmail.com` | No (ese es el default) |
| `SMTP_PORT` | `587` (STARTTLS) o `465` (SSL) | No (default `587`) |
| `SMTP_USER` | `rapitaxicuba@gmail.com` | No (ese es el default) |
| `SMTP_PASSWORD` | Contrasena de aplicacion de Google (16 caracteres) | **Si** |

Para generar `SMTP_PASSWORD`: entra en la cuenta de Gmail, activa la
verificacion en dos pasos y crea una **Contrasena de aplicacion** en
<https://myaccount.google.com/apppasswords>. La contrasena normal de la
cuenta no funciona por SMTP.

El codigo vence a los 30 minutos, es de un solo uso y se guarda hasheado en
la coleccion `Cliente.password_resets` (indice TTL). Si `SMTP_PASSWORD` falta
o el envio falla, el endpoint responde `502` y borra el codigo generado.

## Mapas vectoriales (Martin + MapLibre)

Las dos apps usan el motor MapLibre con teselas vectoriales servidas por Martin.
El pasajero y el chofer comparten el mismo servidor de mapas y el mismo estilo
(`tileserver/styles/taxi.json`). El estilo es una adaptacion de **OpenFreeMap
Liberty** al esquema OpenMapTiles de `cuba.mbtiles`: fondo crema, agua azul
grisacea, calles blancas con borde gris, parques verdes, edificios planos y
POIs con icono + nombre. Se elimino la capa `building-3d`, asi que el mapa es
2D aunque la camara se incline en la navegacion.

Puntos clave del estilo:

- La fuente conserva la clave `openmaptiles` y declara `"url": "/cuba"` con
  `"maxzoom": 16`; por encima de ese zoom MapLibre reutiliza (overzoom) el tile
  16 en vez de pedir niveles que el MBTiles no tiene.
- La fuente apunta a la TileJSON `/cuba` del propio Martin, no a
  `/data/cuba.json` (esa ruta es la convencion de TileServer-GL).
- Los POIs vienen en las capas propias de Liberty (`poi_r20`, `poi_r7`,
  `poi_r1` y `poi_transit`), todas con `source-layer: "poi"`. `icon-image`
  toma la clase del POI, `text-field` muestra el nombre y el halo blanco
  (`text-halo-color: "#ffffff"`, `text-halo-width: 1.5`) hace legible el texto.
  En `poi_transit` la clase `rail` se mapea al icono `railway`, porque el sprite
  de OpenFreeMap no incluye `rail`.
- Los iconos viven en `static/sprites/ofm/` (`ofm.json` + `ofm.png` y `@2x`),
  el sprite oficial de OpenFreeMap, servido por el backend en
  `/static/sprites/ofm/`. El estilo usa como base
  `/static/sprites/ofm/ofm`, porque MapLibre añade `.json`/`.png` a esa base.
  Martin solo sirve teselas, estilos y fuentes, no el sprite.
- Se elimino la capa raster `natural_earth` del estilo original: solo se ve por
  debajo de z7, depende de un servidor externo y las apps trabajan a partir de
  z10.
- Se conserva la capa `nombres-carretera` (renombrada desde `highway-name-major`
  para no duplicar etiquetas) porque las apps insertan la ruta debajo de ella.

Para levantar Martin en local, desde la raiz del repo:

```powershell
.\tileserver\martin.exe `
  .\tiles\tilesets `
  --style .\tileserver\styles `
  --font .\tileserver\fonts `
  --listen-addresses 0.0.0.0:8010
```

El cliente y el chofer piden el estilo en `/style/taxi`. En la version de
produccion se sirve el mismo estilo desde un contenedor en Render, alimentado
con una MBTiles publicada como asset de release de GitHub.

> **Martin no usa `/data/...`.** La TileJSON de Martin esta en `/cuba`
> (`https://mlh-tdyg.onrender.com/cuba`); `/data/cuba.json` es la convencion de
> TileServer-GL y en Martin devuelve 404. Por eso el estilo declara
> `"url": "/cuba"` (relativa al host que sirve el estilo), que funciona igual
> en local y en Render.
>
> **Overzoom en TileServer-GL.** Si en algun momento se cambia Martin por
> TileServer-GL, hay que activar `"sparse": true` en la fuente (o en
> `options.sparse`, o en la metadata del MBTiles). En vector tiles el valor por
> defecto es `false`, que responde `204` al pedir zooms fuera del maxzoom; con
> `true` responde `404` y el cliente hace overzoom con el tile padre. Martin no
> necesita esta opcion: ya devuelve el tile 16 para zooms mayores.

Puntos importantes de la migracion del pasajero (de raster a vectorial):
- El mapa se dibuja con fuentes GeoJSON y capas del estilo
  (`addGeoJsonSource` + `addLineLayer` / `addCircleLayer`), el mismo patron que
  usa la app del chofer. `maplibre_gl` no ofrece widgets `Marker`/`Polyline`.
- Los marcadores de color (mi ubicacion, recogida, destino, vehiculo) se pintan
  como circulos del estilo. Los POIs se tocan por proximidad y abren su detalle.
- La triangulacion de latitud/longitud sigue usando `latlong2` como tipo de
  dato en todo el codigo; la conversion a `LatLng` de MapLibre ocurre solo en
  el borde del mapa (`frontend/taxi_client/lib/widgets/client_map_view.dart`).

## Firma de release (Android)

Cada app tiene su keystore, generado en local y **fuera** del repositorio
(`.gitignore` ignora `*.jks` y `keystore.properties`).

| App | Keystore | Alias | `applicationId` |
|---|---|---|---|
| Pasajero | `frontend/taxi_client/android/app/upload-keystore.jks` | `rapitaxi-client-upload` | `com.taxirapid.taxi_client` |
| Chofer | `frontend/taxi_driver/android/app/upload-keystore.jks` | `rapitaxi-driver-upload` | `com.taxirapid.driver` |

Las keystores `rapitaxi-cliente.jks` y `rapitaxi-chofer.jks` son las originales
(`B2:2B:…` y `92:FA:…`); sus contraseñas se perdieron y ya no se usan para
firmar, porque Google guarda las claves de firma de app. El chofer se publica
con el paquete nuevo `com.taxirapid.driver`: el antiguo `com.taxirapid.taxi_driver`
quedó atado en el registro de Android a la clave `92:FA:…`, que no se puede
demostrar. Ver `dist_play/RapiTaxi_Chofer/ADI_verificacion/LEEME_ADI.md`.

Las credenciales estan en `android/app/keystore.properties` de cada app. Para
firmar, ese fichero tiene que existir con `storeFile` como **nombre de archivo
puro** (sin ruta): los `.properties` de Java interpretan los backslashes de una
ruta Windows como secuencias de escape y el build falla al no encontrar el
`.jks`. Si falta el fichero, la build release cae a la firma de debug.

Para compilar release en otra maquina hay que copiar a mano el `.jks` y su
`keystore.properties`.

## Notas de build en este entorno (Windows)

En `android/gradle.properties` de cada app hay tres ajustes no obvios,
necesarios para que el build release termine en esta maquina:

- `kotlin.incremental=false` y `kotlin.compiler.execution.strategy=in-process`:
  sin ellos el compilador de Kotlin falla al volcar sus caches `.tab` en la
  unidad `E:` ("Could not close incremental caches"), el daemon se cae y Gradle
  reintenta en bucle sin llegar a producir el APK.
- `org.gradle.jvmargs=-Xmx4G` en vez de `-Xmx8G`: la maquina tiene ~16 GB y
  dejar 8 GB al heap deja al resto del sistema sin margen.
- `org.gradle.parallel=false`: menos procesos Kotlin vivos a la vez.

Compilar las apps es lento la primera vez (compila el codigo nativo de
`maplibre_gl` y aplica R8). En redes restringidas usar el mirror oficial de
Flutter para pub:

```powershell
$env:PUB_HOSTED_URL = "https://pub.flutter-io.cn"
$env:FLUTTER_STORAGE_BASE_URL = "https://storage.flutter-io.cn"
```

## Integracion con Traccar

Traccar aporta la posicion GPS de los choferes y el historico de rutas. Hay
tres piezas:

| Pieza | Fichero | Puerto |
|---|---|---|
| Listener WebSocket (posiciones en vivo) | `services/traccar_listener.py` | `ws://localhost:8082` |
| Envio de posiciones (protocolo OsmAnd) | `routers/Solicitud_de_viajes_v4.py` -> `_forward_driver_position_to_traccar` | `http://localhost:5055` |
| Lectura de ruta de un viaje | `routers/Solicitud_de_viajes_v4.py` -> `_get_traccar_route` | `http://localhost:8082` |

### Token

Las tres rutas usan un token de usuario de Traccar que se lee de la variable de
entorno **`TRACCAR_TOKEN`** (no esta en el codigo, porque el repositorio se
publica en GitHub):

```powershell
$env:TRACCAR_TOKEN = "<token de Traccar>"
```

Los tokens de Traccar **caducan**: cuando pasa la fecha de expiracion el
listener recibe `HTTP 500` al hacer el handshake y `_get_traccar_route` recibe
`HTTP 401`. Se renueva en la interfaz web de Traccar y se vuelve a definir en la
variable de entorno.

Si `TRACCAR_TOKEN` no esta definida, el listener no arranca y `_get_traccar_route`
devuelve una ruta vacia dejando un aviso en el log, en vez de fallar o enviar
`Bearer None`.

La URL del servidor tambien es configurable: `TRACCAR_HTTP`, `TRACCAR_OSMAND` y
`TRACCAR_WS` (esta ultima es la del WebSocket, por defecto
`ws://localhost:8082/api/socket`).

### Campo `traccar_device_id`

Vive en los documentos de la coleccion Mongo **`Chofer.users`** (no en
`drivers`), y es **opcional**: los choferes sin GPS todavia no lo tienen.

- **Que es**: el ID numerico del dispositivo dentro del servidor de Traccar. No
  es el `uniqueId` de Traccar ni el `_id` de Mongo. El device `1` de este
  entorno es el que Traccar muestra como "Taxi Test" con `uniqueId` `taxi-001`.
- **Como se asigna**: cada chofer tiene su propio device. Se escribe una sola
  vez a mano, desde el shell de Mongo:

  ```
  db.getSiblingDB("Chofer").users.updateOne(
      { _id: ObjectId("<id del chofer>") },
      { $set: { traccar_device_id: 1 } }
  )
  ```

  Para que ademas el backend empuje posiciones del chofer hacia Traccar durante
  el viaje (protocolo OsmAnd, puerto 5055) hace falta tambien el `uniqueId`:

  ```
  db.getSiblingDB("Chofer").users.updateOne(
      { _id: ObjectId("<id del chofer>") },
      { $set: { traccar_device_id: 1, traccar_device_uid: "taxi-001" } }
  )
  ```

  El mismo device no debe asignarse a dos choferes: `find_one` devuelve el
  primero que encuentra.
- **Si no esta asignado**: el listener recibe las posiciones del device, no
  encuentra chofer y las descarta (log `Device X sin chofer asignado,
  ignorando evento`). El chofer sigue funcionando, pero no aparece en el
  matching por geolocalizacion ni tiene trazado de ruta.
- **Quien lo lee**: `services/traccar_listener.py` para el matching en vivo, y
  `_get_traccar_route` / `_forward_driver_position_to_traccar` en
  `routers/Solicitud_de_viajes_v4.py` para el trazado del viaje.

El campo esta declarado en `ChoferResponse`
(`routers/CRUD_MONGODB.py`) como `Optional[int]`, asi que aparece en la API sin
romper a los choferes que no lo tienen.

## APK y actualizaciones OTA (`/static` + `/app/version`)

### Cliente: solo Google Play

La app del pasajero ya no se reparte como APK desde Render. Los enlaces cortos
`/c64` y `/c32` responden `302` a su ficha de Play
(`com.taxirapid.taxi_client`), y `GET /app/version?app=client` devuelve siempre
`none`: las actualizaciones las gestiona la tienda. En `static/` solo queda el
APK de prueba `RapiTaxi_Cliente_DEV_arm64.apk`.

### Chofer: APK universal y AAB de Play

En `static/` quedan:

- `static/RapiTaxi_Chofer.apk` — build de uso, universal: incluye
  `arm64-v8a` y `armeabi-v7a`, asi que sirve para telefonos de 32 y 64 bits.
  Un solo `versionCode`, sin los desplazamientos de `--split-per-abi`.
- `static/RapiTaxi_Chofer_DEV_arm64.apk` — build de prueba
  (`com.taxirapid.driver.dev`), no se sube a git.

Para la distribucion por Google Play se compila un **AAB** con
`PLAY_STORE_BUILD=true`: desactiva el OTA propio (no descarga APK ni parches) y
deja la actualizacion en la tienda. El cuadro de actualizacion se mantiene, pero
"Actualizar ahora" abre la ficha de la app en Google Play
(`com.taxirapid.driver`); el enlace que se comparte desde el menu lateral
tambien es la ficha de Play. El ultimo AAB entregado es
`RapiTaxi_Chofer_1.0.65_6075.aab` en la raiz del repo; ver
`docs/NOVEDADES_CHOFER.md` para las novedades de esa version.

Los enlaces **`/d64`** y **`/d32`** apuntan al mismo APK universal.

`static/ota_driver.json` ya marca `1.0.65` / `6075` como version vigente para
que el cuadro de actualizacion de los builds anteriores apunte a Play.

### Manifiesto y reglas (`routers/app_updates.py`)

`static/ota_driver.json` guarda la version actual, la anterior y los parches:

- Se conservan **2 versiones de produccion** (actual e inmediatamente
  anterior) + la de prueba aparte.
- `_MAX_PATCH_DISTANCE = 1`: parche solo desde la version anterior. Dos o mas
  versiones atras, APK completo.
- Un solo parche por actualizacion (el APK es universal, sin separar ABI).

Decision de `GET /app/version?app=driver`:

- Al dia -> `none`.
- Version mas nueva que la publicada -> `none` (no se degrada).
- `force_update_below` > 0 y `versionCode` instalado por debajo -> `apk`. Es el
  cierre de la transicion.
- Con `force_update_below` en 0, una version desconocida mas vieja -> `none`:
  la flota antigua (`com.taxirapid.taxi_driver` 1.0.42, firma distinta) sigue
  trabajando mientras migra.
- Version anterior con parche para su `versionCode` -> `patch`.
- Cualquier otro caso -> `apk`.

### Dialogo de actualizacion de la app del chofer

Cuando el backend pide `apk`, la app muestra un dialogo como maximo **una vez
al dia** (al abrir o al volver del segundo plano):

- **Actualizar ahora** abre la descarga.
- **Actualizar mas tarde** permite seguir trabajando y arranca un contador de
  **5 dias**. Cada dia que abre la app vuelve a salir una vez y el contador
  baja.
- Al terminar los 5 dias el dialogo pasa a ser **obligatorio** (sin "mas
  tarde").
- Nunca interrumpe un viaje activo: queda pendiente hasta que termine.
- Si cambia la version ofrecida, el contador se reinicia.
- El estado se guarda en `SharedPreferences`.
- Los parches no muestran dialogo (se aplican solos) y los builds `.dev` no
  reciben el aviso, para no autobloquear la app de prueba.

La flota antigua 1.0.42 conserva su dialogo anterior (su clave de firma esta
perdida y no se puede recompilar): al cerrar la transicion se le manda el APK
nuevo, que se instala **al lado** porque es otro paquete.

### Compilar

APK universal del chofer (sin `--split-per-abi`):

```powershell
cd E:\Taxi_Rapid
powershell -ExecutionPolicy Bypass -File scripts\compilar_apks.ps1
# o a mano:
cd E:\Taxi_Rapid\frontend\taxi_driver
flutter build apk --release --tree-shake-icons --no-pub
# -> build/app/outputs/flutter-apk/app-release.apk
Copy-Item build\app\outputs\flutter-apk\app-release.apk ..\..\static\RapiTaxi_Chofer.apk
```

El script DEV sigue compilando las dos apps de prueba con `RAPITAXI_DEV=true`
(`applicationIdSuffix = ".dev"`):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\compilar_apks_dev.ps1
```

- `static/RapiTaxi_Cliente_DEV_arm64.apk`
- `static/RapiTaxi_Chofer_DEV_arm64.apk`

No genera AAB y no toca Play Console; usa la misma keystore de release.

AAB del chofer para Play (sin OTA propio):

```powershell
cd E:\Taxi_Rapid\frontend\taxi_driver
flutter build appbundle --release --tree-shake-icons --no-pub `
  --dart-define=PLAY_STORE_BUILD=true
# -> build/app/outputs/bundle/release/app-release.aab
Copy-Item build/app/outputs/bundle/release/app-release.aab `
  ..\..\RapiTaxi_Chofer_1.0.65_6075.aab
```

Las novedades de esa version estan en `docs/NOVEDADES_CHOFER.md`.

### Publicar una version del chofer

```powershell
cd E:\Taxi_Rapid
python scripts/publicar_ota.py --app driver --version 1.0.54 --version-code 6064 `
  --apk frontend/taxi_driver/build/app/outputs/flutter-apk/app-release.apk
git add static/RapiTaxi_Chofer.apk static/ota_driver.json
git commit -m "chore: publicar APK chofer 1.0.54"
git push origin main
```

El script conserva solo las dos ultimas releases del manifiesto y no acepta
`--app client`.

### Publicar un parche ligero (chofer universal)

Se genera desde el APK nuevo, atado al `versionCode` del APK base anterior:

```powershell
cd E:\Taxi_Rapid\frontend\taxi_driver
dart run flutter_patcher:pack `
  --apk build/app/outputs/flutter-apk/app-release.apk `
  --version 1.0.54-p1 --target-version-code 6063 --out dist\v154_6063

cd E:\Taxi_Rapid
python scripts/publicar_ota.py --app driver --version 1.0.54 --version-code 6064 `
  --apk frontend/taxi_driver/build/app/outputs/flutter-apk/app-release.apk `
  --patch frontend/taxi_driver/dist/v154_6063/patch.zip `
  --patch-version 1.0.54-p1 --target-version-code 6063
```

Se sirve **un solo parche por actualizacion**: el APK es universal, sin
separar 32/64 bits. El parche se aplica en el siguiente arranque en frio y se
revierte solo si la app no arranca. Si no hay parche para el APK base
instalado, la app recibe el APK completo.

### Probar OTA contra un servidor local

```powershell
python scripts/servidor_ota_local.py --port 8010
adb reverse tcp:8010 tcp:8010
flutter build apk --split-per-abi `
  --dart-define=OTA_BASE_URL=http://127.0.0.1:8010
```

`OTA_BASE_URL` solo cambia el endpoint OTA; login y viajes siguen yendo a
Render. Para probar por HTTP local el build de prueba necesita
`android:usesCleartextTraffic="true"` en el manifiesto (no debe ir en la release
final). En produccion el define se omite.

