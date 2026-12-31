# Novedades RapiTaxi Chofer — 1.0.67 (Play)

Version: `1.0.67+6077`  
Paquete: `com.taxirapid.driver`  
Build: AAB con `PLAY_STORE_BUILD=true` (sin OTA propio).  
Estado: preparado para subir a Play Console; **no se ha subido desde este repo**.

## Resumen
Esta version lleva a Play la base funcional del chofer que ya se publico en APK
(`1.0.63`) y deja el flujo de actualizacion en manos de Google Play.

## Novedades principales
- **Cierre offline con precio definitivo.** Si el chofer no tiene red al
  terminar el viaje, el movil muestra el precio final usando el contrato
  tarifario (`fare_contract`) congelado por viaje y encola el cierre. Cuando
  vuelve la red, lo sincroniza de forma idempotente con `completed_at` e
  `idempotency_key`, sin cobrar doble.
- **Recuperacion del viaje activo.** Si se reinicia la app o Android mata el
  proceso, el chofer recupera el viaje vivo desde el snapshot local y desde el
  backend, sin perder el turno ni el estado de navegacion.
- **Pantalla encendida mientras trabaja.** El wakelock se mantiene mientras el
  chofer este en linea o con un viaje activo, y se libera al quedar libre y
  desconectado.
- **Actualizacion por Play en este build.** Con `PLAY_STORE_BUILD=true` la app
  mantiene el cuadro de actualizacion, pero "Actualizar ahora" abre la ficha de
  la app en Google Play (`com.taxirapid.driver`) y el enlace que se comparte
  desde el menu lateral tambien es el de la ficha de Play.
- **Interruptor de demanda y modo navegacion.** La capa de calor por
  municipio, las etiquetas de multiplicador y el boton de modo navegacion
  estan activos tambien en el build de Play.
- **Sin permiso de instalacion externa.** El AAB de Play ya no pide
  `REQUEST_INSTALL_PACKAGES`, asi que Play Console no pide la declaracion de
  permiso para instalar paquetes.
- **Navegacion sin cambios funcionales.** Las correcciones experimentales de
  GPS/map-matching siguen activas **solo** en el build de prueba
  (`CHOFER_PRUEBA=true`). En produccion el marcador y la navegacion se mantienen
  como en `1.0.63`.

## Compatibilidad
- Backend: requiere el contrato tarifario y el cierre offline idempotente ya
  desplegado (`fare_contract`, `completed_at`, `idempotency_key`).
- El build de Play no usa OTA propio ni parches. El APK universal de Render
  sigue existiendo para transiciones fuera de Play.

## Entrega
- AAB local: `RapiTaxi_Chofer_1.0.67_6077.aab`.
- Tamano: 60,2 MB (`63.127.684` bytes).
- Firma: `FD:7D:AB:E3:AF:6C:9E:30:A3:66:51:3C:9D:BF:9D:CB:F5:45:50:EB:30:B8:E3:88:D8:74:53:1D:0E:36:3B:C4`.
- SHA-256 del archivo: `841B2DD0FD8AC0FB915336345BE39B7E9B221E51D57295CF8B29A298F57D6532`.
- Sin `REQUEST_INSTALL_PACKAGES`: el build de Play ya no pide el permiso de
  instalacion de paquetes.
- Pendiente: subir el AAB a Play Console desde la cuenta autorizada.
