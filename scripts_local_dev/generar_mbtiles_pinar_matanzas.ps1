# Genera un MBTiles vectorial (OpenMapTiles) para el corredor Pinar del Rio -> Matanzas.
#
# Uso:
#   powershell -ExecutionPolicy Bypass -File scripts_local_dev\generar_mbtiles_pinar_matanzas.ps1
#
# Requisitos:
#   - Java instalado (para Planetiler)
#   - tools\planetiler.jar
#   - data\sources\cuba-latest.osm.pbf (o cuba.osm.pbf)
#   - data\sources\water-polygons-split-3857.zip
#   - data\sources\natural_earth_vector.sqlite.zip
#   - data\sources\lake_centerline.shp.zip
#
# Salida:
#   tiles\tilesets\cuba_pinar_matanzas.mbtiles
#
# Nota: bounds en lon_min,lat_min,lon_max,lat_max. El orden inverso genera 0 tiles sin error.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $root

$planetiler = Join-Path $root 'tools\planetiler.jar'
# Prefiere extracto actualizado; cae al existente si no está.
$osm = Join-Path $root 'data\sources\cuba-latest.osm.pbf'
if (-not (Test-Path $osm)) { $osm = Join-Path $root 'data\sources\cuba.osm.pbf' }
$output = Join-Path $root 'tiles\tilesets\cuba_pinar_matanzas.mbtiles'

# BBox aproximado Pinar del Rio -> Matanzas (incluye Guanabo).
# Verificar/ajustar antes de generar si se necesita otro recorte.
# Formato: lon_min,lat_min,lon_max,lat_max
$bounds = '-84.96,21.76,-80.30,23.30'

if (-not (Test-Path $planetiler)) { throw "No existe $planetiler" }
if (-not (Test-Path $osm)) { throw "No existe extracto OSM: $osm" }

Write-Host "Planetiler: $planetiler"
Write-Host "OSM:        $osm"
Write-Host "Bounds:     $bounds  (lon_min,lat_min,lon_max,lat_max)"
Write-Host "Output:     $output"
Write-Host ""

java -Xmx6g -jar $planetiler `
  --download=(Join-Path $root 'data\sources') `
  --osm_path=$osm `
  "--bounds=$bounds" `
  --schema=vector `
  --output=$output `
  --maxzoom=16 --minzoom=8 --force

if ($LASTEXITCODE -ne 0) { throw "Planetiler fallo con codigo $LASTEXITCODE" }
if (-not (Test-Path $output)) { throw "No se genero $output" }

$mb = [math]::Round((Get-Item $output).Length / 1MB, 1)
Write-Host ""
Write-Host "MBTiles generado: $output ($mb MB)" -ForegroundColor Green
Write-Host "Siguiente paso: servir con Martin y apuntar MAP_STYLE_URL al estilo." -ForegroundColor Yellow
