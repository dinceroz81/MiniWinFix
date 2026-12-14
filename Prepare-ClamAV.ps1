<#
.SYNOPSIS
    MiniWinFix icin ClamAV'i (tasinabilir) hazirlar ve virus imza veritabanini indirir.

.DESCRIPTION
    1. https://www.clamav.net/downloads adresinden Windows x64 .zip paketini indirin
       (orn. clamav-1.x.x.win.x64.zip).
    2. Bu betigi calistirin:
         .\Prepare-ClamAV.ps1 -ZipPath C:\Users\...\Downloads\clamav-1.x.x.win.x64.zip
       ClamAV <proje>\ClamAV altina acilir ve freshclam ile imzalar indirilir (~400 MB, internet gerekir).
    3. Build-MiniWinFix.ps1 bu klasoru otomatik olarak medyaya ekler.
       Ya da imaji yeniden derlemeden klasoru USB'deki \MiniWinFix\ClamAV altina kopyalayin.

    Sadece imzalari guncellemek icin (ZipPath vermeden):
         .\Prepare-ClamAV.ps1
         .\Prepare-ClamAV.ps1 -Destination F:\MiniWinFix\ClamAV     # dogrudan USB uzerinde
#>
[CmdletBinding()]
param(
    [string]$ZipPath,
    [string]$Destination
)
$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot
if (-not $ScriptDir -and $MyInvocation.MyCommand.Path) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }
if (-not $Destination) { $Destination = Join-Path $ScriptDir 'ClamAV' }

if ($ZipPath) {
    if (-not (Test-Path $ZipPath)) { throw "Zip bulunamadi: $ZipPath" }
    $tmp = Join-Path $env:TEMP ("mwf_clam_{0}" -f (Get-Random))
    Write-Host "==> Aciliyor: $ZipPath" -ForegroundColor Cyan
    Expand-Archive -Path $ZipPath -DestinationPath $tmp -Force
    $exe = Get-ChildItem $tmp -Recurse -Filter clamscan.exe | Select-Object -First 1
    if (-not $exe) { Remove-Item $tmp -Recurse -Force; throw 'Zip icinde clamscan.exe yok. Windows x64 .zip paketini indirdiginizden emin olun.' }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Copy-Item (Join-Path $exe.DirectoryName '*') $Destination -Recurse -Force
    Remove-Item $tmp -Recurse -Force
}
if (-not (Test-Path (Join-Path $Destination 'clamscan.exe'))) { throw "clamscan.exe bulunamadi: $Destination  (-ZipPath ile ClamAV zip dosyasini verin)" }

# WinPE'de Visual C++ runtime yok: derleme bilgisayarindan kopyala (varsa)
foreach ($dll in 'vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll') {
    $dst = Join-Path $Destination $dll
    $src = Join-Path $env:WINDIR "System32\$dll"
    if (-not (Test-Path $dst) -and (Test-Path $src)) { Copy-Item $src $dst; Write-Host "    $dll eklendi" -ForegroundColor DarkGray }
    elseif (-not (Test-Path $dst)) { Write-Warning "$dll bulunamadi. WinPE'de clamscan acilmazsa Visual C++ 2015-2022 x64 runtime kurup betigi tekrar calistirin." }
}

# freshclam ASCII bir gecici klasorde calistirilir (Turkce karakterli yollar sorun cikarabilir)
$work = 'C:\MiniWinFix_ClamDB'
New-Item -ItemType Directory -Path $work -Force | Out-Null
$conf = Join-Path $work 'freshclam.conf'
Set-Content -Path $conf -Encoding ASCII -Value @(
    'DatabaseMirror database.clamav.net'
    "DatabaseDirectory $work"
)
Write-Host '==> Virus imzalari indiriliyor (freshclam)...' -ForegroundColor Cyan
& (Join-Path $Destination 'freshclam.exe') "--config-file=$conf" "--datadir=$work" --stdout
if ($LASTEXITCODE -ne 0) { throw "freshclam basarisiz (kod $LASTEXITCODE). Internet baglantisini kontrol edin; ClamAV surumu cok eskiyse yeni zip indirin." }

$db = Join-Path $Destination 'database'
New-Item -ItemType Directory -Path $db -Force | Out-Null
Get-ChildItem $work -File | Where-Object { $_.Extension -match '^\.(cvd|cld|cud|sign)$' } | Copy-Item -Destination $db -Force
$size = (Get-ChildItem $db -File | Measure-Object Length -Sum).Sum / 1MB
Write-Host ("==> Hazir: {0}  (imza veritabani {1:N0} MB)" -f $Destination, $size) -ForegroundColor Green
