<#
.SYNOPSIS
    MiniWinFix - Windows 7 / 8 / 8.1 / 10 / 11 icin otomatik acilis (boot), guncelleme
    ve BCD/MBR tani + onarim motoru. WinPE icinde calismak uzere tasarlanmistir.

.DESCRIPTION
    Bulunan her cevrimdisi (offline) Windows kurulumu icin sirasiyla:
      0. Hazirda bekletme / Hizli Baslatma imaji (hiberfil.sys) temizligi
      1. Disk sagligi (SMART) + dosya sistemi (dirty bit, CHKDSK)
      2. Kayit defteri hive butunlugu (SYSTEM/SOFTWARE/SAM/SECURITY/DEFAULT) + RegBack geri yukleme
         Acilis hatasi kanitlari: Otomatik Onarim logu (SrtTrail), mavi ekran dokumleri (STOP kodu)
         Acilis ayarlari: cekirdek acilis suruculeri, sinif filtreleri, Driver Verifier, Winlogon
      3. Bekleyen / takili kalmis guncellemeler (pending.xml -> DISM RevertPendingActions),
         SoftwareDistribution / catroot2 sifirlama
      4. Depolama surucusu baslatma ayarlari (AHCI/RAID/NVMe degisikligi -> 0x7B), BootExecute
      5. Acilis: sistem bolumu, boot dosyalari, BCD (bozuk/eksik/yanlis girdi), SafeBoot takilmasi,
         MBR / VBR (BIOS) ve aktif bolum
      6. Bos disk alani
      7. DISM bilesen deposu (Win8+), SFC cevrimdisi
    Her degisiklikten once yedek alinir: <WinSurucu>:\MiniWinFix_Backup\<zaman>\

.PARAMETER Mode
    Menu | Auto | Diagnose | Boot | Update | Disk | Integrity | Malware | RemoveUpdates | MoveBoot | SystemRestore

.PARAMETER TargetDrive
    Sadece verilen surucu harf(ler)indeki Windows kurulumlarini isle. Orn: -TargetDrive D,E

.PARAMETER ConfigPath
    Alternatif config.psd1 yolu.
#>
[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Auto', 'Diagnose', 'Boot', 'Update', 'Disk', 'Integrity', 'Malware', 'RemoveUpdates', 'MoveBoot', 'SystemRestore')]
    [string]$Mode = 'Menu',
    [string[]]$TargetDrive,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$Script:Version  = '1.3.0'
$Script:Root     = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
$Script:Stamp    = Get-Date -Format 'yyyyMMdd_HHmmss'
$Script:Results  = New-Object System.Collections.Generic.List[object]
$Script:Installs = @()
$Script:IsWinPE  = Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT'
$Script:FixMode  = $true
$Script:TempLetters = New-Object System.Collections.Generic.List[object]
$Script:RebuiltStores = @{}
$Script:LogFile  = Join-Path $env:TEMP "MiniWinFix_$($Script:Stamp).log"
$Script:EspGuid  = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$Script:Cfg      = $null
$Script:UpdateCacheMode = $null   # oturum bazli ResetUpdateCache override
$Script:ForceMoveBoot = $false    # menu 9: boot'u Windows diskine tasi (config'den bagimsiz)

#region ---------------------------------------------------------------- Yardimcilar

function Write-LogFile {
    param([string]$Text)
    try { Add-Content -Path $Script:LogFile -Value $Text -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'FIX', 'STEP', 'DEBUG')]
        [string]$Level = 'INFO'
    )
    $line = '{0} [{1,-5}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    Write-LogFile $line
    if ($Level -eq 'DEBUG') { return }
    switch ($Level) {
        'OK'    { Write-Host $line -ForegroundColor Green }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'FIX'   { Write-Host $line -ForegroundColor Cyan }
        'STEP'  { Write-Host ''; Write-Host ('=== ' + $Message + ' ===') -ForegroundColor White }
        default { Write-Host $line -ForegroundColor Gray }
    }
}

# Status: OK | FIXED | PROBLEM | WARN | FAIL | SKIP | INFO
function Add-Result {
    param([string]$Target, [string]$Check, [string]$Status, [string]$Detail)
    $Script:Results.Add([pscustomobject]@{ Target = $Target; Check = $Check; Status = $Status; Detail = $Detail })
    $lvl = switch ($Status) {
        'OK'      { 'OK' }
        'FIXED'   { 'FIX' }
        'FAIL'    { 'ERROR' }
        'PROBLEM' { 'WARN' }
        'WARN'    { 'WARN' }
        default   { 'INFO' }
    }
    Write-Log ("[{0}] {1}: {2} - {3}" -f $Target, $Check, $Status, $Detail) $lvl
}

function Invoke-Exe {
    param(
        [Parameter(Mandatory)] [string]$FilePath,
        [string[]]$ArgumentList = @(),
        [switch]$Live,
        [switch]$Unicode
    )
    Write-LogFile ("> {0} {1}" -f $FilePath, ($ArgumentList -join ' '))
    $prevEnc = [Console]::OutputEncoding
    $lines = @()
    try {
        if ($Unicode) { [Console]::OutputEncoding = [System.Text.Encoding]::Unicode }
        if ($Live) {
            $lines = & $FilePath @ArgumentList 2>&1 | ForEach-Object {
                $s = ("$_" -replace "`0", '')
                if ($s.Trim()) { Write-Host "    $s" -ForegroundColor DarkGray }
                $s
            }
        }
        else {
            $lines = & $FilePath @ArgumentList 2>&1 | ForEach-Object { ("$_" -replace "`0", '') }
        }
        $code = $LASTEXITCODE
    }
    catch {
        $lines = @("$_")
        $code = -1
    }
    finally {
        if ($Unicode) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
    }
    $text = ($lines -join "`r`n")
    Write-LogFile $text
    Write-LogFile "< exit=$code"
    [pscustomobject]@{ ExitCode = $code; Output = $text }
}

function Invoke-Diskpart {
    param([string[]]$Commands)
    $f = Join-Path $env:TEMP ("mwf_dp_{0}.txt" -f (Get-Random))
    Set-Content -Path $f -Value $Commands -Encoding ASCII
    $r = Invoke-Exe -FilePath 'diskpart.exe' -ArgumentList @('/s', $f)
    Remove-Item $f -Force -ErrorAction SilentlyContinue
    $r
}

function Read-Choice {
    param([string]$Prompt, [int]$TimeoutSec = 0, [string]$Default = '')
    if ($TimeoutSec -gt 0) { Write-Host ("{0} [{1} sn icinde secim yapilmazsa: {2}] " -f $Prompt, $TimeoutSec, $Default) -NoNewline -ForegroundColor White }
    else { Write-Host "$Prompt " -NoNewline -ForegroundColor White }
    $deadline = if ($TimeoutSec -gt 0) { (Get-Date).AddSeconds($TimeoutSec) } else { [datetime]::MaxValue }
    try {
        while ((Get-Date) -lt $deadline) {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq 'Enter') { Write-Host $Default; return $Default }
                Write-Host $k.KeyChar
                return ([string]$k.KeyChar).ToUpperInvariant()
            }
            Start-Sleep -Milliseconds 100
        }
    }
    catch {
        $v = Read-Host
        if (-not $v) { return $Default }
        return $v.Substring(0, 1).ToUpperInvariant()
    }
    Write-Host $Default
    return $Default
}

function Get-MediaRoot {
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        try {
            if ($d.IsReady -and (Test-Path (Join-Path $d.Name 'MiniWinFix.tag'))) { return $d.Name }
        } catch { }
    }
    return $null
}

function Get-UsedLetters {
    $used = @()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) { $used += $d.Name.Substring(0, 1).ToUpperInvariant() }
    try { foreach ($v in Get-Volume -ErrorAction Stop) { if ("$($v.DriveLetter)" -match '^[A-Za-z]$') { $used += "$($v.DriveLetter)".ToUpperInvariant() } } } catch { }
    $used | Select-Object -Unique
}

function Get-FreeDriveLetter {
    $used = Get-UsedLetters
    foreach ($l in 'S', 'T', 'R', 'Q', 'P', 'O', 'N', 'M', 'L', 'K', 'J', 'I', 'H', 'Y', 'Z') {
        if ($used -notcontains $l) { return $l }
    }
    return $null
}

function Get-OsFamily {
    param([int]$Build)
    if ($Build -ge 22000) { return 'Windows 11' }
    if ($Build -ge 10240) { return 'Windows 10' }
    if ($Build -ge 9600)  { return 'Windows 8.1' }
    if ($Build -ge 9200)  { return 'Windows 8' }
    if ($Build -ge 7600)  { return 'Windows 7' }
    if ($Build -ge 6000)  { return 'Windows Vista' }
    return 'Bilinmeyen'
}

function Get-PEFirmware {
    try {
        $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name PEFirmwareType -ErrorAction Stop).PEFirmwareType
        if ($v -eq 2) { return 'UEFI' }
        if ($v -eq 1) { return 'BIOS' }
    } catch { }
    if ($env:firmware_type) { if ($env:firmware_type -match 'UEFI') { return 'UEFI' } else { return 'BIOS' } }
    return 'Bilinmiyor'
}

function Get-CfgValue {
    param([string]$Name)
    $Script:Cfg[$Name]
}

function Import-MwfConfig {
    $cfg = @{
        AutoStartSeconds        = 20
        DefaultMode             = 'Auto'
        RunChkdskFix            = $true
        RestoreRegBack          = $true
        RevertPendingUpdates    = $true
        ResetUpdateCache        = 'WhenPending'   # Always | WhenPending | Never
        DisableSandboxFor0x800f0905 = $true       # RollupFix kaldirmada 0x800f0905 gelirse Windows Sandbox'i cevrimdisi kapatip tekrar dene
        FixKnownBadUpdateDrivers = $true          # Win11 24H2/25H2/26H2 + VBS acilmama dongusu (eski PxHlpa64.sys <= 3.1.16)
        FixStorageDrivers       = $true
        FixBootExecute          = $true
        DisableAutoRebootOnBsod = $true
        ClearHibernation        = $true
        FixBootCriticalDrivers  = $true
        FixClassFilters         = $true
        DisableDriverVerifier   = $true
        FixWinlogon             = $true
        FixBcdMemoryLimits      = $true
        RepairBoot              = $true
        MoveBootToWindowsDisk   = $false
        FixMbr                  = $true
        SetLegacyBootMenu       = $false
        DisableAutoRecoveryLoop = $false
        CleanupWhenLowSpace     = $true
        LowSpaceThresholdGB     = 2
        RunDism                 = $true
        RunSfc                  = $true
        SkipHeavyOnUnhealthyDisk = $true
        UninstallUpdatesDays    = 0
        RunMalwareScan          = $true
        RunClamAV               = $true
        ClamScope               = 'Quick'
        ClamQuarantine          = $false
        AutorunAllowList        = @('^USER_ESRV_SVC_QUEENCREEK\b', '\\Intel\\SUR\\QUEENCREEK\\')
        WriteLogToTarget        = $true
        RebootWhenDone          = $false
    }
    $candidates = @()
    if ($ConfigPath) { $candidates += $ConfigPath }
    $media = Get-MediaRoot
    if ($media) { $candidates += (Join-Path $media 'MiniWinFix\config.psd1') }
    $candidates += (Join-Path $Script:Root 'config.psd1')
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) {
            try {
                $user = Import-PowerShellDataFile -Path $c -ErrorAction Stop
                foreach ($k in $user.Keys) { $cfg[$k] = $user[$k] }
                Write-Log "Yapilandirma yuklendi: $c" DEBUG
                break
            }
            catch { Write-Log "Yapilandirma okunamadi ($c): $_" WARN }
        }
    }
    $Script:Cfg = $cfg
}

function Get-BackupDir {
    param($Inst)
    $dir = Join-Path "$($Inst.Drive):\" ("MiniWinFix_Backup\" + $Script:Stamp)
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $dir
}

function Backup-Item {
    param($Inst, [string]$Path, [string]$Tag)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $dest = Join-Path (Get-BackupDir $Inst) ("{0}_{1}" -f $Tag, (Split-Path $Path -Leaf))
        Copy-Item -LiteralPath $Path -Destination $dest -Force -ErrorAction Stop
        Write-Log "Yedek alindi: $Path -> $dest" DEBUG
        return $true
    }
    catch {
        Write-Log "Yedek alinamadi ($Path): $_" WARN
        return $false
    }
}

#endregion

#region ---------------------------------------------------------------- Hive / ham disk

function Mount-OfflineHive {
    param([string]$HivePath, [string]$Name)
    $key = "HKLM\MWF_$Name"
    $null = & reg.exe unload $key 2>&1
    $out = & reg.exe load $key $HivePath 2>&1
    if ($LASTEXITCODE -eq 0) { return "HKLM:\MWF_$Name" }
    Write-Log "reg load basarisiz ($HivePath): $out" DEBUG
    return $null
}

function Dismount-OfflineHive {
    param([string]$Name)
    for ($i = 0; $i -lt 6; $i++) {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        $null = & reg.exe unload "HKLM\MWF_$Name" 2>&1
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Milliseconds 500
    }
    Write-Log "Hive bosaltilamadi: HKLM\MWF_$Name" WARN
    return $false
}

$Script:RawReaderReady = $false
function Initialize-RawReader {
    if ($Script:RawReaderReady) { return $true }
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class MwfRaw {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
    public static byte[] Read(string device, int size) {
        SafeFileHandle h = CreateFile(device, 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        using (FileStream fs = new FileStream(h, FileAccess.Read, 4096)) {
            byte[] b = new byte[size];
            int n = fs.Read(b, 0, size);
            return b;
        }
    }
}
'@
        $Script:RawReaderReady = $true
    }
    catch { Write-Log "Ham disk okuyucu derlenemedi: $_" DEBUG }
    return $Script:RawReaderReady
}

function Get-RawSector {
    param([string]$Device)
    if (-not (Initialize-RawReader)) { return $null }
    try { return [MwfRaw]::Read($Device, 4096) }
    catch { Write-Log "Ham okuma basarisiz ($Device): $_" DEBUG; return $null }
}

#endregion

#region ---------------------------------------------------------------- Kesif

function Import-MediaDrivers {
    if (-not $Script:IsWinPE) { return }
    $m = Get-MediaRoot
    if (-not $m) { return }
    $dir = Join-Path $m 'MiniWinFix\Drivers'
    if (-not (Test-Path $dir)) { return }
    $infs = Get-ChildItem -Path $dir -Recurse -Filter *.inf -ErrorAction SilentlyContinue
    if (-not $infs) { return }
    Write-Log "USB uzerindeki suruculer yukleniyor ($($infs.Count) adet .inf)..."
    foreach ($i in $infs) {
        $r = Invoke-Exe -FilePath 'drvload.exe' -ArgumentList @($i.FullName)
        if ($r.ExitCode -eq 0) { Write-Log "Surucu yuklendi: $($i.Name)" DEBUG }
    }
    Start-Sleep -Seconds 3
}

# WinPE'de: SAN politikasi yuzunden cevrimdisi kalan diskleri ac, harfsiz veri bolumlerine harf ata
# (aksi halde Windows kurulumu hic bulunamaz). Imza cakismasi olan diske DOKUNULMAZ: cevrimici
# yapmak disk imzasini degistirir ve BCD'yi bozar.
function Initialize-Disks {
    if (-not $Script:IsWinPE) { return }
    $changed = $false
    try {
        foreach ($d in @(Get-Disk -ErrorAction Stop | Where-Object { $_.IsOffline })) {
            if ("$($d.OfflineReason)" -ne 'Policy') {
                Write-Log "Disk $($d.Number) cevrimdisi (neden: $($d.OfflineReason)); otomatik acilmadi." WARN
                continue
            }
            try {
                Set-Disk -Number $d.Number -IsOffline $false -ErrorAction Stop
                Write-Log "Disk $($d.Number) cevrimdisiydi (SAN politikasi); cevrimici yapildi." WARN
                $changed = $true
            }
            catch { Write-Log "Disk $($d.Number) cevrimici yapilamadi: $_" WARN }
        }
    } catch { }
    if ($changed) { Start-Sleep -Seconds 2 }
    try {
        $basic = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
        foreach ($p in @(Get-Partition -ErrorAction Stop)) {
            if ("$($p.DriveLetter)" -match '^[A-Za-z]$') { continue }
            if ($p.Size -lt 16GB) { continue }
            $isData = ("$($p.GptType)" -ieq $basic) -or ([int]$p.MbrType -eq 7)
            if (-not $isData) { continue }
            try {
                $p | Add-PartitionAccessPath -AssignDriveLetter -ErrorAction Stop
                Write-Log "Disk $($p.DiskNumber) / Bolum $($p.PartitionNumber) harfsizdi; gecici surucu harfi atandi." WARN
                $changed = $true
            }
            catch { Write-Log "Bolume harf atanamadi (Disk $($p.DiskNumber) / Bolum $($p.PartitionNumber)): $_" DEBUG }
        }
    } catch { }
    if ($changed) { Start-Sleep -Seconds 2 }
}

function Unlock-BitLockerVolumes {
    if (-not (Get-Command manage-bde.exe -ErrorAction SilentlyContinue)) { return }
    $vols = @()
    try { $vols = Get-Volume -ErrorAction Stop | Where-Object { "$($_.DriveLetter)" -match '^[A-WYZa-wyz]$' } } catch { return }
    foreach ($v in $vols) {
        $L = "$($v.DriveLetter)".ToUpperInvariant()
        $st = (Invoke-Exe -FilePath 'manage-bde.exe' -ArgumentList @('-status', "${L}:")).Output
        if ($st -notmatch 'Lock Status:\s+Locked') { continue }
        Write-Log "${L}: surucusu BitLocker ile KILITLI." WARN
        $c = Read-Choice -Prompt "  ${L}: icin kurtarma anahtari girmek ister misiniz? (E/H)" -TimeoutSec 30 -Default 'H'
        if ($c -ne 'E') {
            Add-Result "${L}:" 'BitLocker' 'SKIP' 'Birim kilitli; kurtarma anahtari olmadan onarim yapilamaz.'
            continue
        }
        $key = Read-Host '  48 haneli kurtarma anahtari (tireli)'
        $r = Invoke-Exe -FilePath 'manage-bde.exe' -ArgumentList @('-unlock', "${L}:", '-RecoveryPassword', $key.Trim())
        if ($r.ExitCode -eq 0) { Add-Result "${L}:" 'BitLocker' 'OK' 'Kilit acildi.' }
        else { Add-Result "${L}:" 'BitLocker' 'FAIL' 'Kilit acilamadi (anahtar hatali olabilir).' }
    }
}

function Get-InstallInfo {
    param([string]$L)
    $win = "${L}:\Windows"
    $inst = [pscustomobject]@{
        Drive = $L; WinDir = $win; Label = "${L}:"
        Name = ''; Family = ''; Build = 0; EditionId = ''; Arch = ''
        DiskNumber = -1; PartitionNumber = -1; PartitionStyle = ''; BootMode = ''
        SysPartition = $null; SysLetter = $null; SysNeedsActive = $false; SysOnOtherDisk = $false
        DiskHealth = 'Bilinmiyor'; HeavyAllowed = $true; PackageCache = $null
    }
    # Mimari
    if (Test-Path "$win\SysArm32") { $inst.Arch = 'ARM64' }
    elseif (Test-Path "$win\SysWOW64") { $inst.Arch = 'x64' }
    else { $inst.Arch = 'x86' }
    # Derleme numarasi (dosya surumu, hive bozuk olsa da calisir)
    try {
        $vi = (Get-Item "$win\System32\ntoskrnl.exe" -ErrorAction Stop).VersionInfo
        $inst.Build = [int]$vi.FileBuildPart
    } catch { }
    # SOFTWARE hive'dan urun adi / gercek build
    $hk = Mount-OfflineHive -HivePath "$win\System32\config\SOFTWARE" -Name "INFO_$L"
    if ($hk) {
        try {
            $cv = Get-ItemProperty "$hk\Microsoft\Windows NT\CurrentVersion" -ErrorAction Stop
            if ($cv.ProductName) { $inst.Name = $cv.ProductName }
            if ($cv.EditionID) { $inst.EditionId = $cv.EditionID }
            if ($cv.CurrentBuild -and ([int]$cv.CurrentBuild) -gt 0) { $inst.Build = [int]$cv.CurrentBuild }
            $cv = $null
        } catch { }
        Dismount-OfflineHive -Name "INFO_$L" | Out-Null
    }
    $inst.Family = Get-OsFamily $inst.Build
    if (-not $inst.Name) { $inst.Name = $inst.Family }
    if ($inst.Build -ge 22000) { $inst.Name = $inst.Name -replace 'Windows 10', 'Windows 11' }
    $inst.Label = "${L}: $($inst.Name) ($($inst.Arch), build $($inst.Build))"
    $inst
}

function Resolve-BootLayout {
    param($Inst)
    try {
        $p = Get-Partition -DriveLetter $Inst.Drive -ErrorAction Stop
        $d = Get-Disk -Number $p.DiskNumber -ErrorAction Stop
    }
    catch {
        Write-Log "$($Inst.Drive): icin disk/bolum bilgisi alinamadi (dinamik disk?): $_" WARN
        return
    }
    $Inst.DiskNumber = $d.Number
    $Inst.PartitionNumber = $p.PartitionNumber
    $Inst.PartitionStyle = "$($d.PartitionStyle)"

    try {
        $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { "$($_.DeviceId)" -eq "$($d.Number)" } | Select-Object -First 1
        if ($pd) { $Inst.DiskHealth = "$($pd.HealthStatus)" }
    } catch { }

    $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue)
    if ($Inst.PartitionStyle -eq 'GPT') {
        $Inst.BootMode = 'UEFI'
        $esp = $parts | Where-Object { "$($_.GptType)" -eq $Script:EspGuid } | Select-Object -First 1
        if (-not $esp) {
            $esp = Get-Partition -ErrorAction SilentlyContinue | Where-Object { "$($_.GptType)" -eq $Script:EspGuid } | Select-Object -First 1
            if ($esp) { $Inst.SysOnOtherDisk = $true; Write-Log "ESP baska bir diskte bulundu (Disk $($esp.DiskNumber))." WARN }
        }
        $Inst.SysPartition = $esp
    }
    else {
        $espMbr = $parts | Where-Object { [int]$_.MbrType -eq 0xEF } | Select-Object -First 1
        if ($espMbr -and (Get-PEFirmware) -eq 'UEFI') {
            $Inst.BootMode = 'UEFI'
            $Inst.SysPartition = $espMbr
        }
        else {
            $Inst.BootMode = 'BIOS'
            $active = $parts | Where-Object { $_.IsActive } | Select-Object -First 1
            if ($active) { $Inst.SysPartition = $active }
            else {
                # Aktif bolum yok: "System Reserved" benzeri kucuk NTFS bolum, yoksa Windows bolumu
                $Inst.SysNeedsActive = $true
                $small = $parts | Where-Object { $_.PartitionNumber -ne $p.PartitionNumber -and $_.Size -lt 1.5GB -and [int]$_.MbrType -eq 7 } | Select-Object -First 1
                if ($small) { $Inst.SysPartition = $small } else { $Inst.SysPartition = $p }
            }
        }
    }
}

function Find-WindowsInstallations {
    $found = @()
    $media = Get-MediaRoot
    $targets = @()
    if ($TargetDrive) { $targets = $TargetDrive | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() } }
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $d.IsReady) { continue }
        if (@('Fixed', 'Removable') -notcontains "$($d.DriveType)") { continue }
        $L = $d.Name.Substring(0, 1).ToUpperInvariant()
        if ($Script:IsWinPE -and $L -eq 'X') { continue }
        if ($media -and $media.Substring(0, 1).ToUpperInvariant() -eq $L) { continue }
        if ($targets.Count -gt 0 -and $targets -notcontains $L) { continue }
        if (-not (Test-Path "${L}:\Windows\System32\config\SYSTEM")) { continue }
        if (-not $Script:IsWinPE -and $L -eq $env:SystemDrive.Substring(0, 1).ToUpperInvariant()) {
            Write-Log "${L}: su anda calisan sistem; cevrimdisi onarim icin atlandi." WARN
            continue
        }
        $inst = Get-InstallInfo -L $L
        Resolve-BootLayout -Inst $inst
        $found += $inst
    }
    # Yeni derlemeler sonda: ayni sistem bolumunu paylasanlarda en yeni varsayilan olur
    @($found | Sort-Object Build)
}

function Mount-SystemPartition {
    param($Inst)
    $sp = $Inst.SysPartition
    if (-not $sp) { return $false }
    $cur = "$($sp.DriveLetter)"
    if ($cur -match '^[A-Za-z]$') { $Inst.SysLetter = $cur.ToUpperInvariant(); return $true }
    foreach ($t in $Script:TempLetters) {
        if ($t.Disk -eq $sp.DiskNumber -and $t.Part -eq $sp.PartitionNumber) { $Inst.SysLetter = $t.Letter; return $true }
    }
    $l = Get-FreeDriveLetter
    if (-not $l) { Write-Log 'Bos surucu harfi kalmadi.' ERROR; return $false }
    Invoke-Diskpart @("select disk $($sp.DiskNumber)", "select partition $($sp.PartitionNumber)", "assign letter=$l") | Out-Null
    Start-Sleep -Seconds 1
    if (Test-Path "${l}:\") {
        $Script:TempLetters.Add([pscustomobject]@{ Disk = $sp.DiskNumber; Part = $sp.PartitionNumber; Letter = $l })
        $Inst.SysLetter = $l
        Write-Log "Sistem bolumu (Disk $($sp.DiskNumber) / Bolum $($sp.PartitionNumber)) ${l}: olarak baglandi." DEBUG
        return $true
    }
    Write-Log "Sistem bolumune harf atanamadi (Disk $($sp.DiskNumber) / Bolum $($sp.PartitionNumber))." ERROR
    return $false
}

function Dismount-TempLetters {
    foreach ($t in $Script:TempLetters) {
        Invoke-Diskpart @("select disk $($t.Disk)", "select partition $($t.Part)", "remove letter=$($t.Letter) noerr") | Out-Null
    }
    $Script:TempLetters.Clear()
}

#endregion

#region ---------------------------------------------------------------- 1. Disk / dosya sistemi

function Test-FileSystemStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    # SMART / saglik
    switch ($Inst.DiskHealth) {
        'Healthy'   { Add-Result $T 'Disk sagligi' 'OK' "Disk $($Inst.DiskNumber): Healthy" }
        'Bilinmiyor' { Add-Result $T 'Disk sagligi' 'INFO' 'SMART/saglik bilgisi okunamadi.' }
        default {
            Add-Result $T 'Disk sagligi' 'WARN' "Disk $($Inst.DiskNumber) durumu: $($Inst.DiskHealth). ONCE VERILERI YEDEKLEYIN, disk degisimi gerekebilir."
            if (Get-CfgValue 'SkipHeavyOnUnhealthyDisk') { $Inst.HeavyAllowed = $false }
        }
    }

    $vol = $null
    try { $vol = Get-Volume -DriveLetter $Inst.Drive -ErrorAction Stop } catch { }
    if ($vol -and "$($vol.FileSystem)" -ne 'NTFS') {
        Add-Result $T 'Dosya sistemi' 'FAIL' "Dosya sistemi: '$($vol.FileSystem)' (NTFS bekleniyordu)."
        return
    }

    $dirty = (Invoke-Exe -FilePath 'fsutil.exe' -ArgumentList @('dirty', 'query', $T)).Output -match 'is Dirty'
    Write-Log "CHKDSK (salt okunur) calistiriliyor: $T ..."
    $ro = Invoke-Exe -FilePath 'chkdsk.exe' -ArgumentList @($T) -Live
    $hasErr = $dirty -or ($ro.ExitCode -ne 0)
    if (-not $hasErr) { Add-Result $T 'Dosya sistemi' 'OK' 'CHKDSK hata bulmadi.'; return }

    $why = @(); if ($dirty) { $why += 'dirty bit set' }; if ($ro.ExitCode -ne 0) { $why += "chkdsk kodu $($ro.ExitCode)" }
    if (-not $Script:FixMode -or -not (Get-CfgValue 'RunChkdskFix')) {
        Add-Result $T 'Dosya sistemi' 'PROBLEM' ("Hata bulundu ({0}). Onerilen: chkdsk {1} /f /x" -f ($why -join ', '), $T)
        return
    }
    if (-not $Inst.HeavyAllowed) {
        Add-Result $T 'Dosya sistemi' 'WARN' 'Hata var ama disk sagliksiz; veri kaybini onlemek icin chkdsk /f atlandi. Once yedek alin.'
        return
    }
    Write-Log "CHKDSK /F calistiriliyor: $T (uzun surebilir)..." FIX
    $fx = Invoke-Exe -FilePath 'chkdsk.exe' -ArgumentList @($T, '/f', '/x') -Live
    if ($fx.ExitCode -in 0, 1, 2) { Add-Result $T 'Dosya sistemi' 'FIXED' "chkdsk /f tamamlandi (kod $($fx.ExitCode))." }
    else { Add-Result $T 'Dosya sistemi' 'FAIL' "chkdsk /f hatalari duzeltemedi (kod $($fx.ExitCode))." }
}

#endregion

#region ---------------------------------------------------------------- 2. Kayit defteri

function Test-RegistryStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $cfgDir = "$($Inst.WinDir)\System32\config"
    foreach ($h in 'SYSTEM', 'SOFTWARE', 'SAM', 'SECURITY', 'DEFAULT') {
        $path = Join-Path $cfgDir $h
        $ok = $false
        if ((Test-Path $path) -and ((Get-Item $path -Force).Length -gt 0)) {
            $name = "CHK_$($Inst.Drive)_$h"
            if (Mount-OfflineHive -HivePath $path -Name $name) { $ok = $true; Dismount-OfflineHive -Name $name | Out-Null }
        }
        if ($ok) { Write-Log "Hive saglam: $h" DEBUG; continue }

        $rb = Join-Path $cfgDir "RegBack\$h"
        $rbOk = (Test-Path $rb) -and ((Get-Item $rb -Force).Length -gt 0)
        if (-not $rbOk) {
            Add-Result $T "Registry $h" 'FAIL' 'Hive bozuk/eksik ve RegBack yedegi yok (Win10 1803+ varsayilan bos). Sistem Geri Yukleme veya onarim kurulumu gerekebilir.'
            continue
        }
        if (-not $Script:FixMode -or -not (Get-CfgValue 'RestoreRegBack')) {
            Add-Result $T "Registry $h" 'PROBLEM' "Hive bozuk. RegBack yedegi mevcut ($((Get-Item $rb -Force).LastWriteTime))."
            continue
        }
        Backup-Item $Inst $path 'hive' | Out-Null
        foreach ($lg in Get-ChildItem $cfgDir -Filter "$h.LOG*" -Force -ErrorAction SilentlyContinue) {
            Backup-Item $Inst $lg.FullName 'hive' | Out-Null
            Rename-Item $lg.FullName ("{0}.mwf_{1}" -f $lg.Name, $Script:Stamp) -Force -ErrorAction SilentlyContinue
        }
        try {
            Copy-Item $rb $path -Force -ErrorAction Stop
            $name = "CHK2_$($Inst.Drive)_$h"
            if (Mount-OfflineHive -HivePath $path -Name $name) {
                Dismount-OfflineHive -Name $name | Out-Null
                Add-Result $T "Registry $h" 'FIXED' "RegBack yedeginden geri yuklendi ($((Get-Item $rb -Force).LastWriteTime))."
            }
            else { Add-Result $T "Registry $h" 'FAIL' 'RegBack yedegi de yuklenemedi.' }
        }
        catch { Add-Result $T "Registry $h" 'FAIL' "Geri yukleme hatasi: $_" }
    }
}

#endregion

#region ---------------------------------------------------------------- 3. Guncellemeler

# DISM PowerShell cmdlet'leri ayri bir powershell.exe surecinde calistirilir: ayni surecte
# calisinca DISM API cevrimdisi imaji acik tutup sonraki dism.exe / sfc cagrilarini kilitleyebiliyor.
$Script:PkgHelper = @'
param([string]$Path, [string]$Scratch, [string]$Out, [string]$Remove)
$ErrorActionPreference = 'Stop'
try {
    if ($Remove) {
        Remove-WindowsPackage -Path $Path -PackageName $Remove -ScratchDirectory $Scratch -NoRestart | Out-Null
        'OK' | Export-Clixml -Path $Out
    }
    else {
        Get-WindowsPackage -Path $Path -ScratchDirectory $Scratch |
            Select-Object PackageName, @{ n = 'PackageState'; e = { "$($_.PackageState)" } }, @{ n = 'ReleaseType'; e = { "$($_.ReleaseType)" } }, InstallTime |
            Export-Clixml -Path $Out
    }
    exit 0
}
catch { "$($_.Exception.Message)" | Export-Clixml -Path $Out; exit 1 }
'@

$Script:TargetDismCache = @{}

# Hedef Windows'un kendi dism.exe + Dism klasoru WinPE'dekinden yeniyse (orn. Win11 24H2/25H2/26H2
# 26100.xxxx hizmet yigini vs eski WinPE 26100.1 DISM), hedef diski kilitlememek icin RAM temp'e
# kopyalayip (~14 MB) onu kullaniriz.
function Get-TargetDismCopy {
    param($Inst)
    $key = $Inst.Drive
    if ($Script:TargetDismCache.ContainsKey($key)) { return $Script:TargetDismCache[$key] }
    $Script:TargetDismCache[$key] = $null
    $peArch = if ([Environment]::Is64BitOperatingSystem) { 'x64' } else { 'x86' }
    if ($Inst.Arch -ne $peArch) { return $null }
    $srcExe = Join-Path $Inst.WinDir 'System32\dism.exe'
    $srcDir = Join-Path $Inst.WinDir 'System32\Dism'
    if (-not (Test-Path -LiteralPath $srcExe) -or -not (Test-Path -LiteralPath $srcDir)) { return $null }
    try {
        $peExe = Join-Path $env:SystemRoot 'System32\dism.exe'
        $peVer = if (Test-Path -LiteralPath $peExe) { (Get-Item -LiteralPath $peExe -ErrorAction Stop).VersionInfo.FileVersionRaw } else { [version]'0.0.0.0' }
        $tgVer = (Get-Item -LiteralPath $srcExe -ErrorAction Stop).VersionInfo.FileVersionRaw
        if ($tgVer -le $peVer) {
            Write-Log "DISM surumu: WinPE ($peVer) >= hedef ($tgVer); WinPE DISM kullanilacak." DEBUG
            return $null
        }
        $dst = Join-Path $env:TEMP ("mwf_dism_{0}" -f $key)
        if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path (Join-Path $dst 'Dism') -Force | Out-Null
        Copy-Item -LiteralPath $srcExe -Destination (Join-Path $dst 'dism.exe') -Force -ErrorAction Stop
        Copy-Item -Path (Join-Path $srcDir '*') -Destination (Join-Path $dst 'Dism') -Recurse -Force -ErrorAction Stop
        $outExe = Join-Path $dst 'dism.exe'
        if (Test-Path -LiteralPath $outExe) {
            Write-Log "Hedef Windows DISM ($tgVer > WinPE $peVer) RAM temp'e hazirlandi: $outExe" DEBUG
            $Script:TargetDismCache[$key] = $outExe
            return $outExe
        }
    }
    catch { Write-Log "Hedef DISM kopyalanamadi: $_" DEBUG }
    return $null
}

# CBS kayit defterinde bekleyen islem veya pending.xml var mi?
function Test-CbsPending {
    param($Inst)
    if (Test-Path -LiteralPath "$($Inst.WinDir)\WinSxS\pending.xml") { return $true }
    $sw = "$($Inst.WinDir)\System32\config\SOFTWARE"
    if (-not (Test-Path -LiteralPath $sw)) { return $false }
    $hn = "CBSP_$($Inst.Drive)"
    $hk = Mount-OfflineHive -HivePath $sw -Name $hn
    if (-not $hk) { return $false }
    $has = $false
    try {
        $cbs = "$hk\Microsoft\Windows\CurrentVersion\Component Based Servicing"
        $sp = Get-ItemProperty -LiteralPath "$cbs\SessionsPending" -ErrorAction SilentlyContinue
        if ($sp -and [int]$sp.Exclusive -gt 0) { $has = $true }
        if (-not $has -and (Test-Path -LiteralPath "$cbs\PackagesPending")) {
            if (@(Get-ChildItem -LiteralPath "$cbs\PackagesPending" -ErrorAction SilentlyContinue).Count -gt 0) { $has = $true }
        }
        if (-not $has -and (Test-Path -LiteralPath "$cbs\RebootInProgress")) { $has = $true }
        $sp = $null
    }
    catch { }
    finally { Dismount-OfflineHive -Name $hn | Out-Null }
    return $has
}

# CBS kayit defterinden paketlerin kalicilik (Permanent / Checkpoint) ve durum bayraklarini okur
function Get-CbsPackageFlags {
    param($Inst, [string[]]$PackageNames)
    $map = @{}
    if (-not $PackageNames) { return $map }
    $sw = "$($Inst.WinDir)\System32\config\SOFTWARE"
    if (-not (Test-Path -LiteralPath $sw)) { return $map }
    $hn = "CBSF_$($Inst.Drive)"
    $hk = Mount-OfflineHive -HivePath $sw -Name $hn
    if (-not $hk) { return $map }
    try {
        $base = "$hk\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages"
        foreach ($pn in $PackageNames) {
            $k = Join-Path $base $pn
            if (-not (Test-Path -LiteralPath $k)) { continue }
            $props = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue
            if (-not $props) { continue }
            $perm = $false
            if ($null -ne $props.Permanent -and [int]$props.Permanent -ne 0) { $perm = $true }
            $map[$pn] = [pscustomobject]@{
                Permanent    = $perm
                CurrentState = if ($null -ne $props.CurrentState) { [int]$props.CurrentState } else { -1 }
            }
            $props = $null
        }
    }
    catch { Write-Log "CBS paket bayraklari okunamadi: $_" DEBUG }
    finally { Dismount-OfflineHive -Name $hn | Out-Null }
    return $map
}

function Get-DismLogErrorHint {
    param([string]$LogPath, $Inst)
    $hints = @()
    $files = @()
    if ($LogPath -and (Test-Path -LiteralPath $LogPath)) { $files += $LogPath }
    $cbsLog = "$($Inst.WinDir)\Logs\CBS\CBS.log"
    if (Test-Path -LiteralPath $cbsLog) { $files += $cbsLog }
    foreach ($f in $files) {
        try {
            $tail = @(Get-Content -LiteralPath $f -Tail 120 -ErrorAction Stop)
            foreach ($ln in $tail) {
                if ($ln -match 'CBS_E_[A-Z0-9_]+') { $hints += $Matches[0] }
                elseif ($ln -match '0x800f0905.*(permanent|checkpoint|sandbox|disposable|missing|corrupt|delta|psfx)') { $hints += $Matches[1] }
                elseif ($ln -match 'Cannot uninstall permanent package|permanent package') { $hints += 'Kalici/Checkpoint paket (kaldirilamaz)' }
                elseif ($ln -match 'Containers-DisposableClientVM') { $hints += 'Windows Sandbox (Containers-DisposableClientVM) kilidi' }
            }
        } catch { }
    }
    $uniq = @($hints | Select-Object -Unique | Select-Object -First 3)
    if ($uniq) { return ('CBS ipucu: ' + ($uniq -join ', ')) }
    return ''
}

function Invoke-DismRemovePackage {
    param($Inst, [string]$PackageName, [string]$DismExe = 'dism.exe', [string]$Tag = 'pe')
    Clear-LoadedHives
    $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    $dismLog = Join-Path $env:TEMP ("mwf_dism_rm_{0}_{1}.log" -f $Tag, (Get-Random))
    try {
        # Not: cevrimdisi /Image: modunda /NoRestart gecersizdir (Error 87); bu yuzden eklenmez.
        $r = Invoke-Exe -FilePath $DismExe -ArgumentList @(
            "/Image:$($Inst.Drive):\",
            "/ScratchDir:$scratch",
            '/Remove-Package',
            "/PackageName:$PackageName",
            "/LogPath:$dismLog"
        ) -Live
    }
    finally {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
    $errCode = ''
    if ($r.Output -match '(0x[0-9a-fA-F]{8})') { $errCode = $Matches[1].ToLowerInvariant() }
    elseif ($r.ExitCode -ne 0) {
        try { $errCode = ('0x{0:x8}' -f ([uint32]([BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$r.ExitCode), 0)))) } catch { $errCode = "$($r.ExitCode)" }
    }
    $hint = if ($r.ExitCode -notin 0, 3010) { Get-DismLogErrorHint -LogPath $dismLog -Inst $Inst } else { '' }
    [pscustomobject]@{
        Ok        = ($r.ExitCode -in 0, 3010)
        ExitCode  = $r.ExitCode
        ErrorCode = $errCode
        Output    = $r.Output
        LogPath   = $dismLog
        Hint      = $hint
    }
}

# Win11 24H2/25H2/26H2 (build 26100+) uzerinde Windows Sandbox (Containers-DisposableClientVM) acik
# oldugunda RollupFix kaldirma 0x800f0905 hatasi verebiliyor. Aciksa cevrimdisi kapatir.
function Test-AndDisableSandboxOffline {
    param($Inst, [string]$DismExe = 'dism.exe')
    Clear-LoadedHives
    $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    try {
        $info = Invoke-Exe -FilePath $DismExe -ArgumentList @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Get-FeatureInfo', '/FeatureName:Containers-DisposableClientVM')
        if ($info.ExitCode -ne 0 -or $info.Output -notmatch 'State\s*:\s*Enable') { return $false }
        Write-Log 'Windows Sandbox (Containers-DisposableClientVM) etkin gorunuyor; 0x800f0905 kilidini acmak icin cevrimdisi kapatiliyor...' FIX
        $dis = Invoke-Exe -FilePath $DismExe -ArgumentList @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Disable-Feature', '/FeatureName:Containers-DisposableClientVM') -Live
        if ($dis.ExitCode -in 0, 3010) {
            Add-Result "$($Inst.Drive):" 'Windows Sandbox' 'FIXED' '0x800f0905 guncelleme kaldirma kilidini acmak icin Containers-DisposableClientVM cevrimdisi kapatildi (gerekirse Windows acilinca tekrar acilabilir).'
            return $true
        }
        Write-Log "Containers-DisposableClientVM kapatilamadi (kod $($dis.ExitCode))." WARN
        return $false
    }
    finally {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-PackageHelper {
    param($Inst, [string]$Remove)
    $helper = Join-Path $env:TEMP 'mwf_pkghelper.ps1'
    Set-Content -Path $helper -Value $Script:PkgHelper -Encoding ASCII
    $out = Join-Path $env:TEMP ("mwf_pkg_{0}.xml" -f (Get-Random))
    $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $helper, '-Path', "$($Inst.Drive):\", '-Scratch', $scratch, '-Out', $out)
    if ($Remove) { $a += @('-Remove', $Remove) }
    $r = Invoke-Exe -FilePath 'powershell.exe' -ArgumentList $a
    $data = $null
    if (Test-Path $out) { try { $data = Import-Clixml -Path $out } catch { }; Remove-Item $out -Force -ErrorAction SilentlyContinue }
    Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue
    [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); Data = $data }
}

# Get-WindowsPackage basarisiz olursa veya WinPE-DismCmdlets yoksa dism.exe /Get-Packages ciktisini ayristirir
function Get-OfflinePackagesViaDismCli {
    param($Inst)
    Clear-LoadedHives
    $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    $dismExe = Get-TargetDismCopy $Inst
    if (-not $dismExe) { $dismExe = 'dism.exe' }
    try {
        $r = Invoke-Exe -FilePath $dismExe -ArgumentList @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Get-Packages', '/Format:Table')
    }
    finally {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($r.ExitCode -ne 0) { return @() }
    $list = @()
    foreach ($ln in ($r.Output -split '\r?\n')) {
        if ($ln -match '^\s*(Package_for_[^\s|]+)\s*\|\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*(.*?)\s*$') {
            $dt = $null
            $rawDt = $Matches[4].Trim()
            if ($rawDt) { try { $dt = [datetime]::Parse($rawDt) } catch { } }
            $list += [pscustomobject]@{
                PackageName  = $Matches[1].Trim()
                PackageState = ($Matches[2].Trim() -replace '\s+', '')
                ReleaseType  = ($Matches[3].Trim() -replace '\s+', '')
                InstallTime  = $dt
            }
        }
    }
    return $list
}

function Get-OfflinePackages {
    param($Inst)
    if ($null -ne $Inst.PackageCache) { return $Inst.PackageCache }
    Write-Log 'Yuklu guncelleme paketleri okunuyor (1-2 dk)...'
    if (Get-Command Get-WindowsPackage -ErrorAction SilentlyContinue) {
        $r = Invoke-PackageHelper $Inst
        if ($r.Ok -and $r.Data) {
            $Inst.PackageCache = @($r.Data)
            return $Inst.PackageCache
        }
        Write-Log "Get-WindowsPackage basarisiz ($($r.Data)); dism.exe /Get-Packages yedegi deneniyor..." WARN
    }
    $cli = @(Get-OfflinePackagesViaDismCli $Inst)
    $Inst.PackageCache = $cli
    $Inst.PackageCache
}

# Kapanmamis MWF_* hive'larini bosaltir (DISM/SFC cevrimdisi imaja erisebilsin)
function Clear-LoadedHives {
    $names = @(Get-ChildItem 'HKLM:\' -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName } | Where-Object { $_ -like 'MWF_*' })
    foreach ($n in $names) {
        Write-Log "Acik kalan hive kapatiliyor: HKLM\$n" WARN
        Dismount-OfflineHive -Name ($n -replace '^MWF_', '') | Out-Null
    }
}

# Kaldirilabilir guncellemeler (en yeni once). Servicing stack, dil paketi vb. haric.
function Get-RemovableUpdates {
    param($Packages)
    @($Packages | Where-Object {
            (@('Installed', 'InstallPending', 'UninstallPending') -contains "$($_.PackageState)") -and
            (@('SecurityUpdate', 'Update', 'Hotfix', 'SoftwareUpdate', 'CriticalUpdate') -contains "$($_.ReleaseType)") -and
            ($_.PackageName -notmatch 'ServicingStack|LanguagePack|FodMetadata|Foundation')
        } | Sort-Object InstallTime -Descending)
}

function Format-PackageName {
    param([string]$Name)
    if ($Name -match '(KB\d{6,8})') { return $Matches[1] }
    $p = $Name -split '~'
    ('{0} {1}' -f ($p[0] -replace '^Package_for_', ''), $p[-1]).Trim()
}

function Get-PackageKindTag {
    param([string]$Name, $CbsFlag)
    $tags = @()
    if ($Name -match 'RollupFix') { $tags += 'LCU' }
    elseif ($Name -match 'DotNetRollup') { $tags += '.NET' }
    elseif ($Name -match 'KB\d{6,8}') { $tags += 'KB' }
    if ($CbsFlag -and $CbsFlag.Permanent) { $tags += 'Kalici' }
    if ($tags) { return '[' + ($tags -join '/') + ']' }
    return ''
}

function Invoke-RevertPending {
    param($Inst)
    $T = "$($Inst.Drive):"
    Backup-Item $Inst "$($Inst.WinDir)\WinSxS\pending.xml" 'update' | Out-Null
    Clear-LoadedHives
    $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    $dismExe = Get-TargetDismCopy $Inst
    if (-not $dismExe) { $dismExe = 'dism.exe' }
    Write-Log "Bekleyen guncelleme islemleri geri aliniyor (DISM: $dismExe)..." FIX
    $r = Invoke-Exe -FilePath $dismExe -ArgumentList @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Cleanup-Image', '/RevertPendingActions') -Live
    if ($r.ExitCode -notin 0, 3010 -and $dismExe -ne 'dism.exe') {
        Write-Log 'Hedef DISM ile RevertPendingActions basarisiz; WinPE DISM ile tekrar deneniyor...' WARN
        $r = Invoke-Exe -FilePath 'dism.exe' -ArgumentList @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Cleanup-Image', '/RevertPendingActions') -Live
    }
    Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue
    $Inst.PackageCache = $null
    if ($r.ExitCode -in 0, 3010) {
        Add-Result $T 'Bekleyen guncelleme' 'FIXED' 'Bekleyen islemler geri alindi. Ilk acilista guncellemeler geri alinacak (birkac dakika surebilir).'
        return $true
    }
    Add-Result $T 'Bekleyen guncelleme' 'FAIL' "DISM RevertPendingActions basarisiz (kod $($r.ExitCode)). Log: X:\Windows\Logs\DISM\dism.log"
    return $false
}

function Remove-OfflineUpdate {
    param($Inst, $Package)
    $T = "$($Inst.Drive):"
    $name = Format-PackageName $Package.PackageName
    $dtStr = if ($Package.InstallTime) { ([datetime]$Package.InstallTime).ToString('yyyy-MM-dd') } else { '?' }

    if (Test-CbsPending $Inst) { Invoke-RevertPending $Inst | Out-Null }

    $cbsFlags = Get-CbsPackageFlags -Inst $Inst -PackageNames @($Package.PackageName)
    $isPerm = $cbsFlags.ContainsKey($Package.PackageName) -and $cbsFlags[$Package.PackageName].Permanent
    if ($isPerm) {
        Write-Log "Uyari: $name CBS'de kalici/checkpoint (Permanent=1) olarak gorunuyor; Windows kaldirmaya izin vermeyebilir." WARN
    }

    Clear-LoadedHives
    $targetDism = Get-TargetDismCopy $Inst
    $firstExe = if ($targetDism) { $targetDism } else { 'dism.exe' }
    $firstTag = if ($targetDism) { 'target' } else { 'pe' }
    $how = if ($targetDism) { 'hedef Windows DISM' } else { 'WinPE DISM' }

    Write-Log "Guncelleme kaldiriliyor: $name ($($Package.PackageName)) [$how] - birkac dakika surebilir" FIX
    $res = Invoke-DismRemovePackage -Inst $Inst -PackageName $Package.PackageName -DismExe $firstExe -Tag $firstTag
    $Inst.PackageCache = $null
    if ($res.Ok) {
        Add-Result $T 'Guncelleme kaldirma' 'FIXED' "$name kaldirildi (kurulum tarihi $dtStr, yontem: $how)."
        return $true
    }

    Write-Log "$name ilk denemede kaldirilamadi ($($res.ErrorCode)). Yedek yontemler deneniyor..." WARN

    # Yedek 1: hedef DISM denendiyse WinPE DISM ile dene
    if ($targetDism) {
        Write-Log "Yedek deneme 1: WinPE dism.exe ile kaldiriliyor..." FIX
        $res2 = Invoke-DismRemovePackage -Inst $Inst -PackageName $Package.PackageName -DismExe 'dism.exe' -Tag 'pe'
        $Inst.PackageCache = $null
        if ($res2.Ok) {
            Add-Result $T 'Guncelleme kaldirma' 'FIXED' "$name kaldirildi (kurulum tarihi $dtStr, yontem: WinPE DISM yedegi)."
            return $true
        }
        if ($res2.ErrorCode) { $res = $res2 }
    }

    # Yedek 2: 0x800f0905 / 0x800f0825 / bekleyen CBS kilidi -> RevertPendingActions + tekrar dene
    $is0905 = ($res.ErrorCode -eq '0x800f0905') -or ($res.Output -match '0x800f0905|-2146498299')
    if ($is0905 -or (Test-CbsPending $Inst)) {
        Write-Log "Yedek deneme 2: Bekleyen CBS islemleri temizlenip (RevertPendingActions) tekrar deneniyor..." FIX
        Invoke-RevertPending $Inst | Out-Null
        $res3 = Invoke-DismRemovePackage -Inst $Inst -PackageName $Package.PackageName -DismExe $firstExe -Tag 'after_revert'
        $Inst.PackageCache = $null
        if ($res3.Ok) {
            Add-Result $T 'Guncelleme kaldirma' 'FIXED' "$name kaldirildi (kurulum tarihi $dtStr, RevertPendingActions sonrasi)."
            return $true
        }
        if ($res3.ErrorCode) { $res = $res3 }
        $is0905 = ($res.ErrorCode -eq '0x800f0905') -or ($res.Output -match '0x800f0905|-2146498299')
    }

    # Yedek 3: Win11 24H2/25H2/26H2 RollupFix 0x800f0905 -> Windows Sandbox (Containers-DisposableClientVM) kilidi
    if ($is0905 -and (Get-CfgValue 'DisableSandboxFor0x800f0905') -and $Package.PackageName -match 'RollupFix|LCU') {
        if (Test-AndDisableSandboxOffline -Inst $Inst -DismExe $firstExe) {
            Write-Log "Yedek deneme 3: Windows Sandbox kapatildi; $name tekrar kaldiriliyor..." FIX
            $res4 = Invoke-DismRemovePackage -Inst $Inst -PackageName $Package.PackageName -DismExe $firstExe -Tag 'after_sandbox'
            $Inst.PackageCache = $null
            if ($res4.Ok) {
                Add-Result $T 'Guncelleme kaldirma' 'FIXED' "$name kaldirildi (kurulum tarihi $dtStr, Windows Sandbox kapatildiktan sonra)."
                return $true
            }
            if ($res4.ErrorCode) { $res = $res4 }
        }
    }

    # Yedek 4: PowerShell Remove-WindowsPackage (DismCmdlets)
    if (Get-Command Remove-WindowsPackage -ErrorAction SilentlyContinue) {
        Write-Log "Yedek deneme 4: Remove-WindowsPackage cmdlet deneniyor..." FIX
        $rp = Invoke-PackageHelper $Inst -Remove $Package.PackageName
        $Inst.PackageCache = $null
        if ($rp.Ok) {
            Add-Result $T 'Guncelleme kaldirma' 'FIXED' "$name kaldirildi (kurulum tarihi $dtStr, Remove-WindowsPackage)."
            return $true
        }
    }

    $extra = @()
    if ($isPerm) { $extra += 'Paket kalici/checkpoint (Permanent=1)' }
    if ($res.Hint) { $extra += $res.Hint }
    if ($is0905) { $extra += '0x800f0905: SSU+LCU/checkpoint kilidi veya WinSxS uyumsuzlugu -> Menu 0/S (Sistem Geri Yukleme / Hedef WinRE / Win11 Guncelleme Kurtarma) kullanin' }
    $detail = "$name kaldirilamadi (kod $($res.ErrorCode))."
    if ($extra) { $detail += ' ' + ($extra -join ' | ') }
    Add-Result $T 'Guncelleme kaldirma' 'FAIL' $detail
    return $false
}

# Otomatik modda: config UninstallUpdatesDays > 0 ise en yeni guncellemeden geriye N gun icindekileri kaldir
function Test-RemoveUpdatesStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $days = [int](Get-CfgValue 'UninstallUpdatesDays')
    if ($days -le 0) { return }
    $list = @(Get-RemovableUpdates (Get-OfflinePackages $Inst))
    if (-not $list -or -not $list[0].InstallTime) { return }
    $cut = ([datetime]$list[0].InstallTime).AddDays(-$days)
    $sel = @($list | Where-Object { $_.InstallTime -and [datetime]$_.InstallTime -ge $cut })
    # RollupFix (LCU) once kaldirilsin ki onceki kaldirma CBS'i bekleyen duruma sokmasin
    $sel = @($sel | Sort-Object @{ e = { if ($_.PackageName -match 'RollupFix') { 0 } else { 1 } } }, @{ e = { $_.InstallTime }; Descending = $true })
    if (-not $Script:FixMode) {
        Add-Result $T 'Guncelleme kaldirma' 'PROBLEM' ("Kaldirilacak son {0} gunluk guncellemeler: {1}" -f $days, (($sel | ForEach-Object { Format-PackageName $_.PackageName }) -join ', '))
        return
    }
    foreach ($p in $sel) { Remove-OfflineUpdate $Inst $p | Out-Null }
}

# Menu 7: son guncellemeleri listeleyip secilenleri kaldirir
function Invoke-UninstallUpdates {
    $Script:Results.Clear()
    $Script:FixMode = $true
    Write-Log 'Son guncellemeleri kaldirma' STEP
    Initialize-Disks
    Unlock-BitLockerVolumes
    $Script:Installs = @(Find-WindowsInstallations)
    if (-not $Script:Installs) { Add-Result '-' 'Kesif' 'FAIL' 'Windows kurulumu bulunamadi.'; Show-Summary; Save-Report; return }
    $inst = $Script:Installs[0]
    if ($Script:Installs.Count -gt 1) {
        for ($i = 0; $i -lt $Script:Installs.Count; $i++) { Write-Host ("  {0}) {1}" -f ($i + 1), $Script:Installs[$i].Label) }
        $c = Read-Choice -Prompt '  Hangi kurulum?' -Default '1'
        if ($c -match '^\d$' -and [int]$c -ge 1 -and [int]$c -le $Script:Installs.Count) { $inst = $Script:Installs[[int]$c - 1] }
    }
    Write-Log $inst.Label
    $list = @(Get-RemovableUpdates (Get-OfflinePackages $inst) | Select-Object -First 15)
    if (-not $list) {
        Add-Result "$($inst.Drive):" 'Guncelleme kaldirma' 'INFO' 'Kaldirilabilir guncelleme bulunamadi (veya paket listesi okunamadi).'
        Show-Summary; Save-Report; return
    }
    $cbsFlags = Get-CbsPackageFlags -Inst $inst -PackageNames @($list | ForEach-Object { $_.PackageName })
    Write-Host ''
    Write-Host '   #  Kurulum tarihi    Durum            Tur           Guncelleme' -ForegroundColor White
    for ($i = 0; $i -lt $list.Count; $i++) {
        $p = $list[$i]
        $tag = Get-PackageKindTag -Name $p.PackageName -CbsFlag $cbsFlags[$p.PackageName]
        $col = if ($cbsFlags[$p.PackageName] -and $cbsFlags[$p.PackageName].Permanent) { 'DarkYellow' } elseif ($p.PackageName -match 'RollupFix') { 'Cyan' } else { 'Gray' }
        Write-Host ("  {0,2}  {1,-16}  {2,-15}  {3,-12}  {4}" -f ($i + 1), $(if ($p.InstallTime) { ([datetime]$p.InstallTime).ToString('yyyy-MM-dd HH:mm') } else { '?' }), $p.PackageState, $tag, (Format-PackageName $p.PackageName)) -ForegroundColor $col
    }
    Write-Host ''
    Write-Host '  Not: [LCU] (RollupFix) toplu guncellemedir; birden cok secimde once LCU kaldirilir.' -ForegroundColor DarkGray
    Write-Host '  [Kalici] isaretli checkpoint paketleri 0x800f0905 verirse Menu 0/S (Sistem Geri Yukleme / WinRE) kullanin.' -ForegroundColor DarkGray
    $ans = Read-Host '  Kaldirilacak numaralar (orn: 1 veya 1,2). Bos = iptal'
    $nums = @($ans -split '[,; ]+' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 1 -and $_ -le $list.Count } | Select-Object -Unique)
    if (-not $nums) { Write-Log 'Iptal edildi.'; return }
    $chosen = @($nums | ForEach-Object { $list[$_ - 1] })
    # Coklu secimde RollupFix (LCU) paketini once kaldir (onceki .NET kaldirmasinin CBS kilidi birakmasini onler)
    if ($chosen.Count -gt 1) {
        $chosen = @($chosen | Sort-Object @{ e = { if ($_.PackageName -match 'RollupFix') { 0 } else { 1 } } })
        Write-Log ("Kaldirma sirasi (once LCU/RollupFix): " + (($chosen | ForEach-Object { Format-PackageName $_.PackageName }) -join ' -> '))
    }
    $anyFixed = $false
    $anyFailed = $false
    foreach ($p in $chosen) {
        if (Remove-OfflineUpdate $inst $p) { $anyFixed = $true } else { $anyFailed = $true }
    }
    if ($anyFixed -and $inst.Build -ge 10240) {
        Write-Host ''
        $pause = Read-Choice -Prompt "  Sorunlu guncelleme tekrar yuklenmesin diye Windows Update 35 gun duraklatilsin mi? (E/H)" -Default 'E'
        if ($pause -eq 'E') { Set-OfflinePauseWindowsUpdate -Inst $inst -Days 35 | Out-Null }
    }
    if ($anyFailed) {
        Write-Host ''
        Write-Host '  Ipucu: Kaldirilamayan guncelleme (0x800f0905 vb.) icin ana menuden [0] veya [S] (Sistem Geri Yukleme /' -ForegroundColor Yellow
        Write-Host '         Hedef WinRE / Win11 Guncelleme Acilmama Hizli Duzeltmesi / Guvenli Mod) secenegini kullanabilirsiniz.' -ForegroundColor Yellow
    }
    Show-Summary
    Save-Report
}

function Test-UpdateStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $win = $Inst.WinDir
    $pending = Test-CbsPending $Inst

    # DISM paket listesi: yarim kalmis (pending) paketler + son kurulan guncellemeler
    $pk = Get-OfflinePackages $Inst
    $stuck = @($pk | Where-Object { "$($_.PackageState)" -match 'Pending' })
    if ($stuck) {
        Add-Result $T 'Yarim kalan paketler' 'INFO' ("{0} paket bekleme durumunda: {1}" -f $stuck.Count, (($stuck | Select-Object -First 3 | ForEach-Object { "$(Format-PackageName $_.PackageName) ($($_.PackageState))" }) -join ', '))
    }
    $recent = @(Get-RemovableUpdates $pk | Select-Object -First 3)
    if ($recent) {
        Add-Result $T 'Son guncellemeler' 'INFO' (($recent | ForEach-Object { "{0} ({1})" -f (Format-PackageName $_.PackageName), $(if ($_.InstallTime) { ([datetime]$_.InstallTime).ToString('yyyy-MM-dd') } else { '?' }) }) -join ', ')
    }
    $needRevert = $pending -or ($stuck.Count -gt 0)

    if ($needRevert) {
        if (-not $Script:FixMode -or -not (Get-CfgValue 'RevertPendingUpdates')) {
            Add-Result $T 'Bekleyen guncelleme' 'PROBLEM' 'Yarim kalmis guncelleme var (pending.xml / CBS bekleyen paket): acilisi engelliyor olabilir. Onerilen: DISM /RevertPendingActions'
        }
        else { Invoke-RevertPending $Inst | Out-Null }
    }
    else { Add-Result $T 'Bekleyen guncelleme' 'OK' 'Yarim kalmis guncelleme yok.' }

    if (Test-Path "$($Inst.Drive):\`$WINDOWS.~BT") {
        Add-Result $T 'Ozellik guncellemesi' 'INFO' "`$WINDOWS.~BT klasoru var: yarim kalmis surum yukseltmesi olabilir."
    }

    $mode = if ($Script:UpdateCacheMode) { $Script:UpdateCacheMode } else { Get-CfgValue 'ResetUpdateCache' }
    $doReset = ($mode -eq 'Always') -or ($mode -eq 'WhenPending' -and $needRevert)
    if (-not $doReset) { return }
    if (-not $Script:FixMode) {
        Add-Result $T 'Update onbellegi' 'PROBLEM' 'SoftwareDistribution / catroot2 sifirlanmasi onerilir.'
        return
    }
    $done = @()
    foreach ($rel in 'SoftwareDistribution', 'System32\catroot2') {
        $p = Join-Path $win $rel
        if (Test-Path $p) {
            try {
                Rename-Item $p ("{0}.mwf_{1}" -f (Split-Path $p -Leaf), $Script:Stamp) -ErrorAction Stop
                $done += $rel
            } catch { Write-Log "$p yeniden adlandirilamadi: $_" WARN }
        }
    }
    if ($done) { Add-Result $T 'Update onbellegi' 'FIXED' ("Sifirlandi (eski klasorler .mwf_{0} olarak saklandi): {1}" -f $Script:Stamp, ($done -join ', ')) }
}

#endregion

#region ---------------------------------------------------------------- 4. Suruculer / SYSTEM ayarlari

function Test-DriverStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $hivePath = "$($Inst.WinDir)\System32\config\SYSTEM"
    if ($Script:FixMode) { Backup-Item $Inst $hivePath 'drivers' | Out-Null }
    $name = "SYS_$($Inst.Drive)"
    $missing = @()
    $hk = Mount-OfflineHive -HivePath $hivePath -Name $name
    if (-not $hk) { Add-Result $T 'Depolama suruculeri' 'SKIP' 'SYSTEM hive yuklenemedi.'; return }
    try {
        $cur = (Get-ItemProperty "$hk\Select" -ErrorAction Stop).Current
        $cs = "$hk\ControlSet{0:D3}" -f [int]$cur
        $drv = "$($Inst.WinDir)\System32\drivers"

        # --- 0x7B INACCESSIBLE_BOOT_DEVICE: bu donanimda diski suren denetleyici surucusu
        # hedef Windows'ta var mi ve acilista (Start=0) yukleniyor mu?
        $peSvcs = @(Get-PEStorageServices)
        $wrong = @()
        if ($peSvcs) {
            $checked = @()
            foreach ($p in $peSvcs) {
                # Oncelik: Windows'un bu cihaz icin kayitli surucusu; yoksa WinPE'nin kullandigi surucu
                $tsvc = Get-OfflineDeviceService -ControlSet $cs -Pnp $p.Pnp
                $svcName = if ($tsvc) { $tsvc } else { $p.Service }
                Write-Log ("Denetleyici: {0} [{1}] -> WinPE: {2}, Windows: {3}" -f $p.Name, $p.Pnp, $p.Service, $(if ($tsvc) { $tsvc } else { '(kayit yok)' })) DEBUG
                if ($checked -contains $svcName) { continue }
                $checked += $svcName
                $k = "$cs\Services\$svcName"
                $img = (Get-ItemProperty $k -ErrorAction SilentlyContinue).ImagePath
                $sys = if (-not $img) { "$drv\$svcName.sys" }
                elseif ("$img" -match '([A-Za-z]):\\(.*)$') { "$($Inst.Drive):\$($Matches[2])" }
                else { Join-Path $Inst.WinDir ("$img" -replace '^(\\SystemRoot\\|%SystemRoot%\\|system32\\)', 'System32\' -replace '^System32\\System32\\', 'System32\') }
                if (-not (Test-Path $k) -or -not (Test-Path $sys)) { $missing += $p; continue }
                $start = (Get-ItemProperty $k -ErrorAction SilentlyContinue).Start
                $ovr = Test-Path "$k\StartOverride"
                if ($start -ne 0 -or $ovr) { $wrong += [pscustomobject]@{ Svc = $svcName; Key = $k; Start = $start; Ovr = $ovr } }
            }
            if (-not $wrong -and -not $missing) {
                Add-Result $T 'Depolama suruculeri' 'OK' ("Disk denetleyici surucusu acilista yukleniyor: {0}" -f ($checked -join ', '))
            }
        }
        else {
            # Denetleyici tespit edilemedi: eski yontemle sadece raporla (yanlis pozitif riski)
            foreach ($svc in 'storahci', 'msahci', 'iaStorV', 'iaStorAVC', 'iaStorVD', 'stornvme') {
                $k = "$cs\Services\$svc"
                if ((Test-Path $k) -and (Test-Path "$drv\$svc.sys") -and ((Get-ItemProperty $k -ErrorAction SilentlyContinue).Start -eq 0)) { $wrong = $null; break }
            }
            if ($null -ne $wrong) { Add-Result $T 'Depolama suruculeri' 'WARN' 'Hicbir disk denetleyici surucusu acilista yuklenmiyor gibi gorunuyor (denetleyici tespit edilemedi, otomatik onarim yapilmadi).' }
            else { Add-Result $T 'Depolama suruculeri' 'OK' 'En az bir disk denetleyici surucusu acilista yukleniyor.' }
            $wrong = @()
        }
        if ($wrong) {
            if (-not $Script:FixMode -or -not (Get-CfgValue 'FixStorageDrivers')) {
                Add-Result $T 'Depolama suruculeri' 'PROBLEM' ("Bu bilgisayarin disk denetleyici surucusu acilista yuklenmiyor: {0}. 0x7B INACCESSIBLE_BOOT_DEVICE verir (BIOS'ta SATA/RAID/VMD modu degismis olabilir)." -f (($wrong | ForEach-Object { "$($_.Svc)(Start=$($_.Start))" }) -join ', '))
            }
            else {
                foreach ($w in $wrong) {
                    Set-ItemProperty -Path $w.Key -Name Start -Value 0 -Type DWord
                    if ($w.Ovr) { Remove-Item "$($w.Key)\StartOverride" -Recurse -Force -ErrorAction SilentlyContinue }
                }
                Add-Result $T 'Depolama suruculeri' 'FIXED' ("Disk denetleyici surucusu acilis surucusu yapildi: {0} (0x7B onarimi)" -f (($wrong | ForEach-Object { "$($_.Svc) Start $($_.Start)->0" }) -join ', '))
            }
        }
        if ($Inst.Build -lt 9200 -and -not (Test-Path "$drv\stornvme.sys")) {
            Add-Result $T 'NVMe destegi' 'INFO' 'Windows 7 kurulumunda yerlesik NVMe surucusu yok (KB2990941). NVMe diske tasindiysa acilmaz.'
        }

        # --- BootExecute (autochk)
        $smKey = "$cs\Control\Session Manager"
        $be = @((Get-ItemProperty $smKey -ErrorAction SilentlyContinue).BootExecute)
        $hasAutochk = ($be -join '|') -match 'autocheck\s+autochk'
        if ($hasAutochk) { Write-Log "BootExecute: $($be -join ' | ')" DEBUG }
        elseif (-not $Script:FixMode -or -not (Get-CfgValue 'FixBootExecute')) {
            Add-Result $T 'BootExecute' 'PROBLEM' "BootExecute 'autocheck autochk *' icermiyor: $($be -join ' | ')"
        }
        else {
            $new = @('autocheck autochk *') + @($be | Where-Object { $_ })
            Set-ItemProperty -Path $smKey -Name BootExecute -Value ([string[]]$new) -Type MultiString
            Add-Result $T 'BootExecute' 'FIXED' "'autocheck autochk *' eklendi."
        }
        $pfr = (Get-ItemProperty $smKey -ErrorAction SilentlyContinue).PendingFileRenameOperations
        if ($pfr) { Add-Result $T 'Bekleyen dosya islemleri' 'INFO' "PendingFileRenameOperations: $(@($pfr).Count) satir." }

        # --- Mavi ekranda otomatik yeniden baslatmayi kapat (hata kodu gorunsun)
        if ($Script:FixMode -and (Get-CfgValue 'DisableAutoRebootOnBsod')) {
            $cc = "$cs\Control\CrashControl"
            if ((Test-Path $cc) -and ((Get-ItemProperty $cc -ErrorAction SilentlyContinue).AutoReboot -ne 0)) {
                Set-ItemProperty -Path $cc -Name AutoReboot -Value 0 -Type DWord
                Add-Result $T 'Mavi ekran' 'FIXED' 'BSOD sonrasi otomatik yeniden baslatma kapatildi (STOP kodu ekranda kalir).'
            }
        }
    }
    catch { Add-Result $T 'Depolama suruculeri' 'FAIL' "Hata: $_" }
    finally { Dismount-OfflineHive -Name $name | Out-Null }

    # Hedef Windows'ta bu denetleyicinin surucusu hic yok -> WinPE'deki surucuyu enjekte et
    foreach ($m in $missing) {
        $inf = Find-PEDriverInf $m.Service
        if (-not $Script:FixMode -or -not (Get-CfgValue 'FixStorageDrivers')) {
            Add-Result $T 'Depolama suruculeri' 'PROBLEM' "Windows'ta bu bilgisayarin disk denetleyici surucusu yok: $($m.Service) ($($m.Name)). 0x7B verir."
            continue
        }
        if (-not $inf -or $Inst.Build -lt 10240) {
            Add-Result $T 'Depolama suruculeri' 'FAIL' ("Windows'ta disk denetleyici surucusu yok: {0} ({1}). BIOS'ta SATA/RAID/VMD modunu Windows kuruldugundaki haline getirin veya surucuyu ekleyin." -f $m.Service, $m.Name)
            continue
        }
        $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
        New-Item -ItemType Directory -Path $scratch -Force | Out-Null
        Write-Log "Disk denetleyici surucusu Windows'a ekleniyor: $inf" FIX
        $r = Invoke-Exe -FilePath 'dism.exe' -ArgumentList @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Add-Driver', "/Driver:$inf")
        Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue
        if ($r.ExitCode -eq 0) { Add-Result $T 'Depolama suruculeri' 'FIXED' "Eksik disk denetleyici surucusu eklendi: $($m.Service) ($($m.Name))." }
        else { Add-Result $T 'Depolama suruculeri' 'FAIL' "Surucu eklenemedi ($($m.Service), kod $($r.ExitCode))." }
    }
}

# WinPE'de diskleri suren denetleyicilerin servis (surucu) adlari
function Get-PEStorageServices {
    $res = @()
    $ctrls = @()
    try { $ctrls += @(Get-CimInstance Win32_SCSIController -ErrorAction Stop) } catch { }
    try { $ctrls += @(Get-CimInstance Win32_IDEController -ErrorAction Stop) } catch { }
    foreach ($c in $ctrls) {
        if (-not $c.PNPDeviceID) { continue }
        $svc = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Enum\$($c.PNPDeviceID)" -Name Service -ErrorAction SilentlyContinue).Service
        if (-not $svc) { continue }
        if ($svc -match '^(usbstor|uaspstor|sdstor|vhdmp|spaceport|ramdisk|storvsp)$') { continue }   # USB bellek, kart okuyucu vb.
        $res += [pscustomobject]@{ Service = $svc; Name = $c.Name; Pnp = $c.PNPDeviceID }
    }
    @($res | Sort-Object Pnp -Unique)
}

# Hedef Windows bu cihaz icin hangi surucuyu kullaniyor? (cevrimdisi SYSTEM\ControlSet\Enum)
function Get-OfflineDeviceService {
    param([string]$ControlSet, [string]$Pnp)
    $enum = "$ControlSet\Enum"
    $exact = Join-Path $enum $Pnp
    if (Test-Path -LiteralPath $exact) {
        $s = (Get-ItemProperty -LiteralPath $exact -ErrorAction SilentlyContinue).Service
        if ($s) { return $s }
    }
    # Ayni cihaz farkli ornek kimligiyle kayitli olabilir (PCI\VEN_x&DEV_y&SUBSYS_z\*)
    $devKey = Join-Path $enum (Split-Path $Pnp -Parent)
    foreach ($n in @(Get-ChildItem -LiteralPath $devKey -Name -ErrorAction SilentlyContinue)) {
        $s = (Get-ItemProperty -LiteralPath (Join-Path $devKey $n) -ErrorAction SilentlyContinue).Service
        if ($s) { return $s }
    }
    $null
}

function Find-PEDriverInf {
    param([string]$Service)
    $repo = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
    $hit = Get-ChildItem $repo -Directory -Filter "$Service.inf_*" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) { $f = Join-Path $hit.FullName "$Service.inf"; if (Test-Path $f) { return $f } }
    $null
}

#endregion

#region ---------------------------------------------------------------- 5. Acilis (BCD / MBR)

function Get-BcdBlocks {
    param([string]$Store, [string]$Enum)
    $a = @(); if ($Store) { $a += @('/store', $Store) }   # Store bos = sistem deposu (firmware/NVRAM icin)
    $r = Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList ($a + @('/enum', $Enum, '/v'))
    if ($r.ExitCode -ne 0) { return $null }
    $blocks = @()
    foreach ($chunk in ($r.Output -split '\r?\n\s*\r?\n')) {
        $h = @{}
        foreach ($line in ($chunk -split '\r?\n')) {
            if ($line -match '^([a-z][a-z0-9]+)\s{2,}(.+?)\s*$') {
                if (-not $h.ContainsKey($Matches[1])) { $h[$Matches[1]] = $Matches[2] }
            }
        }
        if ($h.ContainsKey('identifier')) { $blocks += $h }
    }
    , $blocks
}

# Boot dosyasi var ama ici bos / kesik mi? (.efi icin PE 'MZ' basligi da kontrol edilir)
function Test-BootFileValid {
    param([string]$Path)
    try {
        $fi = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($fi.Length -lt 4096) { return $false }
        if ($fi.Extension.ToLowerInvariant() -ceq '.efi') {
            $b = New-Object byte[] 2
            $fs = [System.IO.File]::Open($fi.FullName, 'Open', 'Read', 'ReadWrite')
            try { $null = $fs.Read($b, 0, 2) } finally { $fs.Close() }
            return ($b[0] -eq 0x4D -and $b[1] -eq 0x5A)
        }
        return $true
    }
    catch { return $true }   # okunamadiysa yanlis pozitif uretme
}

# UEFI firmware (NVRAM) icinde bu ESP'yi gosteren 'Windows Boot Manager' kaydi var mi?
# $true / $false; firmware degiskenleri okunamazsa $null.
function Test-FirmwareBootEntry {
    param([string]$S)
    $blocks = Get-BcdBlocks -Enum 'firmware'
    if ($null -eq $blocks) { return $null }
    foreach ($b in $blocks) {
        # Kulturden bagimsiz karsilastirma (firmware yolu buyuk harfle donebilir; tr-TR'de I/i eslesmez)
        $isMgr = "$($b['path'])".ToLowerInvariant().EndsWith('\efi\microsoft\boot\bootmgfw.efi')
        if ($isMgr -and "$($b['device'])".ToLowerInvariant() -ceq "partition=${S}:".ToLowerInvariant()) { return $true }
    }
    $false
}

function Get-BootState {
    param($Inst)
    $S = $Inst.SysLetter
    $uefi = $Inst.BootMode -eq 'UEFI'
    $st = [ordered]@{
        Store       = if ($uefi) { "${S}:\EFI\Microsoft\Boot\BCD" } else { "${S}:\Boot\BCD" }
        Exists      = $false; Readable = $false; BootmgrOk = $false
        EntryId     = $null; EntrySafeBoot = $null; DefaultOk = $false; DefaultId = $null
        MissingFiles = @(); CorruptFiles = @(); Entry = $null; Problems = @()
    }
    $files = if ($uefi) { @("${S}:\EFI\Microsoft\Boot\bootmgfw.efi", "${S}:\EFI\Boot\bootx64.efi") } else { @("${S}:\bootmgr") }
    foreach ($f in $files) {
        if (-not (Test-Path -LiteralPath $f)) { $st.MissingFiles += $f }
        elseif (-not (Test-BootFileValid $f)) { $st.CorruptFiles += $f }
    }
    if ($st.MissingFiles) { $st.Problems += "Eksik boot dosyasi: $($st.MissingFiles -join ', ')" }
    if ($st.CorruptFiles) { $st.Problems += "Bozuk boot dosyasi (bos / gecersiz): $($st.CorruptFiles -join ', ')" }

    $st.Exists = Test-Path -LiteralPath $st.Store
    if (-not $st.Exists) { $st.Problems += 'BCD deposu yok'; return [pscustomobject]$st }

    $bm = Get-BcdBlocks -Store $st.Store -Enum '{bootmgr}'
    $loaders = Get-BcdBlocks -Store $st.Store -Enum 'osloader'
    if ($null -eq $bm -or $null -eq $loaders) { $st.Problems += 'BCD okunamiyor (bozuk)'; return [pscustomobject]$st }
    $st.Readable = $true

    $b = $bm | Select-Object -First 1
    if ($b -and "$($b['device'])" -match "^partition=${S}:$") { $st.BootmgrOk = $true }
    else { $st.Problems += "Boot Manager aygiti hatali ($($b['device']))" }
    if ($b) { $st.DefaultId = $b['default'] }

    $want = "partition=$($Inst.Drive):"
    $ext = if ($uefi) { '\.efi$' } else { '\.exe$' }
    foreach ($l in $loaders) {
        if ("$($l['osdevice'])" -ieq $want -and "$($l['device'])" -ieq $want -and "$($l['path'])" -match $ext) {
            $st.EntryId = $l['identifier']
            $st.EntrySafeBoot = $l['safeboot']
            $st.Entry = $l
            break
        }
    }
    if (-not $st.EntryId) { $st.Problems += "Bu Windows icin gecerli BCD girdisi yok" }
    if ($st.DefaultId) {
        $def = $loaders | Where-Object { $_['identifier'] -eq $st.DefaultId } | Select-Object -First 1
        if ($def -and "$($def['osdevice'])" -match '^partition=[A-Z]:$') { $st.DefaultOk = $true }
    }
    if (-not $st.DefaultOk) { $st.Problems += 'Varsayilan acilis girdisi gecersiz' }
    [pscustomobject]$st
}

function Get-BootLocale {
    param($Inst)
    $sub = if ($Inst.BootMode -eq 'UEFI') { 'EFI' } else { 'PCAT' }
    if (Test-Path "$($Inst.WinDir)\Boot\$sub\tr-TR") { return 'tr-TR' }
    'en-US'
}

function Invoke-BcdBoot {
    param($Inst, [switch]$KeepDefault)
    $a = @($Inst.WinDir, '/s', "$($Inst.SysLetter):", '/f', $Inst.BootMode, '/l', (Get-BootLocale $Inst))
    if ($KeepDefault) { $a += '/d' }
    Write-Log "bcdboot: $($Inst.WinDir) -> $($Inst.SysLetter): ($($Inst.BootMode))" FIX
    $r = Invoke-Exe -FilePath 'bcdboot.exe' -ArgumentList $a
    if ($r.ExitCode -ne 0) { Write-Log "bcdboot hatasi: $($r.Output)" WARN }
    $r.ExitCode -eq 0
}

function Get-BootsectTool {
    $c = Join-Path $Script:Root 'Tools\bootsect.exe'
    if (Test-Path $c) { return $c }
    $g = Get-Command bootsect.exe -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Test-MbrStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $S = $Inst.SysLetter
    $sp = $Inst.SysPartition

    # Aktif bolum
    if ($Inst.SysNeedsActive -or -not $sp.IsActive) {
        if (-not $Script:FixMode) { Add-Result $T 'Aktif bolum' 'PROBLEM' "Disk $($sp.DiskNumber) uzerinde aktif (boot) bolum yok." }
        else {
            Invoke-Diskpart @("select disk $($sp.DiskNumber)", "select partition $($sp.PartitionNumber)", 'active') | Out-Null
            Add-Result $T 'Aktif bolum' 'FIXED' "Bolum $($sp.PartitionNumber) aktif yapildi."
        }
    }

    $mbr = Get-RawSector "\\.\PhysicalDrive$($sp.DiskNumber)"
    $vbr = Get-RawSector "\\.\${S}:"
    $mbrBad = $false; $vbrBad = $false; $grub = $false
    if ($mbr) {
        $txt = [System.Text.Encoding]::ASCII.GetString($mbr, 0, 440)
        $sigOk = ($mbr[510] -eq 0x55 -and $mbr[511] -eq 0xAA)
        $isWin = $txt -match 'Invalid partition table|Missing operating system|Error loading operating system'
        $grub = $txt -match 'GRUB|LILO|Geom'
        $mbrBad = (-not $sigOk) -or (-not $isWin -and -not $grub)
        if ($grub) { Add-Result $T 'MBR' 'WARN' 'MBR uzerinde GRUB/LILO var (coklu acilis). Windows MBR yazilmadi.' }
        elseif (-not $mbrBad) { Add-Result $T 'MBR' 'OK' 'Windows MBR kodu mevcut.' }
    }
    else { Add-Result $T 'MBR' 'INFO' 'MBR ham olarak okunamadi; kontrol atlandi.' }
    if ($vbr) {
        $vt = [System.Text.Encoding]::ASCII.GetString($vbr, 0, 512)
        $vbrBad = $vt -notmatch 'BOOTMGR'
        if (-not $vbrBad) { Add-Result $T 'Boot sektoru (VBR)' 'OK' "${S}: BOOTMGR boot kodu mevcut." }
        elseif ($vt -match 'NTLDR') { Write-Log 'VBR eski NTLDR koduna sahip.' DEBUG }
    }

    if (-not ($mbrBad -or $vbrBad)) { return }
    $what = @(); if ($mbrBad) { $what += 'MBR' }; if ($vbrBad) { $what += 'VBR' }
    if (-not $Script:FixMode -or -not (Get-CfgValue 'FixMbr')) {
        Add-Result $T 'MBR/VBR' 'PROBLEM' ("Windows boot kodu yok/bozuk: {0}. Onerilen: bootsect /nt60 {1}: /mbr" -f ($what -join '+'), $S)
        return
    }
    $bs = Get-BootsectTool
    if ($bs) {
        $a = @('/nt60', "${S}:", '/force'); if ($mbrBad) { $a += '/mbr' }
        $r = Invoke-Exe -FilePath $bs -ArgumentList $a
        if ($r.ExitCode -eq 0) { Add-Result $T 'MBR/VBR' 'FIXED' "bootsect ile yeniden yazildi: $($what -join '+')" }
        else { Add-Result $T 'MBR/VBR' 'FAIL' "bootsect basarisiz (kod $($r.ExitCode))." }
        return
    }
    if (Get-Command bootrec.exe -ErrorAction SilentlyContinue) {
        if ($mbrBad) { Invoke-Exe -FilePath 'bootrec.exe' -ArgumentList @('/fixmbr') | Out-Null }
        $r = Invoke-Exe -FilePath 'bootrec.exe' -ArgumentList @('/fixboot')
        Add-Result $T 'MBR/VBR' $(if ($r.ExitCode -eq 0) { 'FIXED' } else { 'FAIL' }) "bootrec ile onarim denendi: $($what -join '+')"
        return
    }
    Add-Result $T 'MBR/VBR' 'FAIL' 'bootsect.exe / bootrec.exe bulunamadi (Tools klasorune bootsect.exe ekleyin).'
}

# Windows'un bulundugu GPT diskte yeni bir EFI sistem bolumu olusturur (bos alan yoksa Windows
# bolumunu 300 MB kucultur). Boylece acilis baska bir diske (or. veri HDD'si) bagimli kalmaz.
# Eski diskteki EFI bolumune DOKUNULMAZ (yedek acilis yolu olarak kalir).
function New-LocalEsp {
    param($Inst)
    $T = "$($Inst.Drive):"
    if ($Inst.PartitionStyle -ne 'GPT' -or $Inst.DiskNumber -lt 0) { return $false }
    if (@('Healthy', 'Bilinmiyor') -notcontains $Inst.DiskHealth) {
        Add-Result $T 'Boot tasima' 'FAIL' "Disk $($Inst.DiskNumber) sagliksiz ($($Inst.DiskHealth)); bolum duzeni degistirilmedi."
        return $false
    }
    $dn = $Inst.DiskNumber
    $l = Get-FreeDriveLetter
    if (-not $l) { Add-Result $T 'Boot tasima' 'FAIL' 'Bos surucu harfi kalmadi.'; return $false }
    $free = 0
    try { $free = [long](Get-Disk -Number $dn -ErrorAction Stop).LargestFreeExtent } catch { }
    $cmds = @("select disk $dn")
    $how = 'diskteki bos alan kullanildi'
    if ($free -lt 270MB) {
        try {
            $p = Get-Partition -DriveLetter $Inst.Drive -ErrorAction Stop
            $sz = Get-PartitionSupportedSize -DriveLetter $Inst.Drive -ErrorAction Stop
            if (($p.Size - $sz.SizeMin) -lt 400MB) {
                Add-Result $T 'Boot tasima' 'FAIL' "$($Inst.Drive): bolumu 300 MB kucultulemiyor (yeterli bos alan yok). Yer acip tekrar deneyin."
                return $false
            }
        }
        catch { Write-Log "Kucultme siniri okunamadi: $_" DEBUG }
        $cmds += @("select partition $($Inst.PartitionNumber)", 'shrink desired=300 minimum=300')
        $how = "$($Inst.Drive): bolumu 300 MB kucultuldu"
    }
    $cmds += @('create partition efi size=260', 'format quick fs=fat32 label="SYSTEM"', "assign letter=$l")
    Write-Log "Disk $dn uzerinde EFI sistem bolumu olusturuluyor..." FIX
    $r = Invoke-Diskpart $cmds
    Start-Sleep -Seconds 2
    $esp = $null
    try { $esp = Get-Partition -DiskNumber $dn -ErrorAction Stop | Where-Object { "$($_.GptType)" -eq $Script:EspGuid } | Select-Object -First 1 } catch { }
    if (-not $esp -or -not (Test-Path "${l}:\")) {
        $tail = (($r.Output -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | ')
        Add-Result $T 'Boot tasima' 'FAIL' "EFI bolumu olusturulamadi (diskpart kodu $($r.ExitCode)): $tail"
        return $false
    }
    $Inst.SysPartition = $esp
    $Inst.SysLetter = $l
    $Inst.BootMode = 'UEFI'
    $Inst.SysOnOtherDisk = $false
    $Script:TempLetters.Add([pscustomobject]@{ Disk = $esp.DiskNumber; Part = $esp.PartitionNumber; Letter = $l })
    Add-Result $T 'Boot tasima' 'FIXED' "Disk $dn uzerinde 260 MB EFI sistem bolumu olusturuldu ($how). Boot dosyalari ve BCD buraya yaziliyor."
    return $true
}

# EFI / System Reserved bolumu: dolu mu, dosya sistemi bozuk mu? (bcdboot bu durumda basarisiz olur)
function Test-SystemPartitionHealth {
    param($Inst)
    $T = "$($Inst.Drive):"
    $S = $Inst.SysLetter
    try {
        $freeMB = [math]::Round((New-Object System.IO.DriveInfo($S)).AvailableFreeSpace / 1MB, 1)
        if ($freeMB -lt 10) { Add-Result $T 'Sistem bolumu alani' 'WARN' "${S}: sistem bolumunde sadece $freeMB MB bos; boot dosyalari yazilamayabilir (eski .mwf_* / yabanci yukleyici dosyalarini temizleyin)." }
    } catch { }
    $ro = Invoke-Exe -FilePath 'chkdsk.exe' -ArgumentList @("${S}:")
    if ($ro.ExitCode -eq 0) { Write-Log "Sistem bolumu ${S}: dosya sistemi temiz." DEBUG; return }
    if (-not $Script:FixMode -or -not (Get-CfgValue 'RunChkdskFix')) {
        Add-Result $T 'Sistem bolumu FS' 'PROBLEM' "${S}: sistem bolumunde dosya sistemi hatasi (chkdsk kodu $($ro.ExitCode)). Onerilen: chkdsk ${S}: /f"
        return
    }
    $fx = Invoke-Exe -FilePath 'chkdsk.exe' -ArgumentList @("${S}:", '/f')
    if ($fx.ExitCode -in 0, 1, 2) { Add-Result $T 'Sistem bolumu FS' 'FIXED' "${S}: sistem bolumundeki dosya sistemi hatalari onarildi (chkdsk /f, kod $($fx.ExitCode))." }
    else { Add-Result $T 'Sistem bolumu FS' 'FAIL' "${S}: sistem bolumu onarilamadi (chkdsk /f kodu $($fx.ExitCode))." }
}

function Test-BootStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    if (-not $Inst.BootMode) { Add-Result $T 'Acilis' 'SKIP' 'Disk duzeni belirlenemedi.'; return }

    $pe = Get-PEFirmware
    if ($pe -ne 'Bilinmiyor' -and $pe -ne $Inst.BootMode) {
        Add-Result $T 'Acilis modu' 'WARN' ("Disk {0} ({1}) ama USB {2} modunda acildi. BIOS'ta {1} modunun (CSM/Legacy veya UEFI) secili oldugundan emin olun." -f $Inst.PartitionStyle, $Inst.BootMode, $pe)
    }
    if ($Inst.BootMode -eq 'BIOS' -and $Inst.PartitionStyle -eq 'GPT') {
        Add-Result $T 'Acilis modu' 'FAIL' 'GPT disk Legacy BIOS ile acilamaz; UEFI modunu kullanin.'
    }
    # EFI bolumu Windows diskinde degil (baska diskte veya hic yok): o disk bozulursa / cikarilirsa
    # Windows acilmaz. Istenirse Windows diskinde yeni EFI bolumu olusturulur.
    if ($Inst.PartitionStyle -eq 'GPT' -and (-not $Inst.SysPartition -or $Inst.SysOnOtherDisk)) {
        if ($Script:FixMode -and ($Script:ForceMoveBoot -or (Get-CfgValue 'MoveBootToWindowsDisk'))) { New-LocalEsp $Inst | Out-Null }
        elseif ($Inst.SysOnOtherDisk) {
            Add-Result $T 'Boot konumu' 'WARN' ("Boot (EFI) bolumu Windows diskinde (Disk {0}) degil, Disk {1} uzerinde: o disk arizalanir veya cikarilirsa Windows ACILMAZ. Menu 9 ile boot Windows diskine tasinabilir." -f $Inst.DiskNumber, $Inst.SysPartition.DiskNumber)
        }
    }
    if (-not $Inst.SysPartition) {
        Add-Result $T 'Sistem bolumu' 'FAIL' ("{0} icin sistem bolumu bulunamadi. Menu 9 (boot'u Windows diskine tasi) EFI bolumunu olusturur; elle: EFI bolumu (FAT32, 260 MB) + 'bcdboot {1} /s S: /f UEFI'." -f $Inst.PartitionStyle, $Inst.WinDir)
        return
    }
    if (-not (Mount-SystemPartition $Inst)) { Add-Result $T 'Sistem bolumu' 'FAIL' 'Sistem bolumune erisilemedi.'; return }
    $S = $Inst.SysLetter

    # ESP dosya sistemi
    if ($Inst.BootMode -eq 'UEFI') {
        $fs = ''
        try { $fs = "$((Get-Volume -DriveLetter $S -ErrorAction Stop).FileSystem)" } catch { }
        if ($fs -and $fs -notmatch 'FAT') {
            Add-Result $T 'EFI bolumu' 'FAIL' "EFI bolumu dosya sistemi '$fs' (FAT32 olmali). Elle: format fs=fat32 + bcdboot."
            return
        }
    }

    # Kritik Windows acilis dosyalari
    $crit = @('System32\ntoskrnl.exe', 'System32\hal.dll', 'System32\ci.dll', 'System32\drivers\disk.sys')
    $crit += if ($Inst.BootMode -eq 'UEFI') { 'System32\winload.efi' } else { 'System32\winload.exe' }
    $miss = @($crit | Where-Object {
            $cp = Join-Path $Inst.WinDir $_
            -not (Test-Path -LiteralPath $cp) -or ((Get-Item -LiteralPath $cp -Force -ErrorAction SilentlyContinue).Length -eq 0)
        })
    if ($miss) { Add-Result $T 'Cekirdek dosyalari' 'FAIL' "Eksik / bos (0 bayt): $($miss -join ', ') (SFC/DISM veya onarim kurulumu gerekir)." }

    # Sistem bolumu (ESP / System Reserved): bos alan + dosya sistemi hatasi
    if ($S -ne $Inst.Drive) { Test-SystemPartitionHealth $Inst }

    if ($Inst.BootMode -eq 'BIOS') { Test-MbrStep $Inst }

    $st = Get-BootState $Inst
    $storeKey = "$($Inst.SysPartition.DiskNumber):$($Inst.SysPartition.PartitionNumber)"
    if (-not $st.Problems) {
        Add-Result $T 'BCD / boot dosyalari' 'OK' "BCD gecerli ($($st.Store)), girdi $($st.EntryId)."
    }
    elseif (-not $Script:FixMode -or -not (Get-CfgValue 'RepairBoot')) {
        Add-Result $T 'BCD / boot dosyalari' 'PROBLEM' (($st.Problems -join '; ') + '. Onerilen: bcdboot ile yeniden olusturma.')
    }
    else {
        # Bozuk (bos / gecersiz) boot dosyalarini kenara al ki bcdboot temiz kopyasini yazsin
        foreach ($cf in $st.CorruptFiles) {
            Rename-Item -LiteralPath $cf ("{0}.mwf_{1}" -f (Split-Path $cf -Leaf), $Script:Stamp) -Force -ErrorAction SilentlyContinue
        }
        $fresh = (-not $st.Exists) -or (-not $st.Readable) -or (-not $st.BootmgrOk)
        if ($fresh -and -not $Script:RebuiltStores.ContainsKey($storeKey)) {
            if ($st.Exists) {
                foreach ($f in Get-ChildItem (Split-Path $st.Store) -Filter 'BCD*' -Force -ErrorAction SilentlyContinue) {
                    if ($f.Name -match '^BCD(\.LOG\d*)?$') {
                        Backup-Item $Inst $f.FullName 'bcd' | Out-Null
                        Rename-Item $f.FullName ("{0}.mwf_{1}" -f $f.Name, $Script:Stamp) -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            $Script:RebuiltStores[$storeKey] = $true
            # Ayni sistem bolumunu kullanan diger kurulumlari once ekle, bu kurulum varsayilan olsun
            foreach ($o in $Script:Installs) {
                if ($o -ne $Inst -and $o.SysPartition -and "$($o.SysPartition.DiskNumber):$($o.SysPartition.PartitionNumber)" -eq $storeKey) {
                    $o.SysLetter = $S; Invoke-BcdBoot $o | Out-Null
                }
            }
            $ok = Invoke-BcdBoot $Inst
        }
        else {
            $ok = Invoke-BcdBoot $Inst -KeepDefault:($st.DefaultOk)
        }
        $st2 = Get-BootState $Inst
        if ($ok -and $st2.EntryId -and -not $st2.DefaultOk) {
            Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st2.Store, '/default', $st2.EntryId) | Out-Null
            $st2 = Get-BootState $Inst
        }
        if (-not $st2.Problems) { Add-Result $T 'BCD / boot dosyalari' 'FIXED' ("Onarildi: {0}" -f ($st.Problems -join '; ')) }
        else { Add-Result $T 'BCD / boot dosyalari' 'FAIL' ("Kalan sorunlar: {0}" -f ($st2.Problems -join '; ')) }
        $st = $st2
    }

    # Girdi ayarlari
    if ($st.EntryId) {
        if ($st.EntrySafeBoot) {
            if ($Script:FixMode) {
                Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/deletevalue', $st.EntryId, 'safeboot') | Out-Null
                Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/deletevalue', $st.EntryId, 'safebootalternateshell') | Out-Null
                Add-Result $T 'Guvenli mod' 'FIXED' "Takili kalmis guvenli mod ($($st.EntrySafeBoot)) kaldirildi."
            }
            else { Add-Result $T 'Guvenli mod' 'PROBLEM' "BCD girdisi surekli guvenli moda aciliyor ($($st.EntrySafeBoot))." }
        }
        if ($Script:FixMode -and $Inst.Build -ge 9200 -and (Get-CfgValue 'SetLegacyBootMenu')) {
            Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/set', $st.EntryId, 'bootmenupolicy', 'Legacy') | Out-Null
            Add-Result $T 'F8 menusu' 'FIXED' 'F8 gelismis acilis menusu etkinlestirildi.'
        }
        if ($Script:FixMode -and (Get-CfgValue 'DisableAutoRecoveryLoop')) {
            Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/set', $st.EntryId, 'recoveryenabled', 'No') | Out-Null
            Add-Result $T 'Otomatik onarim dongusu' 'FIXED' 'recoveryenabled = No'
        }
        # msconfig "En fazla bellek / Islemci sayisi" tuzagi: acilisi engelleyen bellek/islemci sinirlari
        $limits = @('truncatememory', 'removememory', 'numproc' | Where-Object { $st.Entry -and $st.Entry.ContainsKey($_) })
        if ($limits) {
            $desc = ($limits | ForEach-Object { "$_=$($st.Entry[$_])" }) -join ', '
            if ($Script:FixMode -and (Get-CfgValue 'FixBcdMemoryLimits')) {
                foreach ($e in $limits) { Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/deletevalue', $st.EntryId, $e) | Out-Null }
                Add-Result $T 'BCD bellek/islemci siniri' 'FIXED' "Kaldirildi: $desc (msconfig kaynakli; acilmama / donma yapar)."
            }
            else { Add-Result $T 'BCD bellek/islemci siniri' 'PROBLEM' "BCD girdisinde sinir var: $desc. Onerilen: bcdedit /deletevalue." }
        }
    }

    # UEFI firmware (NVRAM) kaydi: BIOS sifirlama / guncelleme / anakart degisimi sonrasi silinir
    # ("No bootable device"). BCD saglamsa bile bcdboot kaydi yeniden olusturur.
    if ($st.EntryId -and $Inst.BootMode -eq 'UEFI' -and $pe -eq 'UEFI' -and $Script:IsWinPE) {
        $fw = Test-FirmwareBootEntry $S
        if ($fw -eq $true) { Add-Result $T 'UEFI NVRAM' 'OK' "Firmware'da 'Windows Boot Manager' kaydi mevcut." }
        elseif ($fw -eq $false) {
            if (-not $Script:FixMode -or -not (Get-CfgValue 'RepairBoot')) {
                Add-Result $T 'UEFI NVRAM' 'WARN' "Firmware'da bu diskin 'Windows Boot Manager' kaydi bulunamadi. Onerilen: bcdboot $($Inst.WinDir) /s ${S}: /f UEFI"
            }
            else {
                Invoke-BcdBoot $Inst -KeepDefault | Out-Null
                if ((Test-FirmwareBootEntry $S) -eq $true) { Add-Result $T 'UEFI NVRAM' 'FIXED' "Eksik 'Windows Boot Manager' firmware kaydi yeniden olusturuldu." }
                else { Add-Result $T 'UEFI NVRAM' 'INFO' "Firmware kaydi dogrulanamadi (bcdboot calistirildi). Acilmazsa BIOS acilis menusunden 'Windows Boot Manager' veya diski secin." }
            }
        }
        else { Write-Log 'Firmware (NVRAM) acilis kayitlari okunamadi; kontrol atlandi.' DEBUG }
    }
    if ($Script:FixMode -and $Inst.BootMode -eq 'UEFI' -and $pe -ne 'UEFI') {
        Add-Result $T 'UEFI NVRAM' 'INFO' "USB UEFI modunda acilmadigi icin firmware'a 'Windows Boot Manager' kaydi eklenemedi; yedek yol EFI\Boot\bootx64.efi kullanilir."
    }
}

#endregion

#region ---------------------------------------------------------------- Hazirda bekletme / acilis kanitlari / acilis ayarlari

function Read-FileHead {
    param([string]$Path, [int]$Count)
    $b = New-Object byte[] $Count
    $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try { $n = $fs.Read($b, 0, $Count) } finally { $fs.Close() }
    if ($n -lt $Count) { return $null }
    , $b
}

# Windows hazirda bekletme / Hizli Baslatma ile kapandiysa hiberfil.sys gecerli bir bellek imaji tasir.
# Bozuk imaj "resume" dongusune sokar; ayrica disk cevrimdisi degistirildikten sonra eski imajdan
# devam etmek dosya sistemini bozar. Bu yuzden diger tum onarimlardan ONCE calisir.
function Test-HibernateStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $hf = "$($Inst.Drive):\hiberfil.sys"
    if (-not (Test-Path -LiteralPath $hf)) { return }
    $sig = ''
    try {
        $b = Read-FileHead $hf 4
        if ($b) { $sig = [System.Text.Encoding]::ASCII.GetString($b) }
    }
    catch { Write-Log "hiberfil.sys okunamadi: $_" DEBUG; return }
    # Kulturden bagimsiz karsilastirma: tr-TR'de I/i eslesmez
    if ($sig.ToUpperInvariant() -cne 'HIBR') { Write-Log "hiberfil.sys etkin degil (imza '$($sig -replace '[^ -~]', '.')')." DEBUG; return }
    if (-not $Script:FixMode -or -not (Get-CfgValue 'ClearHibernation')) {
        Add-Result $T 'Hazirda bekletme' 'INFO' 'Windows hazirda bekletme / Hizli Baslatma durumunda kapanmis (hiberfil.sys etkin). Acilis "devam ettirme" asamasinda takiliyorsa imaj silinmeli.'
        return
    }
    try {
        Remove-Item -LiteralPath $hf -Force -ErrorAction Stop
        Add-Result $T 'Hazirda bekletme' 'FIXED' 'Etkin hazirda bekletme imaji (hiberfil.sys) silindi: Windows temiz (soguk) acilis yapacak. Kaydedilmemis acik oturum verisi kaybolur.'
    }
    catch { Add-Result $T 'Hazirda bekletme' 'WARN' "hiberfil.sys silinemedi: $_" }
}

function Get-DumpBugCheck {
    param([string]$Path)
    try {
        $b = Read-FileHead $Path 0x60
        if (-not $b) { return $null }
        $sig = [System.Text.Encoding]::ASCII.GetString($b, 0, 8)
        if ($sig -eq 'PAGEDU64') { return [BitConverter]::ToUInt32($b, 0x38) }
        if ($sig -eq 'PAGEDUMP') { return [BitConverter]::ToUInt32($b, 0x28) }
    }
    catch { }
    $null
}

function Get-BugCheckHint {
    param([uint32]$Code)
    $map = @{
        '0000007B' = 'INACCESSIBLE_BOOT_DEVICE: disk denetleyici surucusu / SATA-RAID-VMD modu / bozuk BCD'
        '000000ED' = 'UNMOUNTABLE_BOOT_VOLUME: dosya sistemi bozuk (chkdsk) veya disk arizasi'
        '00000074' = 'BAD_SYSTEM_CONFIG_INFO: SYSTEM hive veya BCD bozuk'
        '00000067' = 'CONFIG_INITIALIZATION_FAILED: kayit defteri yuklenemedi'
        '0000006B' = 'PROCESS1_INITIALIZATION_FAILED: sistem dosyasi bozuk / eksik'
        '0000005C' = 'HAL_INITIALIZATION_FAILED: donanim / BIOS ayari'
        '000000A5' = 'ACPI_BIOS_ERROR: BIOS / ACPI uyumsuzlugu'
        'C000021A' = 'WINLOGON_FATAL_ERROR: winlogon/csrss coktu (bozuk sistem dosyasi veya yarim guncelleme)'
        '000000EF' = 'CRITICAL_PROCESS_DIED: kritik sistem sureci coktu (sistem dosyasi / disk)'
        '000000F4' = 'CRITICAL_OBJECT_TERMINATION: kritik surec sonlandi (disk / sistem dosyasi)'
        '0000007A' = 'KERNEL_DATA_INPAGE_ERROR: disk okuma hatasi (disk / kablo / RAM)'
        '00000154' = 'UNEXPECTED_STORE_EXCEPTION: disk / depolama surucusu'
        '00000124' = 'WHEA_UNCORRECTABLE_ERROR: DONANIM hatasi (CPU / RAM / anakart / asiri isinma)'
        '0000001A' = 'MEMORY_MANAGEMENT: RAM arizasi veya surucu'
        '00000050' = 'PAGE_FAULT_IN_NONPAGED_AREA: surucu veya RAM'
        '0000000A' = 'IRQL_NOT_LESS_OR_EQUAL: surucu veya RAM'
        '000000D1' = 'DRIVER_IRQL_NOT_LESS_OR_EQUAL: hatali surucu'
        '0000007E' = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED: hatali surucu'
        '0000001E' = 'KMODE_EXCEPTION_NOT_HANDLED: hatali surucu'
        '0000003B' = 'SYSTEM_SERVICE_EXCEPTION: surucu / sistem dosyasi'
        '0000009F' = 'DRIVER_POWER_STATE_FAILURE: surucu guc yonetimi'
        '000000C4' = 'DRIVER_VERIFIER_DETECTED_VIOLATION: Driver Verifier acik'
        '00000133' = 'DPC_WATCHDOG_VIOLATION: depolama surucusu / firmware'
        '00000139' = 'KERNEL_SECURITY_CHECK_FAILURE: surucu veya RAM'
        '000000C2' = 'BAD_POOL_CALLER: hatali surucu'
        '00000019' = 'BAD_POOL_HEADER: surucu veya RAM'
    }
    # 0x1000007E gibi "M" onekli kodlar temel kodla ayni anlamdadir
    if ($Code -ge 0x10000000 -and $Code -lt 0x20000000) { $Code = [uint32]($Code - 0x10000000) }
    $k = '{0:X8}' -f $Code
    if ($map.ContainsKey($k)) { return $map[$k] }
    ''
}

# Salt tani: Windows'un kendi biraktigi acilis hatasi izleri (hicbir sey degistirmez)
function Test-BootEvidenceStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $win = $Inst.WinDir
    $recent = (Get-Date).AddDays(-30)

    # Otomatik Onarim (Startup Repair) gunlugu
    $srt = "$win\System32\LogFiles\Srt\SrtTrail.txt"
    if (Test-Path -LiteralPath $srt) {
        try {
            $fi = Get-Item -LiteralPath $srt -Force -ErrorAction Stop
            $lines = @(Get-Content -LiteralPath $srt -ErrorAction Stop)
            $r = Get-SrtRootCause $lines
            $when = $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            $lvl = if ($fi.LastWriteTime -ge $recent) { 'WARN' } else { 'INFO' }
            if ($r.Cause) {
                $d = "Windows Otomatik Onarim ($when) kok neden: $($r.Cause)"
                if ($r.Action) { $d += " | islem: $($r.Action)" }
                if ($r.Result) { $d += " | sonuc: $($r.Result)" }
                Add-Result $T 'Otomatik Onarim logu' $lvl $d
            }
            else { Add-Result $T 'Otomatik Onarim logu' 'INFO' "Windows Otomatik Onarim en son $when calismis; kok neden kaydi yok ($srt)." }
        }
        catch { Write-Log "SrtTrail.txt okunamadi: $_" DEBUG }
    }

    # Mavi ekran dokumleri -> STOP kodu
    $dumps = @(@(Get-ChildItem "$win\Minidump" -Filter *.dmp -Force -ErrorAction SilentlyContinue) + @(Get-Item -LiteralPath "$win\MEMORY.DMP" -Force -ErrorAction SilentlyContinue) |
            Where-Object { $_ } | Sort-Object LastWriteTime -Descending | Select-Object -First 3)
    if ($dumps) {
        $items = foreach ($f in $dumps) {
            $code = Get-DumpBugCheck $f.FullName
            if ($null -eq $code) { '{0:yyyy-MM-dd} {1}' -f $f.LastWriteTime, $f.Name }
            else {
                $hint = Get-BugCheckHint $code
                ('{0:yyyy-MM-dd} STOP 0x{1:X8}{2}' -f $f.LastWriteTime, $code, $(if ($hint) { " $hint" } else { '' }))
            }
        }
        $lvl = if ($dumps[0].LastWriteTime -ge $recent) { 'WARN' } else { 'INFO' }
        Add-Result $T 'Mavi ekran gecmisi' $lvl ("Son dokumler: " + ($items -join ' ; '))
    }
}

function Get-SrtRootCause {
    param([string[]]$Lines)
    $res = [pscustomobject]@{ Cause = ''; Action = ''; Result = '' }
    $idx = -1
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) { if ($Lines[$i] -match '^\s*Root cause found') { $idx = $i; break } }
    if ($idx -lt 0) { return $res }
    for ($j = $idx + 1; $j -lt [math]::Min($Lines.Count, $idx + 14); $j++) {
        $ln = "$($Lines[$j])".Trim()
        if (-not $ln -or $ln -match '^-+$' -or $ln -match '^Time taken') { continue }
        if ($ln -match '^Repair action:\s*(.*)$') { $res.Action = $Matches[1]; continue }
        if ($ln -match '^Result:\s*(.*)$') { $res.Result = $Matches[1]; break }
        if (-not $res.Cause) { $res.Cause = $ln }
    }
    $res
}

# Servis kaydindaki ImagePath'i cevrimdisi surucudeki dosya yoluna cevirir
function Resolve-OfflineServiceImage {
    param($Inst, [string]$ServiceKey, [string]$ServiceName)
    $img = "$((Get-ItemProperty -LiteralPath $ServiceKey -ErrorAction SilentlyContinue).ImagePath)".Trim().Trim('"')
    if (-not $img) { return "$($Inst.WinDir)\System32\drivers\$ServiceName.sys" }
    $img = $img -replace '^\\\?\?\\', ''
    if ($img -match '^[A-Za-z]:\\(.*)$') { return "$($Inst.Drive):\$($Matches[1])" }
    Join-Path $Inst.WinDir ($img -replace '^(\\SystemRoot\\|%SystemRoot%\\)', '')
}

# Acilisi engelleyen kayit defteri ayarlari: cekirdek acilis suruculeri, disk/birim sinif filtreleri,
# Driver Verifier, yarim kalmis kurulum durumu, Winlogon Shell/Userinit, oturum acma dosyalari
function Test-BootConfigStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $win = $Inst.WinDir
    $hivePath = "$win\System32\config\SYSTEM"
    if ($Script:FixMode -and -not (Test-Path (Join-Path (Get-BackupDir $Inst) 'drivers_SYSTEM'))) { Backup-Item $Inst $hivePath 'bootcfg' | Out-Null }
    $name = "BCF_$($Inst.Drive)"
    $hk = Mount-OfflineHive -HivePath $hivePath -Name $name
    if (-not $hk) { Add-Result $T 'Acilis ayarlari' 'SKIP' 'SYSTEM hive yuklenemedi.' }
    else {
        try {
            $cur = (Get-ItemProperty "$hk\Select" -ErrorAction Stop).Current
            $cs = "$hk\ControlSet{0:D3}" -f [int]$cur
            if (-not (Test-Path $cs)) { throw "Select\Current = $cur ama ControlSet$('{0:D3}' -f [int]$cur) yok (SYSTEM hive hasarli)." }

            # --- Cekirdek acilis suruculeri: hepsi Start=0 olmali ve dosyasi bulunmali
            $bad = @(); $gone = @()
            foreach ($svc in 'ACPI', 'pci', 'disk', 'partmgr', 'volmgr', 'volsnap', 'mountmgr', 'FltMgr') {
                $k = "$cs\Services\$svc"
                if (-not (Test-Path -LiteralPath $k)) { $gone += "$svc (kayit yok)"; continue }
                $sys = Resolve-OfflineServiceImage $Inst $k $svc
                if (-not (Test-Path -LiteralPath $sys) -or ((Get-Item -LiteralPath $sys -Force -ErrorAction SilentlyContinue).Length -eq 0)) { $gone += "$svc ($(Split-Path $sys -Leaf) eksik/bos)" }
                $start = (Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue).Start
                if ($null -eq $start -or [int]$start -ne 0) { $bad += [pscustomobject]@{ Svc = $svc; Key = $k; Start = $start } }
            }
            if ($gone) { Add-Result $T 'Acilis suruculeri' 'FAIL' "Cekirdek acilis surucusu eksik: $($gone -join ', '). SFC/DISM veya onarim kurulumu gerekir." }
            if ($bad) {
                $desc = ($bad | ForEach-Object { "$($_.Svc)(Start=$($_.Start))" }) -join ', '
                if ($Script:FixMode -and (Get-CfgValue 'FixBootCriticalDrivers')) {
                    foreach ($w in $bad) { Set-ItemProperty -LiteralPath $w.Key -Name Start -Value 0 -Type DWord }
                    Add-Result $T 'Acilis suruculeri' 'FIXED' "Devre disi / gec baslayan cekirdek suruculer acilis surucusu yapildi: $desc"
                }
                else { Add-Result $T 'Acilis suruculeri' 'PROBLEM' "Cekirdek surucu acilista yuklenmiyor: $desc (0x7B / acilmama yapar)." }
            }
            elseif (-not $gone) { Add-Result $T 'Acilis suruculeri' 'OK' 'Cekirdek acilis suruculeri (ACPI, pci, disk, partmgr, volmgr, volsnap, mountmgr, FltMgr) yerinde.' }

            # --- Win11 24H2/25H2/26H2 + VBS acilmama dongusu: eski PxHlpa64.sys (<= 3.1.16) kontrolu
            #     (Ekim-Aralik 2026 guncellemeleri sonrasi bazi cihazlarda VBS acikken sonsuz acilis dongusu yapar)
            foreach ($pxName in 'PxHlpa64', 'PxHlpa') {
                $pxSys = "$win\System32\drivers\$pxName.sys"
                if (-not (Test-Path -LiteralPath $pxSys)) { continue }
                $pxVer = $null; $pxVuln = $false; $pxVerStr = 'bilinmiyor'
                try {
                    $vi = (Get-Item -LiteralPath $pxSys -Force -ErrorAction Stop).VersionInfo
                    $pxVer = $vi.FileVersionRaw
                    $pxVerStr = "$pxVer"
                    if ($pxVer -le [version]'3.1.16.9999') { $pxVuln = $true }
                }
                catch { $pxVuln = $true }
                if (-not $pxVuln) { Write-Log "$pxName.sys surumu guncel ($pxVerStr)." DEBUG; continue }
                if ($Script:FixMode -and (Get-CfgValue 'FixKnownBadUpdateDrivers')) {
                    Backup-Item $Inst $pxSys 'pxhlpa' | Out-Null
                    try {
                        Rename-Item -LiteralPath $pxSys ("{0}.sys.mwf_{1}.old" -f $pxName, $Script:Stamp) -Force -ErrorAction Stop
                        $pxSvc = "$cs\Services\$pxName"
                        if (Test-Path -LiteralPath $pxSvc) { Set-ItemProperty -LiteralPath $pxSvc -Name Start -Value 4 -Type DWord -ErrorAction SilentlyContinue }
                        Add-Result $T 'Win11/VBS surucu' 'FIXED' "Sorunlu eski $pxName.sys (v$pxVerStr) devre disi birakildi (.mwf_$($Script:Stamp).old) — Win11 24H2/25H2/26H2 guncelleme acilmama dongusu onarimi."
                    }
                    catch { Add-Result $T 'Win11/VBS surucu' 'FAIL' "$pxName.sys yeniden adlandirilamadi: $_" }
                }
                else {
                    Add-Result $T 'Win11/VBS surucu' 'PROBLEM' "Eski $pxName.sys (v$pxVerStr) bulundu: Win11 24H2/25H2/26H2 guncellemeleri + VBS ile sonsuz acilis dongusu yapar (yeniden adlandirilmali)."
                }
            }

            # --- Sinif filtreleri: kaldirilmis yazilimdan (yedekleme, sifreleme, antivirus, PxHlpa64) kalan,
            #     surucusu olmayan Upper/LowerFilters girdisi disk/CDROM yigininin baslamasini engeller (0x7B)
            $classes = [ordered]@{
                '{4d36e967-e325-11ce-bfc1-08002be10318}' = 'DiskDrive'
                '{71a27cdd-812a-11d0-bec7-08002be2092f}' = 'Volume'
                '{4d36e96a-e325-11ce-bfc1-08002be10318}' = 'hdc'
                '{4d36e97b-e325-11ce-bfc1-08002be10318}' = 'SCSIAdapter'
                '{4d36e965-e325-11ce-bfc1-08002be10318}' = 'CDROM'
            }
            $filterIssue = $false
            foreach ($g in $classes.Keys) {
                $ck = "$cs\Control\Class\$g"
                if (-not (Test-Path -LiteralPath $ck)) { continue }
                foreach ($vn in 'UpperFilters', 'LowerFilters') {
                    $list = @((Get-ItemProperty -LiteralPath $ck -ErrorAction SilentlyContinue).$vn | Where-Object { $_ })
                    if (-not $list) { continue }
                    $dead = @()
                    foreach ($f in $list) {
                        $sk = "$cs\Services\$f"
                        if (-not (Test-Path -LiteralPath $sk)) { $dead += $f; continue }
                        if (-not (Test-Path -LiteralPath (Resolve-OfflineServiceImage $Inst $sk $f))) { $dead += $f; continue }
                        if ((Get-ItemProperty -LiteralPath $sk -ErrorAction SilentlyContinue).Start -eq 4) { $dead += $f }
                    }
                    if (-not $dead) { continue }
                    $filterIssue = $true
                    $where = "$($classes[$g]) $vn"
                    if ($Script:FixMode -and (Get-CfgValue 'FixClassFilters')) {
                        $keep = @($list | Where-Object { $dead -notcontains $_ })
                        if ($keep) { Set-ItemProperty -LiteralPath $ck -Name $vn -Value ([string[]]$keep) -Type MultiString }
                        else { Remove-ItemProperty -LiteralPath $ck -Name $vn -ErrorAction SilentlyContinue }
                        Add-Result $T 'Sinif filtreleri' 'FIXED' "$where listesinden surucusu olmayan / devre disi filtre kaldirildi: $($dead -join ', ')"
                    }
                    else { Add-Result $T 'Sinif filtreleri' 'PROBLEM' "$where listesinde surucusu olmayan / devre disi filtre var: $($dead -join ', ') (0x7B yapar)." }
                }
            }
            if (-not $filterIssue) { Write-Log 'Disk/birim sinif filtreleri gecerli.' DEBUG }

            # --- Driver Verifier: acik kalmissa her acilista 0xC4 / 0xC9 mavi ekran dongusu
            $mm = "$cs\Control\Session Manager\Memory Management"
            $vd = "$((Get-ItemProperty -LiteralPath $mm -ErrorAction SilentlyContinue).VerifyDrivers)".Trim()
            if ($vd) {
                if ($Script:FixMode -and (Get-CfgValue 'DisableDriverVerifier')) {
                    Remove-ItemProperty -LiteralPath $mm -Name VerifyDrivers, VerifyDriverLevel -ErrorAction SilentlyContinue
                    Add-Result $T 'Driver Verifier' 'FIXED' "Driver Verifier kapatildi (dogrulanan: $vd)."
                }
                else { Add-Result $T 'Driver Verifier' 'PROBLEM' "Driver Verifier acik ($vd): acilista mavi ekran dongusu yapabilir. Onerilen: verifier /reset" }
            }

            # --- Yarim kalmis kurulum / sysprep / surum yukseltme
            $su = Get-ItemProperty -LiteralPath "$hk\Setup" -ErrorAction SilentlyContinue
            if ($su -and ([int]$su.SystemSetupInProgress -eq 1 -or [int]$su.SetupType -ne 0)) {
                Add-Result $T 'Kurulum durumu' 'WARN' ("Windows kurulum asamasinda gorunuyor (SystemSetupInProgress={0}, SetupType={1}, CmdLine='{2}'). Yarim kalmis yukseltme / sysprep olabilir; 'Kurulum devam edemiyor' dongusu varsa onarim kurulumu gerekir." -f [int]$su.SystemSetupInProgress, [int]$su.SetupType, $su.CmdLine)
            }
            $su = $null

            # --- Kayip acilis (Start=0) cekirdek suruculeri (guncelleme sonrasi dosyasi silinmis/bozuk ucuncu parti servisler)
            $brokenBootSvcs = @()
            foreach ($sk in @(Get-ChildItem -LiteralPath "$cs\Services" -ErrorAction SilentlyContinue)) {
                try {
                    $sp = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction Stop
                    if ([int]$sp.Start -eq 0 -and [int]$sp.Type -eq 1 -and "$($sp.ImagePath)".Trim()) {
                        $imgPath = Resolve-OfflineServiceImage $Inst $sk.PSPath $sk.PSChildName
                        if (-not (Test-Path -LiteralPath $imgPath)) {
                            $brokenBootSvcs += ("{0} ({1})" -f $sk.PSChildName, (Split-Path $imgPath -Leaf))
                        }
                    }
                    $sp = $null
                } catch { }
            }
            if ($brokenBootSvcs) {
                Add-Result $T 'Kayip acilis servisi' 'WARN' ("Acilista baslayan (Start=0) ancak dosyasi eksik suruculer: {0}. Guncelleme sonrasi acilmama yapiyorsa incelenmeli." -f (($brokenBootSvcs | Select-Object -First 6) -join ', '))
            }
        }
        catch { Add-Result $T 'Acilis ayarlari' 'FAIL' "Hata: $_" }
        finally { Dismount-OfflineHive -Name $name | Out-Null }
    }

    # --- Oturum acma zinciri dosyalari (eksikse 0xC000021A / siyah ekran)
    $need = 'System32\smss.exe', 'System32\csrss.exe', 'System32\wininit.exe', 'System32\winlogon.exe', 'System32\services.exe',
            'System32\lsass.exe', 'System32\userinit.exe', 'explorer.exe'
    $lost = @($need | Where-Object {
            $np = Join-Path $win $_
            -not (Test-Path -LiteralPath $np) -or ((Get-Item -LiteralPath $np -Force -ErrorAction SilentlyContinue).Length -eq 0)
        })
    if ($lost) { Add-Result $T 'Oturum acma dosyalari' 'FAIL' "Eksik / bos: $($lost -join ', ') (0xC000021A veya siyah ekran yapar; SFC/DISM gerekir)." }

    # --- Winlogon Shell / Userinit: bos veya olmayan dosyayi gosteriyorsa giris sonrasi siyah ekran
    $swPath = "$win\System32\config\SOFTWARE"
    $sname = "BCS_$($Inst.Drive)"
    $sk = Mount-OfflineHive -HivePath $swPath -Name $sname
    if (-not $sk) { return }
    $fixes = [ordered]@{}
    $wlRel = 'Microsoft\Windows NT\CurrentVersion\Winlogon'
    try {
        $sysRoot = 'C:\Windows'
        $cv = Get-ItemProperty -LiteralPath "$sk\Microsoft\Windows NT\CurrentVersion" -ErrorAction SilentlyContinue
        if ("$($cv.SystemRoot)" -match '^[A-Za-z]:\\') { $sysRoot = "$($cv.SystemRoot)".TrimEnd('\') }
        $wl = Get-ItemProperty -LiteralPath "$sk\$wlRel" -ErrorAction SilentlyContinue
        if ($wl) {
            if (-not "$($wl.Shell)".Trim()) { $fixes['Shell'] = 'explorer.exe' }
            $first = ("$($wl.Userinit)" -split ',')[0].Trim().Trim('"')
            $uiOk = $false
            if ($first -match '^[A-Za-z]:\\(.*)$') { $uiOk = Test-Path -LiteralPath "$($Inst.Drive):\$($Matches[1])" }
            elseif ($first) { $uiOk = $true }   # goreli yol / ortam degiskeni: dokunma
            if (-not $uiOk) { $fixes['Userinit'] = "$sysRoot\system32\userinit.exe," }
        }
        else { Add-Result $T 'Winlogon' 'WARN' 'Winlogon kayit anahtari okunamadi (SOFTWARE hive hasarli olabilir).' }
        $cv = $null; $wl = $null
    }
    catch { Write-Log "Winlogon kontrolu hatasi: $_" DEBUG }
    finally { Dismount-OfflineHive -Name $sname | Out-Null }

    if ($fixes.Count -eq 0) { return }
    $desc = ($fixes.Keys | ForEach-Object { "$_ -> $($fixes[$_])" }) -join ' ; '
    if (-not $Script:FixMode -or -not (Get-CfgValue 'FixWinlogon')) {
        Add-Result $T 'Winlogon' 'PROBLEM' "Winlogon degeri bos / gecersiz (giris sonrasi siyah ekran veya aninda oturum kapanmasi). Olmasi gereken: $desc"
        return
    }
    Backup-Item $Inst $swPath 'winlogon' | Out-Null
    $sk = Mount-OfflineHive -HivePath $swPath -Name $sname
    if (-not $sk) { Add-Result $T 'Winlogon' 'FAIL' 'SOFTWARE hive yazmak icin yuklenemedi.'; return }
    try {
        foreach ($n in $fixes.Keys) { Set-ItemProperty -LiteralPath "$sk\$wlRel" -Name $n -Value $fixes[$n] -Type String -ErrorAction Stop }
        Add-Result $T 'Winlogon' 'FIXED' "Varsayilan degerler geri yuklendi: $desc"
    }
    catch { Add-Result $T 'Winlogon' 'FAIL' "Winlogon degerleri yazilamadi: $_" }
    finally { Dismount-OfflineHive -Name $sname | Out-Null }
}

#endregion

#region ---------------------------------------------------------------- Zararli yazilim taramasi (basit)

function Get-RegValues {
    param([string]$Key)
    $out = @()
    $item = Get-Item -LiteralPath $Key -ErrorAction SilentlyContinue
    if (-not $item) { return $out }
    try {
        foreach ($n in $item.GetValueNames()) {
            if ($n -eq '') { continue }
            $v = $item.GetValue($n, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $out += [pscustomobject]@{ Name = $n; Value = (@($v) -join ' ') }
        }
    }
    finally { $item.Close() }
    $out
}

function Get-CommandRisk {
    param([string]$Cmd)
    $rules = @(
        @('-e(nc|ncodedcommand)?\s+[A-Za-z0-9+/=]{20,}', 'kodlanmis PowerShell'),
        @('FromBase64String|Invoke-Expression|\bIEX\b', 'PowerShell gizleme'),
        @('DownloadString|DownloadFile|Net\.WebClient|Invoke-WebRequest|Start-BitsTransfer', 'internetten indirme'),
        @('-w(indowstyle)?\s+h(idden)?\b', 'gizli pencere'),
        @('mshta(\.exe)?["\s]+.*(http|javascript|vbscript)', 'mshta ile betik'),
        @('regsvr32.*/i:\s*http|scrobj\.dll', 'regsvr32 uzaktan betik'),
        @('rundll32(\.exe)?["\s,]+.*(javascript|http|\\AppData\\|\\Temp\\)', 'supheli rundll32'),
        @('certutil.*(-urlcache|-decode)|bitsadmin.*/transfer', 'sistem araciyla indirme'),
        @('\\(Temp|Tmp)\\[^"]*\.(exe|scr|bat|cmd|vbs|js|jse|ps1|dll)', 'Temp klasorunden calisiyor'),
        @('\\Users\\Public\\[^"]*\.(exe|scr|dll|vbs|js|bat|ps1)', 'Public klasorunden calisiyor'),
        @('\.(scr|pif|vbe|jse)\b', 'supheli dosya uzantisi'),
        @('(wscript|cscript)(\.exe)?["\s]+[^"]*\\(AppData|Temp|ProgramData|Users\\Public)\\', 'AppData/Temp icinde betik')
    )
    foreach ($r in $rules) { if ($Cmd -match $r[0]) { return [pscustomobject]@{ Level = 'HIGH'; Reason = $r[1] } } }
    if ($Cmd -match '\\AppData\\|\\ProgramData\\[^\\]+\.(exe|dll)') { return [pscustomobject]@{ Level = 'LOW'; Reason = 'AppData/ProgramData' } }
    $null
}

# Komut satirindaki dosya yollarini cevrimdisi surucuye cevirir (yalnizca var olanlar)
function Resolve-OfflinePaths {
    param($Inst, [string]$Cmd)
    $D = "$($Inst.Drive):"
    $c = $Cmd -replace '(?i)%systemroot%|%windir%', "$D\Windows" -replace '(?i)%programfiles\(x86\)%', "$D\Program Files (x86)" `
        -replace '(?i)%programfiles%', "$D\Program Files" -replace '(?i)%programdata%', "$D\ProgramData" -replace '(?i)\\SystemRoot\\', "$D\Windows\"
    $res = @()
    foreach ($m in [regex]::Matches($c, '[A-Za-z]:\\[^"<>|*?\r\n]+?\.(exe|dll|sys|scr|com|bat|cmd|vbs|vbe|js|jse|ps1|hta)\b', 'IgnoreCase')) {
        $p = $m.Value -replace '^[A-Za-z]:', $D
        if (Test-Path -LiteralPath $p -PathType Leaf) { $res += $p }
    }
    $res
}

function Get-ClamAV {
    $bases = @()
    $m = Get-MediaRoot
    if ($m) { $bases += (Join-Path $m 'MiniWinFix\ClamAV') }
    $bases += (Join-Path $Script:Root 'ClamAV')
    foreach ($b in $bases) {
        if ((Test-Path "$b\clamscan.exe") -and (Get-ChildItem "$b\database" -Include *.cvd, *.cld -Recurse -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Exe = "$b\clamscan.exe"; Db = "$b\database" }
        }
    }
    $null
}

function Test-MalwareStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $D = "$($Inst.Drive):"
    $win = $Inst.WinDir
    if (-not (Get-CfgValue 'RunMalwareScan')) { return }
    Write-Log 'Baslangic noktalari taraniyor (Run, servisler, gorevler, Winlogon, IFEO, hosts)...'
    $entries = New-Object System.Collections.Generic.List[object]

    # --- SOFTWARE hive
    $swName = "MAL_SW_$($Inst.Drive)"
    $sw = Mount-OfflineHive -HivePath "$win\System32\config\SOFTWARE" -Name $swName
    if ($sw) {
        try {
            foreach ($rel in 'Microsoft\Windows\CurrentVersion\Run', 'Microsoft\Windows\CurrentVersion\RunOnce',
                'WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
                'Microsoft\Windows\CurrentVersion\Policies\Explorer\Run') {
                foreach ($v in Get-RegValues "$sw\$rel") { $entries.Add([pscustomobject]@{ Loc = "HKLM\$rel"; Name = $v.Name; Cmd = $v.Value; Force = $null }) }
            }
            $wl = Get-ItemProperty "$sw\Microsoft\Windows NT\CurrentVersion\Winlogon" -ErrorAction SilentlyContinue
            if ($wl) {
                if ($wl.Shell -and $wl.Shell -notmatch '^\s*explorer\.exe\s*,?\s*$') {
                    $entries.Add([pscustomobject]@{ Loc = 'Winlogon'; Name = 'Shell'; Cmd = $wl.Shell; Force = 'Winlogon Shell degistirilmis' })
                }
                if ($wl.Userinit -and $wl.Userinit -notmatch '^\s*[A-Za-z]:\\Windows\\system32\\userinit\.exe\s*,?\s*$') {
                    $entries.Add([pscustomobject]@{ Loc = 'Winlogon'; Name = 'Userinit'; Cmd = $wl.Userinit; Force = 'Winlogon Userinit degistirilmis' })
                }
            }
            $wn = Get-ItemProperty "$sw\Microsoft\Windows NT\CurrentVersion\Windows" -ErrorAction SilentlyContinue
            if ($wn -and $wn.AppInit_DLLs -and $wn.LoadAppInit_DLLs -eq 1) {
                $entries.Add([pscustomobject]@{ Loc = 'AppInit_DLLs'; Name = 'AppInit_DLLs'; Cmd = $wn.AppInit_DLLs; Force = 'AppInit_DLLs etkin' })
            }
            foreach ($k in Get-ChildItem "$sw\Microsoft\Windows NT\CurrentVersion\Image File Execution Options" -ErrorAction SilentlyContinue) {
                $dbg = $k.GetValue('Debugger')
                if ($dbg) { $entries.Add([pscustomobject]@{ Loc = 'IFEO'; Name = $k.PSChildName; Cmd = "$dbg"; Force = 'IFEO Debugger (program yonlendirme)' }) }
            }
        }
        finally {
            # RegistryKey nesneleri referansta kalirsa hive bosaltilamaz ve DISM/SFC kilitlenir
            $k = $null; $wl = $null; $wn = $null
            Dismount-OfflineHive -Name $swName | Out-Null
        }
    }

    # --- SYSTEM hive: kullanici klasorlerinden calisan servisler
    $syName = "MAL_SY_$($Inst.Drive)"
    $sy = Mount-OfflineHive -HivePath "$win\System32\config\SYSTEM" -Name $syName
    if ($sy) {
        try {
            $cur = (Get-ItemProperty "$sy\Select" -ErrorAction Stop).Current
            foreach ($k in Get-ChildItem ("$sy\ControlSet{0:D3}\Services" -f [int]$cur) -ErrorAction SilentlyContinue) {
                $ip = $k.GetValue('ImagePath', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                if ($ip -and "$ip" -match '\\(AppData|Temp|Users\\Public)\\') {
                    $entries.Add([pscustomobject]@{ Loc = 'Servis'; Name = $k.PSChildName; Cmd = "$ip"; Force = 'kullanici klasorunden calisan servis' })
                }
            }
        }
        catch { Write-Log "Servis listesi okunamadi: $_" DEBUG }
        finally { $k = $null; Dismount-OfflineHive -Name $syName | Out-Null }
    }

    # --- Kullanici profilleri: HKCU Run + Baslangic klasoru
    $i = 0
    foreach ($u in Get-ChildItem "$D\Users" -Directory -Force -ErrorAction SilentlyContinue) {
        if ($u.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $nt = Join-Path $u.FullName 'NTUSER.DAT'
        if (Test-Path -LiteralPath $nt) {
            $i++
            $un = "MAL_U_$($Inst.Drive)_$i"
            $hk = Mount-OfflineHive -HivePath $nt -Name $un
            if ($hk) {
                try {
                    foreach ($rel in 'Software\Microsoft\Windows\CurrentVersion\Run', 'Software\Microsoft\Windows\CurrentVersion\RunOnce') {
                        foreach ($v in Get-RegValues "$hk\$rel") { $entries.Add([pscustomobject]@{ Loc = "$($u.Name)\Run"; Name = $v.Name; Cmd = $v.Value; Force = $null }) }
                    }
                }
                finally { Dismount-OfflineHive -Name $un | Out-Null }
            }
        }
        $sf = Join-Path $u.FullName 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup'
        foreach ($f in Get-ChildItem -LiteralPath $sf -File -Force -ErrorAction SilentlyContinue) {
            if ($f.Name -ieq 'desktop.ini') { continue }
            $force = if ($f.Extension -match '^\.(exe|scr|bat|cmd|vbs|vbe|js|jse|ps1|hta|pif)$') { 'Baslangic klasorunde calistirilabilir/betik' } else { $null }
            $entries.Add([pscustomobject]@{ Loc = "$($u.Name)\Startup"; Name = $f.Name; Cmd = $f.FullName; Force = $force })
        }
    }
    foreach ($f in Get-ChildItem -LiteralPath "$D\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp" -File -Force -ErrorAction SilentlyContinue) {
        if ($f.Name -ieq 'desktop.ini') { continue }
        $force = if ($f.Extension -match '^\.(exe|scr|bat|cmd|vbs|vbe|js|jse|ps1|hta|pif)$') { 'Baslangic klasorunde calistirilabilir/betik' } else { $null }
        $entries.Add([pscustomobject]@{ Loc = 'AllUsers\Startup'; Name = $f.Name; Cmd = $f.FullName; Force = $force })
    }

    # --- Zamanlanmis gorevler (Microsoft disi)
    foreach ($f in Get-ChildItem "$win\System32\Tasks" -Recurse -File -Force -ErrorAction SilentlyContinue) {
        if ($f.FullName -match '\\Tasks\\Microsoft\\') { continue }
        try { [xml]$x = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop } catch { continue }
        foreach ($e in @($x.Task.Actions.Exec)) {
            if (-not $e) { continue }
            $entries.Add([pscustomobject]@{ Loc = 'Gorev'; Name = $f.Name; Cmd = ("{0} {1}" -f $e.Command, $e.Arguments).Trim(); Force = $null })
        }
    }

    # --- Siniflandir ve raporla
    $high = @(); $low = 0
    $allow = @(Get-CfgValue 'AutorunAllowList')
    foreach ($e in $entries) {
        $key = "$($e.Name) $($e.Cmd)"
        if ($allow | Where-Object { $_ -and $key -match $_ }) { Write-LogFile ("AUTORUN [IZIN] {0} | {1} | {2}" -f $e.Loc, $e.Name, $e.Cmd); continue }
        $risk = if ($e.Force) { [pscustomobject]@{ Level = 'HIGH'; Reason = $e.Force } } else { Get-CommandRisk $e.Cmd }
        $lvl = if ($risk) { $risk.Level } else { '-' }
        Write-LogFile ("AUTORUN [{0,-4}] {1} | {2} | {3}" -f $lvl, $e.Loc, $e.Name, $e.Cmd)
        if ($lvl -eq 'HIGH') { $high += [pscustomobject]@{ E = $e; Reason = $risk.Reason } }
        elseif ($lvl -eq 'LOW') { $low++ }
    }
    if ($high) {
        foreach ($h in ($high | Select-Object -First 15)) {
            $cmd = $h.E.Cmd; if ($cmd.Length -gt 140) { $cmd = $cmd.Substring(0, 140) + '...' }
            Add-Result $T 'Supheli baslangic' 'WARN' ("{0} '{1}': {2}  [{3}]" -f $h.E.Loc, $h.E.Name, $cmd, $h.Reason)
        }
        if ($high.Count -gt 15) { Add-Result $T 'Supheli baslangic' 'WARN' "... toplam $($high.Count) bulgu, tamami logda." }
    }
    else { Add-Result $T 'Baslangic noktalari' 'OK' "$($entries.Count) girdi incelendi, supheli bulgu yok." }
    if ($low) { Add-Result $T 'Baslangic noktalari' 'INFO' "$low girdi AppData/ProgramData'dan calisiyor (OneDrive, Teams, Zoom gibi programlarda normaldir). Liste logda." }

    # --- hosts dosyasi
    $hostsLines = @(Get-Content "$win\System32\drivers\etc\hosts" -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*[^#\s]' -and $_ -notmatch '^\s*(127\.0\.0\.1|::1)\s+localhost\s*$' })
    if ($hostsLines) {
        $bad = @($hostsLines | Where-Object { $_ -match 'microsoft|windowsupdate|defender|kaspersky|eset|avast|avg|bitdefender|norton|mcafee|google|bank' })
        if ($bad) { Add-Result $T 'hosts dosyasi' 'WARN' ("Guvenlik/guncelleme sitelerini yonlendiren satirlar: {0}" -f (($bad | Select-Object -First 3) -join ' ; ')) }
        else { Add-Result $T 'hosts dosyasi' 'INFO' "$($hostsLines.Count) ozel satir var (reklam engelleme olabilir)." }
    }

    # --- ClamAV (USB'de varsa)
    if (-not (Get-CfgValue 'RunClamAV')) { return }
    $clam = Get-ClamAV
    if (-not $clam) {
        Add-Result $T 'Virus taramasi (ClamAV)' 'SKIP' "ClamAV USB'de yok; sadece baslangic noktasi analizi yapildi. Kurulum: README > Virus taramasi."
        return
    }
    $paths = @()
    if ((Get-CfgValue 'ClamScope') -eq 'Full') { $paths = @("$D\") }
    else {
        $paths += "$win\Temp", "$D\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp"
        foreach ($u in Get-ChildItem "$D\Users" -Directory -Force -ErrorAction SilentlyContinue) {
            if ($u.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            foreach ($rel in 'AppData\Local\Temp', 'AppData\Roaming', 'Downloads', 'Desktop') { $paths += (Join-Path $u.FullName $rel) }
        }
    }
    $paths = @($paths | Where-Object { Test-Path -LiteralPath $_ })
    $files = @($entries | ForEach-Object { Resolve-OfflinePaths $Inst $_.Cmd } | Select-Object -Unique)
    $listFile = Join-Path $env:TEMP "mwf_clam_$($Inst.Drive).txt"
    Set-Content -Path $listFile -Value $files -Encoding UTF8

    $cargs = @('--recursive', '--infected', "--database=$($clam.Db)", '--max-filesize=100M', '--max-scansize=400M')
    if ($files) { $cargs += "--file-list=$listFile" }
    if ($Script:FixMode -and (Get-CfgValue 'ClamQuarantine')) {
        $q = "$D\MiniWinFix_Quarantine"
        New-Item -ItemType Directory -Path $q -Force | Out-Null
        $cargs += "--move=$q"
    }
    $cargs += $paths
    $scope = if ((Get-CfgValue 'ClamScope') -eq 'Full') { 'tum disk' } else { 'hizli: Temp, AppData\Roaming, Indirilenler, Masaustu, baslangic dosyalari' }
    Write-Log "ClamAV taramasi ($scope). Imza veritabani yuklenirken 1-2 dk bekleyin..."
    $r = Invoke-Exe -FilePath $clam.Exe -ArgumentList $cargs -Live
    Remove-Item $listFile -Force -ErrorAction SilentlyContinue
    $found = @(($r.Output -split '\r?\n') | Where-Object { $_ -match ': (.+) FOUND\s*$' })
    if ($found) {
        foreach ($f in ($found | Select-Object -First 20)) { Add-Result $T 'Virus (ClamAV)' 'WARN' $f.Trim() }
        if ($found.Count -gt 20) { Add-Result $T 'Virus (ClamAV)' 'WARN' "... toplam $($found.Count) bulgu, tamami logda." }
        $act = if ($Script:FixMode -and (Get-CfgValue 'ClamQuarantine')) { "$D\MiniWinFix_Quarantine klasorune tasindi." } else { 'Dosyalar SILINMEDI, sadece raporlandi.' }
        Add-Result $T 'Virus (ClamAV)' 'INFO' $act
    }
    elseif ($r.ExitCode -eq 0) { Add-Result $T 'Virus (ClamAV)' 'OK' "Bulgu yok ($scope)." }
    else { Add-Result $T 'Virus (ClamAV)' 'WARN' "ClamAV tamamlanamadi (kod $($r.ExitCode)). Bellek yetersizligi veya eksik VC++ DLL olabilir; logu inceleyin." }
}

#endregion

#region ---------------------------------------------------------------- 6. Bos alan

function Test-SpaceStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    $di = New-Object System.IO.DriveInfo($Inst.Drive)
    $freeGB = [math]::Round($di.AvailableFreeSpace / 1GB, 2)
    $limit = [double](Get-CfgValue 'LowSpaceThresholdGB')
    if ($freeGB -ge $limit) { Add-Result $T 'Bos alan' 'OK' "$freeGB GB bos."; return }
    if (-not $Script:FixMode -or -not (Get-CfgValue 'CleanupWhenLowSpace')) {
        Add-Result $T 'Bos alan' 'PROBLEM' "Sadece $freeGB GB bos; acilis ve guncellemeler basarisiz olabilir."
        return
    }
    foreach ($rel in 'Windows\Temp', 'Windows\SoftwareDistribution\Download') {
        $p = Join-Path "$($Inst.Drive):\" $rel
        if (Test-Path $p) { Get-ChildItem $p -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $after = [math]::Round((New-Object System.IO.DriveInfo($Inst.Drive)).AvailableFreeSpace / 1GB, 2)
    $st = if ($after -ge $limit) { 'FIXED' } else { 'WARN' }
    Add-Result $T 'Bos alan' $st "Gecici dosyalar temizlendi: $freeGB GB -> $after GB bos."
}

#endregion

#region ---------------------------------------------------------------- 7. DISM / SFC

function Find-DismSource {
    param($Inst)
    if (-not (Get-Command Get-WindowsImage -ErrorAction SilentlyContinue)) { return $null }
    $files = @()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $d.IsReady) { continue }
        foreach ($rel in 'sources\install.wim', 'sources\install.esd', 'MiniWinFix\Sources\*.wim', 'MiniWinFix\Sources\*.esd') {
            $files += @(Get-ChildItem (Join-Path $d.Name $rel) -ErrorAction SilentlyContinue)
        }
    }
    $best = $null; $bestScore = -1
    foreach ($f in $files) {
        try { $imgs = @(Get-WindowsImage -ImagePath $f.FullName -ErrorAction Stop) } catch { continue }
        foreach ($i in $imgs) {
            try { $d = Get-WindowsImage -ImagePath $f.FullName -Index $i.ImageIndex -ErrorAction Stop } catch { continue }
            $b = ([version]$d.Version).Build
            $diff = [math]::Abs($b - $Inst.Build)
            if ($diff -gt 150) { continue }
            $archOk = ($Inst.Arch -eq 'x64' -and $d.Architecture -eq 9) -or ($Inst.Arch -eq 'x86' -and $d.Architecture -eq 0) -or ($Inst.Arch -eq 'ARM64' -and $d.Architecture -eq 12)
            if (-not $archOk) { continue }
            $score = 10
            if ($diff -eq 0) { $score += 5 }
            if ($Inst.EditionId -and $d.EditionId -eq $Inst.EditionId) { $score += 3 }
            if ($score -gt $bestScore) {
                $bestScore = $score
                $kind = if ($f.Extension -ieq '.esd') { 'ESD' } else { 'WIM' }
                $best = "{0}:{1}:{2}" -f $kind, $f.FullName, $i.ImageIndex
            }
        }
    }
    $best
}

function Test-DismStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    if (-not (Get-CfgValue 'RunDism')) { return }
    if ($Inst.Build -lt 9200) { Add-Result $T 'DISM bilesen deposu' 'SKIP' 'Windows 7 icin cevrimdisi DISM onarimi yok (SFC kullanilir).'; return }
    if (-not $Inst.HeavyAllowed) { Add-Result $T 'DISM bilesen deposu' 'SKIP' 'Disk sagliksiz; atlandi.'; return }
    Clear-LoadedHives
    $scratch = "$($Inst.Drive):\MiniWinFix_Scratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    $base = @("/Image:$($Inst.Drive):\", "/ScratchDir:$scratch", '/Cleanup-Image')
    try {
        Write-Log 'DISM ScanHealth calisiyor (5-20 dk)...'
        $scan = Invoke-Exe -FilePath 'dism.exe' -ArgumentList ($base + '/ScanHealth') -Live
        if ($scan.Output -match 'No component store corruption detected') { Add-Result $T 'DISM bilesen deposu' 'OK' 'Bozulma yok.'; return }
        if ($scan.Output -match 'cannot be repaired') { Add-Result $T 'DISM bilesen deposu' 'FAIL' 'Bilesen deposu onarilamaz durumda; onarim kurulumu (in-place upgrade) onerilir.'; return }
        if ($scan.ExitCode -ne 0 -and $scan.Output -notmatch 'repairable') { Add-Result $T 'DISM bilesen deposu' 'WARN' "ScanHealth tamamlanamadi (kod $($scan.ExitCode))."; return }
        if (-not $Script:FixMode) { Add-Result $T 'DISM bilesen deposu' 'PROBLEM' 'Bilesen deposu onarilabilir durumda bozuk.'; return }
        $src = Find-DismSource $Inst
        if (-not $src) {
            Add-Result $T 'DISM bilesen deposu' 'PROBLEM' 'Bozulma var ama eslesen install.wim/esd kaynagi bulunamadi. USB\MiniWinFix\Sources\ altina ayni surumun install.wim/esd dosyasini koyun.'
            return
        }
        Write-Log "DISM RestoreHealth (kaynak: $src)..." FIX
        $fx = Invoke-Exe -FilePath 'dism.exe' -ArgumentList ($base + @('/RestoreHealth', "/Source:$src", '/LimitAccess')) -Live
        if ($fx.ExitCode -eq 0) { Add-Result $T 'DISM bilesen deposu' 'FIXED' "RestoreHealth basarili ($src)." }
        else { Add-Result $T 'DISM bilesen deposu' 'FAIL' "RestoreHealth basarisiz (kod $($fx.ExitCode))." }
    }
    finally { Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

function Test-SfcStep {
    param($Inst)
    $T = "$($Inst.Drive):"
    if (-not (Get-CfgValue 'RunSfc')) { return }
    if (-not $Inst.HeavyAllowed) { Add-Result $T 'SFC' 'SKIP' 'Disk sagliksiz; atlandi.'; return }
    $peArch = if ([Environment]::Is64BitOperatingSystem) { 'x64' } else { 'x86' }
    if ($Inst.Arch -ne $peArch) { Add-Result $T 'SFC' 'SKIP' "Cevrimdisi SFC ayni mimari gerektirir (PE: $peArch, hedef: $($Inst.Arch))."; return }
    Clear-LoadedHives
    $verb = if ($Script:FixMode) { '/scannow' } else { '/verifyonly' }
    Write-Log "SFC $verb calisiyor (10-30 dk, ilerleme gosterilmez)..."
    $r = Invoke-Exe -FilePath 'sfc.exe' -ArgumentList @($verb, "/offbootdir=$($Inst.Drive):\", "/offwindir=$($Inst.WinDir)") -Unicode
    $o = $r.Output
    if ($o -match 'did not find any integrity violations') { Add-Result $T 'SFC' 'OK' 'Butunluk ihlali yok.' }
    elseif ($o -match 'successfully repaired') { Add-Result $T 'SFC' 'FIXED' 'Bozuk sistem dosyalari onarildi.' }
    elseif ($o -match 'found integrity violations|found corrupt files' -and -not $Script:FixMode) { Add-Result $T 'SFC' 'PROBLEM' 'Bozuk sistem dosyalari var.' }
    elseif ($o -match 'unable to fix') { Add-Result $T 'SFC' 'FAIL' 'Bazi dosyalar onarilamadi (once DISM kaynakli onarim, sonra tekrar SFC).' }
    elseif ($o -match 'repair pending') { Add-Result $T 'SFC' 'WARN' 'Bekleyen sistem onarimi var; once guncelleme onarimini calistirin.' }
    else { Add-Result $T 'SFC' 'WARN' ("SFC sonucu yorumlanamadi (kod {0}): {1}" -f $r.ExitCode, (($o -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -Last 2) -join ' ')) }
}

#endregion

#region ---------------------------------------------------------------- Oturum / rapor

function Show-Summary {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor White
    Write-Host ' OZET' -ForegroundColor White
    Write-Host ('=' * 78) -ForegroundColor White
    foreach ($r in $Script:Results) {
        $c = switch ($r.Status) { 'OK' { 'Green' } 'FIXED' { 'Cyan' } 'FAIL' { 'Red' } 'PROBLEM' { 'Yellow' } 'WARN' { 'Yellow' } default { 'Gray' } }
        Write-Host ("[{0,-7}] {1,-4} {2,-24} {3}" -f $r.Status, $r.Target, $r.Check, $r.Detail) -ForegroundColor $c
    }
    $fail = @($Script:Results | Where-Object Status -eq 'FAIL').Count
    $prob = @($Script:Results | Where-Object Status -eq 'PROBLEM').Count
    $fix  = @($Script:Results | Where-Object Status -eq 'FIXED').Count
    Write-Host ''
    if ($fail) { Write-Host " $fail sorun otomatik onarilamadi. Ayrintilar: $($Script:LogFile)" -ForegroundColor Red }
    if ($prob) { Write-Host " $prob sorun tespit edildi (tani modu / onarim kapali)." -ForegroundColor Yellow }
    if ($fix)  { Write-Host " $fix onarim yapildi. USB'yi cikarip bilgisayari yeniden baslatin." -ForegroundColor Cyan }
    if (-not ($fail -or $prob -or $fix)) { Write-Host ' Sorun bulunamadi.' -ForegroundColor Green }
}

function Save-Report {
    $lines = @('', '==== OZET ====')
    foreach ($r in $Script:Results) { $lines += ("[{0,-7}] {1,-4} {2,-24} {3}" -f $r.Status, $r.Target, $r.Check, $r.Detail) }
    Write-LogFile ($lines -join "`r`n")
    $dests = @()
    $m = Get-MediaRoot
    if ($m) { $dests += (Join-Path $m 'MiniWinFix\Logs') }
    if (Get-CfgValue 'WriteLogToTarget') { foreach ($i in $Script:Installs) { $dests += "$($i.Drive):\MiniWinFix_Logs" } }
    foreach ($d in $dests) {
        try {
            New-Item -ItemType Directory -Path $d -Force -ErrorAction Stop | Out-Null
            Copy-Item $Script:LogFile (Join-Path $d (Split-Path $Script:LogFile -Leaf)) -Force -ErrorAction Stop
            Write-Log "Rapor kaydedildi: $d" DEBUG
        } catch { }
    }
}

function Get-StepsForMode {
    param([string]$M)
    switch ($M) {
        'Boot'      { @('Hibernate', 'Evidence', 'Drivers', 'BootConfig', 'Boot') }
        'Update'    { @('Hibernate', 'Updates') }
        'Disk'      { @('Hibernate', 'FileSystem', 'Space') }
        'Integrity' { @('Hibernate', 'Dism', 'Sfc') }
        'Malware'   { @('Malware') }
        default     { @('Hibernate', 'FileSystem', 'Registry', 'Evidence', 'Updates', 'RemoveUpdates', 'Drivers', 'BootConfig', 'Boot', 'Space', 'Malware', 'Dism', 'Sfc') }
    }
}

function Invoke-Session {
    param([string]$SessionMode, [switch]$Interactive)
    $Script:Results.Clear()
    $Script:RebuiltStores = @{}
    $Script:FixMode = $SessionMode -ne 'Diagnose'
    $Script:UpdateCacheMode = if ($SessionMode -eq 'Update') { 'Always' } else { $null }
    $steps = Get-StepsForMode $SessionMode

    Write-Log "Oturum: $SessionMode (onarim: $($Script:FixMode)) | PE firmware: $(Get-PEFirmware) | WinPE: $($Script:IsWinPE)" STEP
    Initialize-Disks
    Unlock-BitLockerVolumes
    Write-Log 'Windows kurulumlari araniyor...'
    $Script:Installs = @(Find-WindowsInstallations)

    if (-not $Script:Installs) {
        $diskCount = 0
        try { $diskCount = @(Get-Disk -ErrorAction Stop).Count } catch { }
        if ($diskCount -eq 0) {
            Add-Result '-' 'Kesif' 'FAIL' "Hic disk gorunmuyor. Depolama surucusu eksik olabilir (Intel RST/VMD, RAID, bazi NVMe). Surucuyu USB'de MiniWinFix\Drivers altina koyup yeniden baslatin veya: drvload <surucu.inf>"
        }
        else {
            Add-Result '-' 'Kesif' 'FAIL' "$diskCount disk var ama Windows kurulumu bulunamadi (BitLocker kilitli, RAW/bozuk bolum veya dinamik disk olabilir). 'diskpart > list vol' ile kontrol edin."
        }
        Show-Summary; Save-Report
        return
    }

    $selected = $Script:Installs
    Write-Host ''
    for ($i = 0; $i -lt $Script:Installs.Count; $i++) {
        $x = $Script:Installs[$i]
        Write-Host ("  {0}) {1}  [Disk {2}, {3}/{4}, saglik: {5}]" -f ($i + 1), $x.Label, $x.DiskNumber, $x.PartitionStyle, $x.BootMode, $x.DiskHealth) -ForegroundColor White
    }
    if ($Interactive -and $Script:Installs.Count -gt 1) {
        $c = Read-Choice -Prompt '  Hangi kurulum islensin? (numara / T=tumu)' -TimeoutSec 15 -Default 'T'
        if ($c -match '^\d$' -and [int]$c -ge 1 -and [int]$c -le $Script:Installs.Count) { $selected = @($Script:Installs[[int]$c - 1]) }
    }

    try {
        foreach ($inst in $selected) {
            Write-Log "$($inst.Label)" STEP
            foreach ($s in $steps) {
                try {
                    switch ($s) {
                        'Hibernate'  { Test-HibernateStep $inst }
                        'Evidence'   { Test-BootEvidenceStep $inst }
                        'BootConfig' { Test-BootConfigStep $inst }
                        'FileSystem' { Test-FileSystemStep $inst }
                        'Registry'   { Test-RegistryStep $inst }
                        'Updates'    { Test-UpdateStep $inst }
                        'RemoveUpdates' { Test-RemoveUpdatesStep $inst }
                        'Malware'    { Test-MalwareStep $inst }
                        'Drivers'    { Test-DriverStep $inst }
                        'Boot'       { Test-BootStep $inst }
                        'Space'      { Test-SpaceStep $inst }
                        'Dism'       { Test-DismStep $inst }
                        'Sfc'        { Test-SfcStep $inst }
                    }
                }
                catch { Add-Result "$($inst.Drive):" $s 'FAIL' "Beklenmeyen hata: $_" }
            }
        }
    }
    finally { Dismount-TempLetters }

    Show-Summary
    Save-Report
}

# Menu 9 / -Mode MoveBoot: acilisi yalnizca Windows'un bulundugu diske bagimli hale getirir.
# GPT/UEFI: EFI bolumu baska diskteyse (veya yoksa) Windows diskinde yenisi olusturulur + bcdboot.
# MBR/BIOS: Windows diskinde aktif bolum + boot dosyalari + MBR/VBR (normal acilis onarimi bunu yapar).
function Invoke-MoveBoot {
    param([switch]$NoConfirm)
    $Script:Results.Clear()
    $Script:RebuiltStores = @{}
    $Script:FixMode = $true
    $Script:UpdateCacheMode = $null
    Write-Log "Boot'u Windows diskine tasima" STEP
    Initialize-Disks
    Unlock-BitLockerVolumes
    $Script:Installs = @(Find-WindowsInstallations)
    if (-not $Script:Installs) { Add-Result '-' 'Kesif' 'FAIL' 'Windows kurulumu bulunamadi.'; Show-Summary; Save-Report; return }
    $inst = $Script:Installs[-1]
    if ($Script:Installs.Count -gt 1 -and -not $NoConfirm) {
        for ($i = 0; $i -lt $Script:Installs.Count; $i++) { Write-Host ("  {0}) {1}  [Disk {2}]" -f ($i + 1), $Script:Installs[$i].Label, $Script:Installs[$i].DiskNumber) }
        $c = Read-Choice -Prompt '  Hangi kurulum?' -Default "$($Script:Installs.Count)"
        if ($c -match '^\d$' -and [int]$c -ge 1 -and [int]$c -le $Script:Installs.Count) { $inst = $Script:Installs[[int]$c - 1] }
    }
    $T = "$($inst.Drive):"
    Write-Log $inst.Label
    try {
        $needEsp = $inst.PartitionStyle -eq 'GPT' -and (-not $inst.SysPartition -or $inst.SysOnOtherDisk)
        if ($needEsp) {
            $where = if ($inst.SysPartition) { "Disk $($inst.SysPartition.DiskNumber)" } else { 'hicbir diskte yok' }
            Write-Host ''
            Write-Host "  Windows: Disk $($inst.DiskNumber) ($T)   Boot (EFI) bolumu: $where" -ForegroundColor Yellow
            Write-Host "  Yapilacak: Disk $($inst.DiskNumber) uzerinde 260 MB EFI bolumu olusturulur (bos alan yoksa $T 300 MB kucultulur)," -ForegroundColor Yellow
            Write-Host '  boot dosyalari + BCD buraya yazilir. Diger diskteki eski EFI bolumune dokunulmaz.' -ForegroundColor Yellow
            if (-not $NoConfirm) {
                $c = Read-Choice -Prompt '  Devam edilsin mi? (E/H)' -Default 'H'
                if ($c -ne 'E') { Write-Log 'Iptal edildi.'; return }
            }
        }
        elseif ($inst.PartitionStyle -eq 'GPT') {
            Add-Result $T 'Boot konumu' 'OK' "Boot (EFI) bolumu zaten Windows diskinde (Disk $($inst.DiskNumber)). Yine de dogrulaniyor."
        }
        else {
            Add-Result $T 'Boot konumu' 'INFO' "MBR/BIOS disk: Disk $($inst.DiskNumber) uzerinde aktif bolum, boot dosyalari ve MBR/VBR dogrulanip eksikse yazilacak."
        }
        $Script:ForceMoveBoot = $true
        Test-BootStep $inst
        if ($needEsp -or $inst.PartitionStyle -ne 'GPT') {
            Add-Result $T 'Boot konumu' 'INFO' "Tamamlandiysa BIOS/UEFI acilis sirasinda Disk $($inst.DiskNumber) (Windows Boot Manager) ilk sirada olmali. Diger diski cikarip acilisi bir kez test edin."
        }
    }
    catch { Add-Result $T 'Boot tasima' 'FAIL' "Beklenmeyen hata: $_" }
    finally { $Script:ForceMoveBoot = $false; Dismount-TempLetters }
    Show-Summary
    Save-Report
}

#region ---------------------------------------------------------------- Sistem Geri Yukleme & Win11 Kurtarma

# Cevrimdisi Windows Update'i N gun (varsayilan 35) duraklatir (sorunlu guncelleme tekrar yuklenmesin)
function Set-OfflinePauseWindowsUpdate {
    param($Inst, [int]$Days = 35)
    $T = "$($Inst.Drive):"
    $swPath = "$($Inst.WinDir)\System32\config\SOFTWARE"
    if (-not (Test-Path -LiteralPath $swPath)) { Add-Result $T 'Update duraklatma' 'FAIL' 'SOFTWARE hive bulunamadi.'; return $false }
    Backup-Item $Inst $swPath 'wupause' | Out-Null
    $hn = "WUP_$($Inst.Drive)"
    $hk = Mount-OfflineHive -HivePath $swPath -Name $hn
    if (-not $hk) { Add-Result $T 'Update duraklatma' 'FAIL' 'SOFTWARE hive yuklenemedi.'; return $false }
    try {
        $uxKey = "$hk\Microsoft\WindowsUpdate\UX\Settings"
        if (-not (Test-Path -LiteralPath $uxKey)) { New-Item -Path $uxKey -Force | Out-Null }
        $nowUtc = (Get-Date).ToUniversalTime()
        $endUtc = $nowUtc.AddDays($Days)
        $sStr = $nowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $eStr = $endUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
        Set-ItemProperty -LiteralPath $uxKey -Name PauseFeatureUpdatesStartTime -Value $sStr -Type String
        Set-ItemProperty -LiteralPath $uxKey -Name PauseFeatureUpdatesEndTime   -Value $eStr -Type String
        Set-ItemProperty -LiteralPath $uxKey -Name PauseQualityUpdatesStartTime -Value $sStr -Type String
        Set-ItemProperty -LiteralPath $uxKey -Name PauseQualityUpdatesEndTime   -Value $eStr -Type String
        Set-ItemProperty -LiteralPath $uxKey -Name PauseUpdatesStartTime        -Value $sStr -Type String
        Set-ItemProperty -LiteralPath $uxKey -Name PauseUpdatesExpiryTime       -Value $eStr -Type String
        Set-ItemProperty -LiteralPath $uxKey -Name FlightSettingsMaxPauseDays   -Value $Days -Type DWord
        Add-Result $T 'Update duraklatma' 'FIXED' "Windows Update $Days gun duraklatildi (bitis: $($endUtc.ToString('yyyy-MM-dd')))."
        return $true
    }
    catch {
        Add-Result $T 'Update duraklatma' 'FAIL' "Duraklatma yazilamadi: $_"
        return $false
    }
    finally { Dismount-OfflineHive -Name $hn | Out-Null }
}

# Cevrimdisi VBS / Bellek Butunlugu (HVCI) kapatma (Win11 24H2/25H2/26H2 + eski OEM surucu catismasi)
function Disable-OfflineVbsHvci {
    param($Inst)
    $T = "$($Inst.Drive):"
    $sysPath = "$($Inst.WinDir)\System32\config\SYSTEM"
    if (-not (Test-Path -LiteralPath $sysPath)) { Add-Result $T 'VBS / HVCI' 'FAIL' 'SYSTEM hive bulunamadi.'; return $false }
    Backup-Item $Inst $sysPath 'vbs' | Out-Null
    $hn = "VBS_$($Inst.Drive)"
    $hk = Mount-OfflineHive -HivePath $sysPath -Name $hn
    if (-not $hk) { Add-Result $T 'VBS / HVCI' 'FAIL' 'SYSTEM hive yuklenemedi.'; return $false }
    try {
        $cur = (Get-ItemProperty "$hk\Select" -ErrorAction Stop).Current
        $cs = "$hk\ControlSet{0:D3}" -f [int]$cur
        $dg = "$cs\Control\DeviceGuard"
        $hvci = "$dg\Scenarios\HypervisorEnforcedCodeIntegrity"
        if (-not (Test-Path -LiteralPath $dg)) { New-Item -Path $dg -Force | Out-Null }
        if (-not (Test-Path -LiteralPath $hvci)) { New-Item -Path $hvci -Force | Out-Null }
        Set-ItemProperty -LiteralPath $dg -Name EnableVirtualizationBasedSecurity -Value 0 -Type DWord
        Set-ItemProperty -LiteralPath $hvci -Name Enabled -Value 0 -Type DWord
        Add-Result $T 'VBS / HVCI' 'FIXED' 'VBS ve Bellek Butunlugu (HVCI) cevrimdisi kapatildi (guncelleme + eski surucu catismasini asmak icin).'
        return $true
    }
    catch {
        Add-Result $T 'VBS / HVCI' 'FAIL' "VBS/HVCI kapatilamadi: $_"
        return $false
    }
    finally { Dismount-OfflineHive -Name $hn | Out-Null }
}

# Bir sonraki acilista Guvenli Modu (minimal veya network) etkinlestirir
function Set-OfflineSafeMode {
    param($Inst, [string]$SafeType = 'minimal')
    $T = "$($Inst.Drive):"
    if (-not $Inst.SysPartition -or -not (Mount-SystemPartition $Inst)) {
        Add-Result $T 'Guvenli Mod' 'FAIL' 'Sistem (EFI/Boot) bolumu baglanamadi.'
        return $false
    }
    $st = Get-BootState $Inst
    if (-not $st.Readable -or -not $st.EntryId) {
        Add-Result $T 'Guvenli Mod' 'FAIL' 'BCD girdisi bulunamadi; once Menu 3 ile acilis onarimi yapin.'
        return $false
    }
    $r = Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/set', $st.EntryId, 'safeboot', $SafeType)
    if ($r.ExitCode -eq 0) {
        Add-Result $T 'Guvenli Mod' 'FIXED' "Bir sonraki acilista Guvenli Mod ($SafeType) etkinlestirildi. Isiniz bitince Windows'ta msconfig veya MiniWinFix Menu 3 ile kapatabilirsiniz."
        return $true
    }
    Add-Result $T 'Guvenli Mod' 'FAIL' "bcdedit safeboot basarisiz (kod $($r.ExitCode))."
    return $false
}

# Hedef BCD icinde WinRE (Kurtarma Ortami) GUID'ini bulur
function Get-TargetWinReGuid {
    param($Inst, $BootState)
    if (-not $BootState -or -not $BootState.Readable) { return $null }
    if ($BootState.Entry -and $BootState.Entry['recoverysequence']) {
        $g = "$($BootState.Entry['recoverysequence'])".Trim()
        if ($g -match '^\{[0-9a-fA-F-]+\}$') { return $g }
    }
    $all = Get-BcdBlocks -Store $BootState.Store -Enum 'all'
    if ($all) {
        foreach ($b in $all) {
            $dev = "$($b['device'])"
            $desc = "$($b['description'])"
            if ($dev -match 'winre\.wim' -or $desc -match 'Windows Recovery Environment') {
                if ($b['identifier'] -match '^\{[0-9a-fA-F-]+\}$') { return $b['identifier'] }
            }
        }
    }
    return $null
}

# Sonraki acilista tek seferlik olarak hedef bilgisayarin kendi WinRE ekranini acar
function Invoke-BootToTargetWinRE {
    param($Inst)
    $T = "$($Inst.Drive):"
    if (-not $Inst.SysPartition -or -not (Mount-SystemPartition $Inst)) {
        Add-Result $T 'Hedef WinRE' 'FAIL' 'Sistem (EFI/Boot) bolumu baglanamadi.'
        return $false
    }
    $st = Get-BootState $Inst
    if (-not $st.Readable -or -not $st.EntryId) {
        Add-Result $T 'Hedef WinRE' 'FAIL' 'Gecerli BCD girdisi bulunamadi; once Menu 3 ile BCD onarin.'
        return $false
    }
    $reGuid = Get-TargetWinReGuid -Inst $Inst -BootState $st
    if (-not $reGuid) {
        Add-Result $T 'Hedef WinRE' 'FAIL' 'BCD icinde WinRE (recoverysequence / winre.wim) kaydi bulunamadi. Bilgisayarin kurtarma bolumu devre disi veya silinmis olabilir.'
        return $false
    }
    Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/set', $st.EntryId, 'recoveryenabled', 'Yes') | Out-Null
    $r = Invoke-Exe -FilePath 'bcdedit.exe' -ArgumentList @('/store', $st.Store, '/bootsequence', $reGuid)
    if ($r.ExitCode -eq 0) {
        Add-Result $T 'Hedef WinRE' 'FIXED' "Sonraki acilis tek seferlik hedef WinRE ($reGuid) olarak ayarlandi. USB'yi cikarip yeniden baslatin -> Sorun Gider > Gelismis Secenekler > Sistem Geri Yukleme veya Guncellemeleri Kaldir."
        return $true
    }
    Add-Result $T 'Hedef WinRE' 'FAIL' "bcdedit /bootsequence basarisiz (kod $($r.ExitCode))."
    return $false
}

# Hedef kurulumun Sistem Geri Yukleme, WinRE ve yedek durumunu toplar
function Get-SystemRestoreStatus {
    param($Inst)
    $info = [ordered]@{
        HasPeRstrui     = Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\rstrui.exe')
        HasPeRecEnv     = Test-Path -LiteralPath 'X:\sources\recovery\recenv.exe'
        ProtectionState = 'Bilinmiyor'
        ShadowDataCount = 0
        RegBackFiles    = @()
        MwfBackups      = @()
        TargetWinReGuid = $null
        RecoveryEnabled = ''
    }

    # Sistem Korumasi kayit defteri durumu
    $sw = "$($Inst.WinDir)\System32\config\SOFTWARE"
    if (Test-Path -LiteralPath $sw) {
        $hn = "SRS_$($Inst.Drive)"
        $hk = Mount-OfflineHive -HivePath $sw -Name $hn
        if ($hk) {
            try {
                $sr = Get-ItemProperty -LiteralPath "$hk\Microsoft\Windows NT\CurrentVersion\SystemRestore" -ErrorAction SilentlyContinue
                $spp = Get-ItemProperty -LiteralPath "$hk\Microsoft\Windows NT\CurrentVersion\SPP\Clients" -ErrorAction SilentlyContinue
                if ($sr -and [int]$sr.DisableSR -eq 1) { $info.ProtectionState = 'Kapali (DisableSR=1)' }
                elseif ($spp -and $spp.'{09F7EDC5-294E-4180-AF6A-FB0F6A5D70B8}') { $info.ProtectionState = 'Etkin (SPP istemcisi kayitli)' }
                elseif ($sr -and [int]$sr.RPSessionInterval -gt 0) { $info.ProtectionState = 'Etkin (RPSessionInterval > 0)' }
                else { $info.ProtectionState = 'Kapali veya yapilandirilmamis olabilir' }
                $sr = $null; $spp = $null
            } catch { }
            finally { Dismount-OfflineHive -Name $hn | Out-Null }
        }
    }

    # System Volume Information icinde golge kopya / geri yukleme verisi var mi?
    $svi = "$($Inst.Drive):\System Volume Information"
    if (Test-Path -LiteralPath $svi) {
        try {
            $hits = @(Get-ChildItem -LiteralPath $svi -Force -ErrorAction SilentlyContinue | Where-Object {
                $_.Name -match '3808876b-c176-4e48-b7ae-04046e6cc752|SPP|Restore'
            })
            $info.ShadowDataCount = $hits.Count
        } catch { }
    }

    # RegBack yedekleri
    $rbDir = "$($Inst.WinDir)\System32\config\RegBack"
    if (Test-Path -LiteralPath $rbDir) {
        $info.RegBackFiles = @(Get-ChildItem -LiteralPath $rbDir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 })
    }

    # MiniWinFix_Backup klasorleri
    $bkRoot = "$($Inst.Drive):\MiniWinFix_Backup"
    if (Test-Path -LiteralPath $bkRoot) {
        $info.MwfBackups = @(Get-ChildItem -LiteralPath $bkRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 8)
    }

    # Hedef BCD icinde WinRE durumu
    if ($Inst.SysPartition -and (Mount-SystemPartition $Inst)) {
        $st = Get-BootState $Inst
        if ($st.Readable) {
            $info.TargetWinReGuid = Get-TargetWinReGuid -Inst $Inst -BootState $st
            if ($st.Entry -and $st.Entry['recoveryenabled']) { $info.RecoveryEnabled = "$($st.Entry['recoveryenabled'])" }
        }
    }

    [pscustomobject]$info
}

# RegBack veya MiniWinFix_Backup altindan kayit defteri hive yedegini geri yukler
function Invoke-RestoreRegistryBackup {
    param($Inst)
    $T = "$($Inst.Drive):"
    $cfgDir = "$($Inst.WinDir)\System32\config"
    $options = @()

    $rbDir = Join-Path $cfgDir 'RegBack'
    $rbFiles = @(Get-ChildItem -LiteralPath $rbDir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 -and @('SYSTEM', 'SOFTWARE', 'SAM', 'SECURITY', 'DEFAULT') -contains $_.Name.ToUpperInvariant() })
    if ($rbFiles) {
        $latest = ($rbFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
        $options += [pscustomobject]@{
            Kind  = 'RegBack'
            Label = ("Windows RegBack ({0:yyyy-MM-dd HH:mm}) - {1}" -f $latest, (($rbFiles.Name) -join ', '))
            Dir   = $rbDir
            Files = $rbFiles
        }
    }

    $bkRoot = "$($Inst.Drive):\MiniWinFix_Backup"
    if (Test-Path -LiteralPath $bkRoot) {
        foreach ($d in @(Get-ChildItem -LiteralPath $bkRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 10)) {
            $hFiles = @(Get-ChildItem -LiteralPath $d.FullName -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 -and $_.Name -match '_(SYSTEM|SOFTWARE|SAM|SECURITY|DEFAULT)$' })
            if ($hFiles) {
                $options += [pscustomobject]@{
                    Kind  = 'MiniWinFix'
                    Label = ("MiniWinFix_Backup\{0} - {1}" -f $d.Name, (($hFiles.Name) -join ', '))
                    Dir   = $d.FullName
                    Files = $hFiles
                }
            }
        }
    }

    if (-not $options) {
        Add-Result $T 'Kayit defteri geri yukleme' 'INFO' 'Geri yuklenebilir RegBack veya MiniWinFix_Backup hive yedegi bulunamadi.'
        return
    }

    Write-Host ''
    Write-Host '  Mevcut kayit defteri yedekleri:' -ForegroundColor White
    for ($i = 0; $i -lt $options.Count; $i++) {
        Write-Host ("  {0}) {1}" -f ($i + 1), $options[$i].Label)
    }
    $ans = Read-Host '  Geri yuklenecek yedek numarasi (bos = iptal)'
    if ($ans -notmatch '^\d+$' -or [int]$ans -lt 1 -or [int]$ans -gt $options.Count) { Write-Log 'Iptal edildi.'; return }
    $pick = $options[[int]$ans - 1]
    $conf = Read-Choice -Prompt "  Secilen yedek mevcut hive dosyalari uzerine yazilacak (once yeni yedek alinir). Devam? (E/H)" -Default 'H'
    if ($conf -ne 'E') { Write-Log 'Iptal edildi.'; return }

    Clear-LoadedHives
    $done = @()
    foreach ($f in $pick.Files) {
        $targetHive = if ($pick.Kind -eq 'RegBack') { $f.Name.ToUpperInvariant() }
                      elseif ($f.Name -match '_(SYSTEM|SOFTWARE|SAM|SECURITY|DEFAULT)$') { $Matches[1].ToUpperInvariant() }
                      else { continue }
        $dst = Join-Path $cfgDir $targetHive
        Backup-Item $Inst $dst 'pre_restore' | Out-Null
        foreach ($lg in @(Get-ChildItem -LiteralPath $cfgDir -Filter "$targetHive.LOG*" -Force -ErrorAction SilentlyContinue)) {
            Backup-Item $Inst $lg.FullName 'pre_restore' | Out-Null
            Rename-Item -LiteralPath $lg.FullName ("{0}.mwf_{1}" -f $lg.Name, $Script:Stamp) -Force -ErrorAction SilentlyContinue
        }
        try {
            Copy-Item -LiteralPath $f.FullName -Destination $dst -Force -ErrorAction Stop
            $chk = "RST_$($Inst.Drive)_$targetHive"
            if (Mount-OfflineHive -HivePath $dst -Name $chk) {
                Dismount-OfflineHive -Name $chk | Out-Null
                $done += $targetHive
            }
            else { Add-Result $T "Registry $targetHive" 'FAIL' "Geri yuklenen $targetHive yuklenemedi." }
        }
        catch { Add-Result $T "Registry $targetHive" 'FAIL' "Kopyalama hatasi: $_" }
    }
    if ($done) { Add-Result $T 'Kayit defteri geri yukleme' 'FIXED' ("Geri yuklendi ($($pick.Kind)): " + ($done -join ', ')) }
}

# Win11 24H2/25H2/26H2 guncelleme sonrasi acilmama hizli duzeltmesi
function Invoke-Win11UpdateQuickFix {
    param($Inst)
    $T = "$($Inst.Drive):"
    Write-Log 'Win11 guncelleme acilmama hizli duzeltmesi basliyor...' STEP
    Test-HibernateStep $Inst
    Test-BootConfigStep $Inst
    if (Test-CbsPending $Inst) { Invoke-RevertPending $Inst | Out-Null }
    $cVbs = Read-Choice -Prompt '  VBS / Bellek Butunlugu (HVCI) de gecici olarak kapatilsin mi? (eski OEM surucu catismasi icin onerilir) (E/H)' -Default 'E'
    if ($cVbs -eq 'E') { Disable-OfflineVbsHvci $Inst | Out-Null }
    $cUpd = Read-Choice -Prompt '  Windows Update 35 gun duraklatilsin mi? (E/H)' -Default 'E'
    if ($cUpd -eq 'E') { Set-OfflinePauseWindowsUpdate -Inst $Inst -Days 35 | Out-Null }
}

# Menu 0 / S / -Mode SystemRestore: Sistem Geri Yukleme, WinRE ve Win11 acilmama kurtarma araclari
function Invoke-SystemRestore {
    $Script:Results.Clear()
    $Script:RebuiltStores = @{}
    $Script:FixMode = $true
    Write-Log 'Sistem Geri Yukleme ve Win11 Guncelleme Kurtarma' STEP
    Initialize-Disks
    Unlock-BitLockerVolumes
    $Script:Installs = @(Find-WindowsInstallations)
    if (-not $Script:Installs) { Add-Result '-' 'Kesif' 'FAIL' 'Windows kurulumu bulunamadi.'; Show-Summary; Save-Report; return }
    $inst = $Script:Installs[-1]
    if ($Script:Installs.Count -gt 1) {
        for ($i = 0; $i -lt $Script:Installs.Count; $i++) { Write-Host ("  {0}) {1}" -f ($i + 1), $Script:Installs[$i].Label) }
        $c = Read-Choice -Prompt '  Hangi kurulum?' -Default "$($Script:Installs.Count)"
        if ($c -match '^\d$' -and [int]$c -ge 1 -and [int]$c -le $Script:Installs.Count) { $inst = $Script:Installs[[int]$c - 1] }
    }
    Write-Log $inst.Label
    try {
        $st = Get-SystemRestoreStatus $inst
        Write-Host ''
        Write-Host "  Hedef kurulum          : $($inst.Label)" -ForegroundColor Cyan
        Write-Host ("  ISO ici rstrui.exe     : " + $(if ($st.HasPeRstrui) { 'MEVCUT (WinRE tabanli ISO - dogrudan calisir)' } else { 'YOK (standart WinPE ISO - hedef WinRE kullanilabilir)' })) -ForegroundColor $(if ($st.HasPeRstrui) { 'Green' } else { 'Yellow' })
        Write-Host "  Sistem Korumasi (hedef): $($st.ProtectionState)" -ForegroundColor Gray
        Write-Host "  Golge kopya / SVI izi  : $($st.ShadowDataCount) oge" -ForegroundColor Gray
        Write-Host ("  Hedef PC WinRE kaydi   : " + $(if ($st.TargetWinReGuid) { "MEVCUT ($($st.TargetWinReGuid), recoveryenabled=$($st.RecoveryEnabled))" } else { 'BULUNAMADI' })) -ForegroundColor $(if ($st.TargetWinReGuid) { 'Green' } else { 'Yellow' })
        Write-Host ("  RegBack / MWF yedekleri: RegBack=$($st.RegBackFiles.Count) dosya, MiniWinFix_Backup=$($st.MwfBackups.Count) klasor") -ForegroundColor Gray
        Write-Host ''
        Write-Host '  1) Sistem Geri Yukleme baslat (rstrui.exe - cevrimdisi)'
        Write-Host '  2) Hedef PC''nin kendi WinRE ekranina yonlendir (Sistem Geri Yukleme / Son Guncellemeyi Kaldir)'
        if ($st.HasPeRecEnv) { Write-Host '  W) Bu ISO icindeki Windows Kurtarma Arayuzunu ac (recenv.exe)' }
        Write-Host '  3) Windows''u bir sonraki acilista Guvenli Modda baslat (Safe Mode)'
        Write-Host '  4) Win11 Guncelleme Acilmama Hizli Duzeltmesi (PxHlpa64 + VBS/HVCI + Pending + Update duraklat)'
        Write-Host '  5) Windows Update''i 35 gun duraklat (sorunlu guncelleme tekrar yuklenmesin)'
        Write-Host '  6) Kayit defteri yedeginden geri yukle (RegBack veya MiniWinFix_Backup)'
        Write-Host '  0) Ana menuye don'
        Write-Host ''

        $ch = Read-Choice -Prompt '  Seciminiz:' -Default '0'
        switch ($ch) {
            '1' {
                Test-HibernateStep $inst
                Clear-LoadedHives
                if ($st.HasPeRstrui) {
                    Write-Log 'Cevrimdisi Sistem Geri Yukleme (rstrui.exe) baslatiliyor...' FIX
                    try { & net.exe start swprv 2>&1 | Out-Null } catch { }
                    try { & net.exe start vss 2>&1 | Out-Null } catch { }
                    $rstrui = Join-Path $env:SystemRoot 'System32\rstrui.exe'
                    $p = Start-Process -FilePath $rstrui -ArgumentList "/offline:$($inst.WinDir)=active" -PassThru -Wait
                    if ($p.ExitCode -eq 0) { Add-Result "$($inst.Drive):" 'Sistem Geri Yukleme' 'FIXED' 'rstrui.exe tamamlandi. USB''yi cikarip bilgisayari yeniden baslatin.' }
                    else { Add-Result "$($inst.Drive):" 'Sistem Geri Yukleme' 'INFO' "rstrui.exe kapandi (cikis kodu $($p.ExitCode)). Geri yukleme noktasi yoksa Secenek 2 veya 4'u deneyin." }
                }
                else {
                    Add-Result "$($inst.Drive):" 'Sistem Geri Yukleme' 'WARN' 'Bu ISO standart WinPE tabanli oldugu icin X:\Windows\System32\rstrui.exe yok. WinRE tabanli ISO icin: Build-MiniWinFix.ps1 -UseWinRE'
                    if ($st.TargetWinReGuid) {
                        $go = Read-Choice -Prompt "  Bunun yerine sonraki acilista hedef PC'nin kendi WinRE Sistem Geri Yukleme ekranina yonlendirilsin mi? (E/H)" -Default 'E'
                        if ($go -eq 'E') { Invoke-BootToTargetWinRE $inst | Out-Null }
                    }
                }
            }
            '2' { Invoke-BootToTargetWinRE $inst | Out-Null }
            'W' {
                if ($st.HasPeRecEnv) {
                    Test-HibernateStep $inst
                    Clear-LoadedHives
                    Write-Log 'WinRE kurtarma arayuzu (recenv.exe) baslatiliyor...' FIX
                    Start-Process -FilePath 'X:\sources\recovery\recenv.exe' -Wait
                    Add-Result "$($inst.Drive):" 'WinRE arayuzu' 'INFO' 'recenv.exe oturumu sonlandi.'
                }
            }
            '3' {
                $sm = Read-Choice -Prompt '  Guvenli Mod turu: M=Minimal (onerilen) / N=Ag destekli (Network)' -Default 'M'
                $stype = if ($sm -eq 'N') { 'network' } else { 'minimal' }
                Set-OfflineSafeMode -Inst $inst -SafeType $stype | Out-Null
            }
            '4' { Invoke-Win11UpdateQuickFix $inst }
            '5' { Set-OfflinePauseWindowsUpdate -Inst $inst -Days 35 | Out-Null }
            '6' { Invoke-RestoreRegistryBackup $inst }
            default { Write-Log 'Iptal edildi.'; return }
        }
    }
    catch { Add-Result "$($inst.Drive):" 'Sistem Geri Yukleme' 'FAIL' "Beklenmeyen hata: $_" }
    finally { Dismount-TempLetters }
    Show-Summary
    Save-Report
}

#endregion

function Show-Banner {
    try { Clear-Host } catch { }
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-Host "  MiniWinFix $($Script:Version)  -  Windows 7/8/10/11 Acilis ve Guncelleme Onarimi" -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    $peTag = if (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\rstrui.exe')) { 'WinRE (rstrui hazir)' } else { 'WinPE' }
    Write-Host "  Firmware: $(Get-PEFirmware)   Ortam: $peTag   Log: $($Script:LogFile)" -ForegroundColor DarkGray
    Write-Host ''
}

function Show-Menu {
    $first = $true
    while ($true) {
        Show-Banner
        Write-Host '  1) Otomatik tara ve onar (onerilen)'
        Write-Host '  2) Sadece tani (hicbir degisiklik yapmaz)'
        Write-Host '  3) Acilis onarimi (BCD / boot dosyalari / MBR / UEFI kaydi / acilis suruculeri)'
        Write-Host '  4) Windows Update / takili guncelleme onarimi'
        Write-Host '  5) Disk denetimi (CHKDSK) + bos alan'
        Write-Host '  6) Sistem dosyasi onarimi (DISM + SFC)'
        Write-Host '  7) Son guncellemeleri kaldir (guncelleme sonrasi acilmiyorsa)'
        Write-Host '  8) Hizli virus taramasi (baslangic noktalari + ClamAV)'
        Write-Host "  9) Boot'u Windows diskine tasi (baska disk / HDD olmadan acilmiyorsa)"
        Write-Host '  0) Sistem Geri Yukleme / WinRE / Win11 kurtarma (veya S)' -ForegroundColor Cyan
        Write-Host '  C) Komut istemi (cmd)    L) Son logu goster'
        Write-Host '  R) Yeniden baslat     K) Kapat'
        Write-Host ''
        $def = if ((Get-CfgValue 'DefaultMode') -eq 'Diagnose') { '2' } else { '1' }
        $timeout = if ($first) { [int](Get-CfgValue 'AutoStartSeconds') } else { 0 }
        $first = $false
        $c = Read-Choice -Prompt '  Seciminiz:' -TimeoutSec $timeout -Default $def
        $auto = $false
        $ran = $true
        switch ($c) {
            '1' { Invoke-Session -SessionMode 'Auto' -Interactive; $auto = ($timeout -gt 0) }
            '2' { Invoke-Session -SessionMode 'Diagnose' -Interactive }
            '3' { Invoke-Session -SessionMode 'Boot' -Interactive }
            '4' { Invoke-Session -SessionMode 'Update' -Interactive }
            '5' { Invoke-Session -SessionMode 'Disk' -Interactive }
            '6' { Invoke-Session -SessionMode 'Integrity' -Interactive }
            '7' { Invoke-UninstallUpdates }
            '8' { Invoke-Session -SessionMode 'Malware' -Interactive }
            '9' { Invoke-MoveBoot }
            '0' { Invoke-SystemRestore }
            'S' { Invoke-SystemRestore }
            'C' { Start-Process cmd.exe -Wait; $ran = $false }
            'L' { Start-Process notepad.exe -ArgumentList $Script:LogFile; $ran = $false }
            'R' { if ($Script:IsWinPE) { & wpeutil.exe reboot } else { Restart-Computer -Confirm }; return }
            'K' { if ($Script:IsWinPE) { & wpeutil.exe shutdown } else { Stop-Computer -Confirm }; return }
            default { $ran = $false }
        }
        if (-not $ran) { continue }
        if ($auto -and (Get-CfgValue 'RebootWhenDone') -and $Script:IsWinPE -and -not ($Script:Results | Where-Object Status -eq 'FAIL')) {
            $c2 = Read-Choice -Prompt '  Yeniden baslatiliyor. Iptal icin bir tusa basin.' -TimeoutSec 15 -Default 'GO'
            if ($c2 -eq 'GO') { & wpeutil.exe reboot; return }
        }
        Write-Host ''
        Read-Choice -Prompt '  Menuye donmek icin bir tusa basin...' | Out-Null
    }
}

#endregion

# ---------------------------------------------------------------- Giris noktasi
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Bu arac yonetici olarak calistirilmalidir.' -ForegroundColor Red; exit 1 }

Import-MwfConfig
Write-LogFile "MiniWinFix $($Script:Version) - $(Get-Date) - WinPE=$($Script:IsWinPE) - Mode=$Mode"
Import-MediaDrivers

if ($Mode -eq 'Menu') { Show-Menu }
elseif ($Mode -eq 'RemoveUpdates') { Invoke-UninstallUpdates }
elseif ($Mode -eq 'SystemRestore') { Invoke-SystemRestore }
elseif ($Mode -eq 'MoveBoot') {
    Invoke-MoveBoot -NoConfirm
    if (@($Script:Results | Where-Object Status -eq 'FAIL').Count) { exit 2 }
    exit 0
}
else {
    Invoke-Session -SessionMode $Mode
    if (@($Script:Results | Where-Object Status -eq 'FAIL').Count) { exit 2 }
    exit 0
}
