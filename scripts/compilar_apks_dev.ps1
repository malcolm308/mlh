# Compila SOLO APKs de prueba (sideloading) para cliente y chofer.
#
# Objetivo: instalar ambas apps junto a las versiones de Play Store sin
# desinstalarlas ni tocar la ficha de Play. Para eso:
#   - RAPITAXI_DEV=true activa applicationIdSuffix ".dev" en build.gradle.kts.
#   - El nombre visible pasa a "RapiTaxi Cliente (DEV)" / "RapiTaxi Chofer (DEV)".
#   - Se usa la misma firma de release (android/app/keystore.properties).
#
# Restricciones:
#   - NO genera AAB.
#   - NO usa Google Play Console.
#   - NO sube nada a Play.
#
# Uso:
#   powershell -ExecutionPolicy Bypass -File scripts\compilar_apks_dev.ps1
#
# Para probar el estilo servido por el backend (sin redeployar Martin):
#   $env:MAP_STYLE_URL = 'https://<api>/static/styles/taxi.json'
#   powershell -ExecutionPolicy Bypass -File scripts\compilar_apks_dev.ps1
#
# Requisitos: Flutter en PATH y las keystores ya configuradas en cada app.

$ErrorActionPreference = 'Stop'

$raiz = Split-Path -Parent $PSScriptRoot
$static = Join-Path $raiz 'static'
New-Item -ItemType Directory -Force -Path $static | Out-Null

# Activa el sufijo .dev y los nombres "(DEV)" en Gradle/Manifest.
$valorPrevio = $env:RAPITAXI_DEV
$env:RAPITAXI_DEV = 'true'

# API Key de MapTiler. Se pasa por --dart-define para que el widget MapLibre
# use un estilo de MapTiler (basic-v2 o streets-v2) en lugar del estilo propio.
if (-not [string]::IsNullOrWhiteSpace($env:MAPTILER_API_KEY)) {
    $dartDefineMAPTILER = '--dart-define=MAPTILER_API_KEY=' + $env:MAPTILER_API_KEY
} else {
    $dartDefineMAPTILER = ''
}

# MAP_STYLE_URL es opcional. Si se define, sobreescribe el estilo por defecto
# (OpenFreeMap Liberty sin 3D) en los APKs DEV.
# Ejemplo: $env:MAP_STYLE_URL = 'https://.../styles/taxi.json'

function Invoke-Flutter {
    param([string[]]$Argumentos)

    & flutter @Argumentos
    if ($LASTEXITCODE -ne 0) {
        throw ("flutter " + ($Argumentos -join ' ') + " fallo con codigo $LASTEXITCODE")
    }
}

function Compilar-App {
    param(
        [string]$Carpeta,
        [string]$NombreApk
    )

    $appDir = Join-Path $raiz ("frontend\" + $Carpeta)
    $apkOrigen = Join-Path $appDir 'build\app\outputs\flutter-apk\app-arm64-v8a-release.apk'
    $apkDestino = Join-Path $static $NombreApk

    Write-Host ""
    Write-Host ("=== " + $Carpeta + " ===") -ForegroundColor Cyan
    Push-Location $appDir
    try {
        Invoke-Flutter @('clean')
        Invoke-Flutter @('pub', 'get')

        $argumentosBuild = @('build', 'apk', '--release', '--split-per-abi', '--tree-shake-icons')
        if (-not [string]::IsNullOrWhiteSpace($dartDefineMAPTILER)) {
            $argumentosBuild += $dartDefineMAPTILER
        }
        if (-not [string]::IsNullOrWhiteSpace($env:MAP_STYLE_URL)) {
            $argumentosBuild += ('--dart-define=MAP_STYLE_URL=' + $env:MAP_STYLE_URL)
        }
        if ($Carpeta -eq 'taxi_client') {
            # Verificación de teléfono y compartir viaje: solo APK de prueba.
            $argumentosBuild += '--dart-define=CLIENTE_PRUEBA=true'
        }
        if ($Carpeta -eq 'taxi_driver') {
            # App-chofer-test: misma fuente compilada como build DEV con la
            # UI experimental de demanda dinamica (capa de calor, etiquetas de
            # multiplicador, interruptor y FAB de modo navegacion). El APK real
            # del chofer (Render/Play) se compila SIN este flag.
            $argumentosBuild += '--dart-define=CHOFER_PRUEBA=true'
        }
        Invoke-Flutter $argumentosBuild
    }
    finally {
        Pop-Location
    }

    if (-not (Test-Path $apkOrigen)) {
        throw ("No se genero el APK esperado: " + $apkOrigen)
    }
    $tamano = (Get-Item $apkOrigen).Length
    if ($tamano -lt 1MB) {
        throw ("El APK parece incompleto (" + $tamano + " bytes): " + $apkOrigen)
    }

    Copy-Item -Path $apkOrigen -Destination $apkDestino -Force
    Write-Host ("APK copiado -> " + $apkDestino) -ForegroundColor Green
}

Compilar-App -Carpeta 'taxi_client' -NombreApk 'RapiTaxi_Cliente_DEV_arm64.apk'
Compilar-App -Carpeta 'taxi_driver' -NombreApk 'RapiTaxi_Chofer_DEV_arm64.apk'

Write-Host ""
Write-Host "Listo. APKs para instalar manualmente (NO se genero AAB ni se toco Play):" -ForegroundColor Yellow
Get-ChildItem $static -Filter '*_DEV_arm64.apk' |
    Select-Object Name, @{N = 'MB'; E = { [math]::Round($_.Length / 1MB, 1) } }, LastWriteTime |
    Format-Table -AutoSize

# Restaura el entorno del proceso para no afectar builds posteriores.
if ($null -eq $valorPrevio) {
    Remove-Item Env:RAPITAXI_DEV -ErrorAction SilentlyContinue
} else {
    $env:RAPITAXI_DEV = $valorPrevio
}
