# Compila las apps de cliente y chofer (64 + 32 bits) para el OTA de Render.
#
# El mapa usa el estilo propio de Martin (`$API/MARTIN_URL/style/taxi`), sin
# MapTiler ni claves. Estos APK son los de distribucion normal: NO llevan el
# sufijo `.dev`. Para el entorno de pruebas aislado usa
# `scripts\compilar_apks_dev.ps1`.
#
# Uso:
#   powershell -ExecutionPolicy Bypass -File scripts\compilar_apks.ps1
#
# Despues hay que publicar los manifiestos con scripts\publicar_ota.py y
# generar los parches (ver README).

$ErrorActionPreference = 'Stop'

# Nunca generar APK de produccion con el sufijo .dev, aunque el shell venga de
# una corrida del script DEV.
Remove-Item Env:RAPITAXI_DEV -ErrorAction SilentlyContinue

$raiz = Split-Path -Parent $PSScriptRoot

$apps = @(
    @{ dir = 'taxi_client'; nombre = 'app_cliente' },
    @{ dir = 'taxi_driver'; nombre = 'app_chofer' }
)

foreach ($app in $apps) {
    $ruta = Join-Path $raiz "frontend\$($app.dir)"
    Push-Location $ruta
    try {
        Write-Host "[build] $($app.dir) con estilo propio de Martin..." -ForegroundColor Cyan
        flutter build apk --release --split-per-abi --no-pub
        if ($LASTEXITCODE -ne 0) { throw "Fallo el build de $($app.dir)" }

        $salida = 'build\app\outputs\flutter-apk'
        Copy-Item "$salida\app-arm64-v8a-release.apk" `
            (Join-Path $raiz "static\$($app.nombre)_64bits.apk") -Force
        Copy-Item "$salida\app-armeabi-v7a-release.apk" `
            (Join-Path $raiz "static\$($app.nombre)_32bits.apk") -Force
        Write-Host "[build] $($app.nombre) 64/32 bits copiados a static\" -ForegroundColor Green
    }
    finally {
        Pop-Location
    }
}
