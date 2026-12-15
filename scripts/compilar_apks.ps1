# Compila el APK universal del chofer para el OTA de Render.
#
# El mapa usa el estilo propio de Martin (`$API/MARTIN_URL/style/taxi`), sin
# MapTiler ni claves. El APK es universal (arm64-v8a + armeabi-v7a), sin
# `--split-per-abi`: un solo versionCode y un solo enlace de descarga. NO lleva
# el sufijo `.dev`; para el entorno de pruebas usa `scripts\compilar_apks_dev.ps1`.
#
# El cliente ya no se publica aqui: se distribuye solo por Google Play.
#
# Uso:
#   powershell -ExecutionPolicy Bypass -File scripts\compilar_apks.ps1
#
# Despues hay que publicar el manifiesto con scripts\publicar_ota.py y
# generar el parche (ver README).

$ErrorActionPreference = 'Stop'

# Nunca generar APK de produccion con el sufijo .dev, aunque el shell venga de
# una corrida del script DEV.
Remove-Item Env:RAPITAXI_DEV -ErrorAction SilentlyContinue

$raiz = Split-Path -Parent $PSScriptRoot
$ruta = Join-Path $raiz 'frontend\taxi_driver'

Push-Location $ruta
try {
    Write-Host '[build] taxi_driver (APK universal) con estilo propio de Martin...' -ForegroundColor Cyan
    flutter build apk --release --tree-shake-icons --no-pub
    if ($LASTEXITCODE -ne 0) { throw 'Fallo el build de taxi_driver' }

    $salida = 'build\app\outputs\flutter-apk\app-release.apk'
    $destino = Join-Path $raiz 'static\RapiTaxi_Chofer.apk'
    Copy-Item $salida $destino -Force
    $tam = [math]::Round((Get-Item $destino).Length / 1MB, 1)
    Write-Host "[build] RapiTaxi_Chofer.apk copiado a static\ ($tam MB)" -ForegroundColor Green
}
finally {
    Pop-Location
}
