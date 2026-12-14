<#
.SYNOPSIS
    MiniWinFix bootable medyasini (ISO ve/veya USB) Windows ADK + WinPE/WinRE ile olusturur
    veya mevcut MiniWinFix_Build uzerinden yalnizca betikleri/ISO'yu gunceller.

.DESCRIPTION
    Tam derleme gereksinimleri (derlemeyi yapan bilgisayarda):
      - Windows 10/11, yonetici PowerShell
      - Windows ADK (Deployment Tools) + Windows PE add-on (ayni surum)
        https://learn.microsoft.com/windows-hardware/get-started/adk-install

    -UseWinRE ile:
      - Standart WinPE yerine Windows Kurtarma Ortami (winre.wim) taban alinir.
      - Boylece ISO icinde dogrudan cevrimdisi Sistem Geri Yukleme (rstrui.exe) ve WinRE (recenv.exe) hazir gelir.

    -UpdateMediaOnly ile:
      - ADK veya yonetici izni gerekmeden mevcut MiniWinFix_Build\media icindeki betikleri
        gunceller ve dual BIOS+UEFI bootable ISO'yu (Windows IMAPI2FS ile) yeniden olusturur.
      - startnet.cmd acilista medyadaki \MiniWinFix\MiniWinFix.ps1 kopyasini otomatik calistirir.

.EXAMPLE
    .\Build-MiniWinFix.ps1                           # Standart WinPE ISO (.\Output\MiniWinFix.iso)
.EXAMPLE
    .\Build-MiniWinFix.ps1 -UseWinRE                 # WinRE tabanli ISO (gomulu rstrui.exe Sistem Geri Yukleme)
.EXAMPLE
    .\Build-MiniWinFix.ps1 -UseWinRE -WinReWim D:\winre.wim -UsbDrive F
.EXAMPLE
    .\Build-MiniWinFix.ps1 -UpdateMediaOnly          # Mevcut MiniWinFix_Build ile hizli ISO guncelleme (ADK gerektirmez)
#>
[CmdletBinding()]
param(
    [string]$WorkDir     = 'C:\MiniWinFix_Build',
    [string]$OutputIso,                               # varsayilan: <betik klasoru>\Output\MiniWinFix.iso
    [string]$UsbDrive,
    [string]$DriversPath,                             # varsayilan: <betik klasoru>\Drivers
    [string]$InputLocale = '041f:0000041f',          # Turkce Q klavye. F klavye: 041f:0001041f
    [string]$TimeZone    = 'Turkey Standard Time',
    [int]$ScratchSpaceMB = 512,
    [switch]$UseWinRE,                                # winre.wim tabani kullan (gomulu rstrui.exe + recenv.exe)
    [string]$WinReWim,                                # istege bagli ozel winre.wim yolu (-UseWinRE otomatik etkinlesir)
    [switch]$UpdateMediaOnly,                         # mevcut media + bootbins ile hizli ISO guncelle (ADK gerekmez)
    [switch]$NoIso
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1'de $PSScriptRoot param varsayilanlarinda bos gelebilir; burada coz
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir -and $MyInvocation.MyCommand.Path) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }
if (-not $OutputIso)   { $OutputIso   = Join-Path $ScriptDir 'Output\MiniWinFix.iso' }
if (-not $DriversPath) { $DriversPath = Join-Path $ScriptDir 'Drivers' }
if ($WinReWim)         { $UseWinRE = $true }

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }

function Invoke-Checked {
    param([string]$File, [string[]]$Arguments)
    Write-Host "    $File $($Arguments -join ' ')" -ForegroundColor DarkGray
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Komut basarisiz (kod $LASTEXITCODE): $File" }
}

# ADK ortaminda (DandISetEnv) bir cmd komutu calistirir
function Invoke-AdkCmd {
    param([string]$CommandLine)
    $tmp = Join-Path $env:TEMP ("mwf_adk_{0}.cmd" -f (Get-Random))
    Set-Content -Path $tmp -Encoding ASCII -Value @(
        '@echo off'
        "call `"$Script:DandI`" >nul"
        $CommandLine
        'exit /b %ERRORLEVEL%'
    )
    & cmd.exe /c "`"$tmp`""
    $code = $LASTEXITCODE
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    if ($code -ne 0) { throw "ADK komutu basarisiz (kod $code): $CommandLine" }
}

# Windows yerlesik IMAPI2FS COM API ile dual BIOS + UEFI bootable UDF 1.02 ISO olusturur (ADK gerektirmez)
function New-HybridBootIso {
    param(
        [Parameter(Mandatory)][string]$MediaDir,
        [Parameter(Mandatory)][string]$BiosBootBin,
        [Parameter(Mandatory)][string]$UefiBootBin,
        [Parameter(Mandatory)][string]$IsoPath,
        [string]$VolumeName = 'MINIWINFIX'
    )
    if (-not (Test-Path -LiteralPath $MediaDir))    { throw "Medya klasoru bulunamadi: $MediaDir" }
    if (-not (Test-Path -LiteralPath $BiosBootBin)) { throw "BIOS boot bin bulunamadi: $BiosBootBin" }
    if (-not (Test-Path -LiteralPath $UefiBootBin)) { throw "UEFI boot bin bulunamadi: $UefiBootBin" }

    $isoHelper = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

public static class MwfIsoWriter {
    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    private static extern void SHCreateStreamOnFileEx(
        string pszFile, uint grfMode, uint dwAttributes, bool fCreate,
        IStream pstmTemplate, out IStream ppstm);

    public static IStream OpenReadStream(string path) {
        IStream stm;
        // STGM_READ | STGM_SHARE_DENY_WRITE = 0x20
        SHCreateStreamOnFileEx(path, 0x00000020, 0, false, null, out stm);
        return stm;
    }

    public static void WriteIStreamToFile(object comStream, string outPath) {
        IStream src = (IStream)comStream;
        byte[] buf = new byte[4 * 1024 * 1024];
        IntPtr readPtr = Marshal.AllocCoTaskMem(sizeof(int));
        try {
            using (FileStream fs = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.None)) {
                while (true) {
                    src.Read(buf, buf.Length, readPtr);
                    int n = Marshal.ReadInt32(readPtr);
                    if (n <= 0) break;
                    fs.Write(buf, 0, n);
                }
            }
        }
        finally {
            Marshal.FreeCoTaskMem(readPtr);
            Marshal.ReleaseComObject(src);
        }
    }
}
'@
    if (-not ([System.Management.Automation.PSTypeName]'MwfIsoWriter').Type) {
        Add-Type -TypeDefinition $isoHelper -Language CSharp
    }

    $biosStream = [MwfIsoWriter]::OpenReadStream($BiosBootBin)
    $uefiStream = [MwfIsoWriter]::OpenReadStream($UefiBootBin)
    try {
        $bootBios = New-Object -ComObject IMAPI2FS.BootOptions
        $bootBios.Manufacturer = 'Microsoft'
        $bootBios.PlatformId = 0         # PlatformX86 (BIOS)
        $bootBios.AssignBootImage($biosStream)
        $bootBios.Emulation = 0          # EmulationNone (AssignBootImage sonrasinda ayarlanmali)

        $bootUefi = New-Object -ComObject IMAPI2FS.BootOptions
        $bootUefi.Manufacturer = 'Microsoft'
        $bootUefi.PlatformId = 0xEF      # PlatformEFI (UEFI)
        $bootUefi.AssignBootImage($uefiStream)
        $bootUefi.Emulation = 0          # EmulationNone (1.44MB efisys.bin icin otomatik floppy emulasyonunu kapat)

        $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
        $fsi.FileSystemsToCreate = 4     # FsiFileSystemUDF (oscdimg -u2 ile uyumlu)
        $fsi.UDFRevision = 0x102         # UDF 1.02
        $fsi.FreeMediaBlocks = 0         # Sinirsiz ISO boyutu
        $fsi.VolumeName = $VolumeName
        $rawBoots = [object[]]@($bootBios.PSObject.BaseObject, $bootUefi.PSObject.BaseObject)
        $fsi.GetType().InvokeMember('BootImageOptionsArray', [System.Reflection.BindingFlags]::SetProperty, $null, $fsi, @(,$rawBoots))
        $fsi.Root.AddTree($MediaDir, $false)

        $result = $fsi.CreateResultImage()
        New-Item -ItemType Directory -Path (Split-Path -Parent $IsoPath) -Force | Out-Null
        [MwfIsoWriter]::WriteIStreamToFile($result.ImageStream, $IsoPath)
    }
    finally {
        try { [Runtime.InteropServices.Marshal]::ReleaseComObject($biosStream) | Out-Null } catch { }
        try { [Runtime.InteropServices.Marshal]::ReleaseComObject($uefiStream) | Out-Null } catch { }
    }
}

# Yerel bilgisayarda veya kurtarma bolumunde winre.wim bulur
function Find-LocalWinReWim {
    param([string]$TempOut)
    $direct = 'C:\Windows\System32\Recovery\winre.wim'
    if (Test-Path -LiteralPath $direct) { return $direct }
    try {
        $info = (& reagentc.exe /info 2>&1) -join "`n"
        if ($info -match '(\\\\\?\\GLOBALROOT\\[^\r\n]+)') {
            $dir = $Matches[1].Trim()
            $src = Join-Path $dir 'winre.wim'
            Write-Host "    WinRE konumu bulundu: $src" -ForegroundColor DarkGray
            & cmd.exe /c "copy /y `"$src`" `"$TempOut`"" | Out-Null
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $TempOut) -and ((Get-Item -LiteralPath $TempOut).Length -gt 100MB)) {
                return $TempOut
            }
        }
    } catch { }
    return $null
}

$src = Join-Path $ScriptDir 'src'
if (-not (Test-Path (Join-Path $src 'MiniWinFix\MiniWinFix.ps1'))) { throw "Kaynak bulunamadi: $src" }

# ---------------------------------------------------------------- Hizli medya / ISO guncelleme modu (-UpdateMediaOnly)
if ($UpdateMediaOnly) {
    if (-not (Test-Path (Join-Path $WorkDir 'media\sources\boot.wim'))) {
        $localWork = Join-Path $ScriptDir 'MiniWinFix_Build'
        if (Test-Path (Join-Path $localWork 'media\sources\boot.wim')) { $WorkDir = $localWork }
        else { throw "Mevcut MiniWinFix_Build bulunamadi ($WorkDir veya $localWork). Tam derleme icin -UpdateMediaOnly olmadan ADK ile calistirin." }
    }
    $media = Join-Path $WorkDir 'media'
    $mm = Join-Path $media 'MiniWinFix'
    Step "Medya dosyalari guncelleniyor: $mm"
    New-Item -ItemType Directory -Path $mm -Force | Out-Null
    Set-Content -Path (Join-Path $media 'MiniWinFix.tag') -Value 'MiniWinFix boot media' -Encoding ASCII
    Copy-Item (Join-Path $src 'MiniWinFix\MiniWinFix.ps1') $mm -Force
    Copy-Item (Join-Path $src 'MiniWinFix\config.psd1')    $mm -Force
    Copy-Item (Join-Path $src 'MiniWinFix\Start.cmd')      $mm -Force
    foreach ($d in 'Drivers', 'Sources', 'Logs') { New-Item -ItemType Directory -Path (Join-Path $mm $d) -Force | Out-Null }

    $biosBin = Join-Path $WorkDir 'bootbins\etfsboot.com'
    $uefiBin = Join-Path $WorkDir 'bootbins\efisys.bin'
    if (-not $NoIso) {
        Step "Dual BIOS+UEFI ISO olusturuluyor (IMAPI2FS): $OutputIso"
        $tmpIso = Join-Path $WorkDir 'MiniWinFix.iso'
        New-HybridBootIso -MediaDir $media -BiosBootBin $biosBin -UefiBootBin $uefiBin -IsoPath $tmpIso
        New-Item -ItemType Directory -Path (Split-Path -Parent $OutputIso) -Force | Out-Null
        if ((Resolve-Path $tmpIso).Path -ine $OutputIso) { Copy-Item $tmpIso $OutputIso -Force }
        Write-Host "    ISO hazir: $OutputIso" -ForegroundColor Green
        Write-Host '    Not: Medyadaki MiniWinFix\MiniWinFix.ps1 startnet.cmd tarafindan otomatik kullanilir.' -ForegroundColor DarkGray
        Write-Host '    Gomulu rstrui.exe (WinRE) icin yonetici PowerShell + Windows ADK ile: .\Build-MiniWinFix.ps1 -UseWinRE' -ForegroundColor Yellow
    }
    Write-Host "`nTamamlandi." -ForegroundColor Green
    return
}

# ---------------------------------------------------------------- Tam derleme on kontrolleri (ADK)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Tam derleme yonetici PowerShell ile calistirilmalidir (yalnizca betik/ISO guncellemek icin -UpdateMediaOnly kullanabilirsiniz).' }

$kits = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots' -ErrorAction SilentlyContinue).KitsRoot10
if (-not $kits) { throw 'Windows ADK bulunamadi. ADK (Deployment Tools) kurun.' }
$adk = Join-Path $kits 'Assessment and Deployment Kit'
$Script:DandI = Join-Path $adk 'Deployment Tools\DandISetEnv.bat'
$peRoot = Join-Path $adk 'Windows Preinstallation Environment'
$ocs = Join-Path $peRoot 'amd64\WinPE_OCs'
if (-not (Test-Path $Script:DandI)) { throw "Deployment Tools bulunamadi: $Script:DandI" }
if (-not (Test-Path $ocs)) { throw "WinPE eklentisi bulunamadi: $peRoot  (Windows PE add-on for the ADK kurun)" }

$dism = Join-Path $adk 'Deployment Tools\amd64\DISM\dism.exe'
if (-not (Test-Path $dism)) { $dism = 'dism.exe' }
$bootsect = Join-Path $adk 'Deployment Tools\amd64\BCDBoot\bootsect.exe'

$resolvedWinRe = $null
$tempWinRe = Join-Path $env:TEMP ("mwf_winre_{0}.wim" -f (Get-Random))
if ($UseWinRE) {
    if ($WinReWim) {
        if (-not (Test-Path -LiteralPath $WinReWim)) { throw "Belirtilen winre.wim bulunamadi: $WinReWim" }
        $resolvedWinRe = (Resolve-Path -LiteralPath $WinReWim).Path
    }
    else {
        Step 'Yerel Windows Kurtarma Ortami (winre.wim) araniyor'
        $resolvedWinRe = Find-LocalWinReWim -TempOut $tempWinRe
        if (-not $resolvedWinRe) {
            throw 'Yerel winre.wim bulunamadi. Windows 11 ISO (install.wim -> Windows\System32\Recovery\winre.wim) dosyasindan cikarip -WinReWim <yol> ile verin.'
        }
    }
    Write-Host "    WinRE tabani kullanilacak: $resolvedWinRe" -ForegroundColor Green
}

if ($UsbDrive) {
    $UsbDrive = $UsbDrive.Substring(0, 1).ToUpperInvariant()
    $vol = Get-Volume -DriveLetter $UsbDrive -ErrorAction Stop
    $disk = Get-Partition -DriveLetter $UsbDrive | Get-Disk
    if ($disk.IsBoot -or $disk.IsSystem) { throw "${UsbDrive}: sistem diski! Iptal edildi." }
    Write-Host ("`n${UsbDrive}: -> Disk {0} '{1}' {2:N1} GB ({3})" -f $disk.Number, $disk.FriendlyName, ($disk.Size / 1GB), $disk.BusType) -ForegroundColor Yellow
    Write-Host '    Bu surucudeki TUM VERILER SILINECEK.' -ForegroundColor Yellow
    if ((Read-Host '    Devam etmek icin EVET yazin') -cne 'EVET') { throw 'Kullanici iptal etti.' }
}

# ---------------------------------------------------------------- copype
$mount = Join-Path $WorkDir 'mount'
if (Test-Path $WorkDir) {
    Step "Eski calisma klasoru temizleniyor: $WorkDir"
    if (Test-Path (Join-Path $mount 'Windows')) { & $dism /Unmount-Image "/MountDir:$mount" /Discard | Out-Null }
    & $dism /Cleanup-Mountpoints | Out-Null
    Remove-Item $WorkDir -Recurse -Force
}
Step 'WinPE iskeleti kopyalaniyor (copype amd64)'
Invoke-AdkCmd "copype amd64 `"$WorkDir`""

$wim = Join-Path $WorkDir 'media\sources\boot.wim'
if ($resolvedWinRe) {
    Step 'boot.wim yerine winre.wim kopyalaniyor (Sistem Geri Yukleme / rstrui.exe destegi)'
    Copy-Item -LiteralPath $resolvedWinRe -Destination $wim -Force
    Set-ItemProperty -LiteralPath $wim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $tempWinRe) { Remove-Item -LiteralPath $tempWinRe -Force -ErrorAction SilentlyContinue }
}

Step 'boot.wim baglaniyor'
Invoke-Checked $dism @('/Mount-Image', "/ImageFile:$wim", '/Index:1', "/MountDir:$mount")

$committed = $false
try {
    # ------------------------------------------------------------ Paketler
    Step 'WinPE bilesenleri ekleniyor'
    $installedTxt = ((& $dism "/Image:$mount" /Get-Packages) -join "`n")
    $pkgs = 'WinPE-WMI', 'WinPE-NetFx', 'WinPE-Scripting', 'WinPE-PowerShell', 'WinPE-StorageWMI',
            'WinPE-DismCmdlets', 'WinPE-SecureStartup', 'WinPE-EnhancedStorage', 'WinPE-FMAPI'
    foreach ($p in $pkgs) {
        $cab = Join-Path $ocs "$p.cab"
        if (-not (Test-Path $cab)) { Write-Warning "$p bulunamadi, atlaniyor."; continue }
        if ($installedTxt -match [regex]::Escape("${p}-Package")) {
            Write-Host "    $p zaten yuklu (WinRE), atlaniyor." -ForegroundColor DarkGray
            continue
        }
        Invoke-Checked $dism @("/Image:$mount", '/Add-Package', "/PackagePath:$cab")
        $lang = Join-Path $ocs "en-us\${p}_en-us.cab"
        if (Test-Path $lang) { Invoke-Checked $dism @("/Image:$mount", '/Add-Package', "/PackagePath:$lang") }
    }

    if ($UseWinRE) {
        $hasRstrui = Test-Path (Join-Path $mount 'Windows\System32\rstrui.exe')
        if ($hasRstrui) { Write-Host '    Dogrulandi: Windows\System32\rstrui.exe imajda hazir!' -ForegroundColor Green }
        else { Write-Warning 'Uyari: winre.wim icinde rstrui.exe bulunamadi!' }
    }

    # ------------------------------------------------------------ Suruculer
    if ((Test-Path $DriversPath) -and (Get-ChildItem $DriversPath -Recurse -Filter *.inf -ErrorAction SilentlyContinue)) {
        Step "Suruculer ekleniyor: $DriversPath"
        Invoke-Checked $dism @("/Image:$mount", '/Add-Driver', "/Driver:$DriversPath", '/Recurse')
    }
    else { Write-Host "    (Surucu klasoru bos: $DriversPath)" -ForegroundColor DarkGray }

    # ------------------------------------------------------------ MiniWinFix dosyalari
    Step 'MiniWinFix dosyalari kopyalaniyor'
    $dest = Join-Path $mount 'MiniWinFix'
    Copy-Item (Join-Path $src 'MiniWinFix') $dest -Recurse -Force
    New-Item -ItemType Directory -Path (Join-Path $dest 'Tools') -Force | Out-Null
    if (Test-Path $bootsect) {
        # Motor once Tools\bootsect.exe'yi kullanir. WinPE'de System32\bootsect.exe genelde zaten
        # vardir (TrustedInstaller sahipli, uzerine yazilamaz); sadece yoksa ekle.
        Copy-Item $bootsect (Join-Path $dest 'Tools\bootsect.exe') -Force
        $sysBs = Join-Path $mount 'Windows\System32\bootsect.exe'
        if (-not (Test-Path $sysBs)) { Copy-Item $bootsect $sysBs }
    }
    else { Write-Warning 'bootsect.exe bulunamadi; MBR/VBR onarimi bootrec yoksa yapilamaz.' }

    $startnet = Join-Path $mount 'Windows\System32\startnet.cmd'
    try { Copy-Item (Join-Path $src 'startnet.cmd') $startnet -Force -ErrorAction Stop }
    catch {
        Write-Host '    startnet.cmd korumali; sahiplik aliniyor...' -ForegroundColor DarkGray
        & takeown.exe /F $startnet /A | Out-Null
        & icacls.exe $startnet /grant '*S-1-5-32-544:F' | Out-Null
        Copy-Item (Join-Path $src 'startnet.cmd') $startnet -Force -ErrorAction Stop
    }

    # WinRE tabaninda winpeshl.ini varsa recenv.exe yerine startnet.cmd (MiniWinFix) acilsin
    $winpeshl = Join-Path $mount 'Windows\System32\winpeshl.ini'
    if ($UseWinRE -and (Test-Path -LiteralPath $winpeshl)) {
        Write-Host '    WinRE winpeshl.ini MiniWinFix baslatacak sekilde guncelleniyor...' -ForegroundColor DarkGray
        try {
            & takeown.exe /F $winpeshl /A | Out-Null
            & icacls.exe $winpeshl /grant '*S-1-5-32-544:F' | Out-Null
            Rename-Item -LiteralPath $winpeshl 'winpeshl.ini.orig' -Force -ErrorAction Stop
        } catch { Write-Warning "winpeshl.ini yeniden adlandirilamadi: $_" }
    }

    # ------------------------------------------------------------ Bolgesel ayarlar
    Step 'Klavye, saat dilimi ve scratch alani ayarlaniyor'
    Invoke-Checked $dism @("/Image:$mount", "/Set-InputLocale:$InputLocale")
    Invoke-Checked $dism @("/Image:$mount", "/Set-TimeZone:$TimeZone")
    Invoke-Checked $dism @("/Image:$mount", "/Set-ScratchSpace:$ScratchSpaceMB")

    Step 'Imaj kaydediliyor'
    Invoke-Checked $dism @('/Unmount-Image', "/MountDir:$mount", '/Commit')
    $committed = $true
}
finally {
    if (-not $committed) {
        Write-Warning 'Hata olustu; imaj degisiklikler kaydedilmeden ayriliyor.'
        & $dism /Unmount-Image "/MountDir:$mount" /Discard | Out-Null
    }
}

# ---------------------------------------------------------------- Medya koku (USB'de duzenlenebilir dosyalar)
Step 'Medya koku hazirlaniyor'
$media = Join-Path $WorkDir 'media'
Set-Content -Path (Join-Path $media 'MiniWinFix.tag') -Value 'MiniWinFix boot media' -Encoding ASCII
$mm = Join-Path $media 'MiniWinFix'
New-Item -ItemType Directory -Path $mm -Force | Out-Null
Copy-Item (Join-Path $src 'MiniWinFix\config.psd1') $mm -Force
foreach ($d in 'Drivers', 'Sources', 'Logs') { New-Item -ItemType Directory -Path (Join-Path $mm $d) -Force | Out-Null }
Set-Content -Path (Join-Path $mm 'Drivers\BENIOKU.txt') -Encoding ASCII -Value 'Buraya koyulan .inf suruculer (Intel RST/VMD, RAID, NVMe) acilista drvload ile otomatik yuklenir.'
Set-Content -Path (Join-Path $mm 'Sources\BENIOKU.txt') -Encoding ASCII -Value 'DISM onarim kaynagi: hedef Windows ile ayni surumun install.wim veya install.esd dosyasini buraya koyun.'
$clamSrc = Join-Path $ScriptDir 'ClamAV'
if (Test-Path (Join-Path $clamSrc 'clamscan.exe')) {
    Write-Host '    ClamAV medyaya ekleniyor (imaja degil; RAM kullanmaz)...' -ForegroundColor DarkGray
    Copy-Item $clamSrc (Join-Path $mm 'ClamAV') -Recurse -Force
}
else { Write-Host '    (ClamAV yok: virus taramasi sadece baslangic noktasi analizi yapar. Bkz. Prepare-ClamAV.ps1)' -ForegroundColor DarkGray }

# ---------------------------------------------------------------- ISO / USB
if (-not $NoIso) {
    Step "ISO olusturuluyor: $OutputIso"
    New-Item -ItemType Directory -Path (Split-Path $OutputIso) -Force | Out-Null
    $tmpIso = Join-Path $WorkDir 'MiniWinFix.iso'
    Invoke-AdkCmd "MakeWinPEMedia /ISO /F `"$WorkDir`" `"$tmpIso`""
    Copy-Item $tmpIso $OutputIso -Force
    Write-Host "    ISO hazir: $OutputIso" -ForegroundColor Green
}
if ($UsbDrive) {
    Step "USB olusturuluyor: ${UsbDrive}:"
    Invoke-AdkCmd "MakeWinPEMedia /UFD /F `"$WorkDir`" ${UsbDrive}:"
    Write-Host "    USB hazir: ${UsbDrive}:" -ForegroundColor Green
}

Write-Host "`nTamamlandi." -ForegroundColor Green
