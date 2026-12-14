# MiniWinFix yapilandirmasi
# USB uzerindeki <USB>:\MiniWinFix\config.psd1 dosyasi varsa, imajin icindekine gore onceliklidir.
# Yani bu dosyayi USB'de duzenleyerek imaji yeniden derlemeden davranisi degistirebilirsiniz.
@{
    # Menude secim yapilmazsa kac saniye sonra varsayilan mod baslasin (0 = bekle)
    AutoStartSeconds        = 20
    # Varsayilan mod: 'Auto' (tara + onar) veya 'Diagnose' (sadece tani)
    DefaultMode             = 'Auto'

    # --- Disk / dosya sistemi
    RunChkdskFix            = $true     # Hata bulunursa chkdsk /f /x
    SkipHeavyOnUnhealthyDisk = $true    # SMART sagliksiz ise chkdsk /f, DISM, SFC atlanir (veri kaybini onler)

    # --- Kayit defteri
    RestoreRegBack          = $true     # Bozuk hive'i RegBack yedeginden geri yukle (once yedek alinir)

    # --- Guncellemeler
    RevertPendingUpdates        = $true     # pending.xml / CBS bekleyen islem varsa DISM /RevertPendingActions
    ResetUpdateCache            = 'WhenPending'  # 'Always' | 'WhenPending' | 'Never' (SoftwareDistribution + catroot2)
    DisableSandboxFor0x800f0905 = $true     # Win11 RollupFix kaldirmada 0x800f0905 gelirse Windows Sandbox'i cevrimdisi kapatip tekrar dene
    FixKnownBadUpdateDrivers    = $true     # Win11 24H2/25H2/26H2 + VBS acilmama dongusu (eski PxHlpa64.sys <= 3.1.16)

    # --- Suruculer / SYSTEM hive
    FixStorageDrivers       = $true     # storahci/iaStorV/stornvme... Start=0 (0x7B INACCESSIBLE_BOOT_DEVICE)
    FixBootExecute          = $true     # BootExecute'a 'autocheck autochk *' ekle
    DisableAutoRebootOnBsod = $true     # Mavi ekranda yeniden baslatma kapali -> STOP kodu gorunur

    FixBootCriticalDrivers  = $true     # ACPI/pci/disk/partmgr/volmgr/volsnap/mountmgr/FltMgr Start=0 degilse duzelt
    FixClassFilters         = $true     # Disk/Volume/hdc/SCSI Upper/LowerFilters: surucusu olmayan filtreyi listeden cikar (0x7B)
    DisableDriverVerifier   = $true     # Acik kalmis Driver Verifier'i kapat (0xC4 mavi ekran dongusu)
    FixWinlogon             = $true     # Winlogon Shell/Userinit bos veya olmayan dosyayi gosteriyorsa varsayilana dondur

    # --- Acilis
    ClearHibernation        = $true     # Etkin hiberfil.sys'i sil (Hizli Baslatma / resume dongusu; cevrimdisi onarim oncesi sart)
    FixBcdMemoryLimits      = $true     # BCD truncatememory / removememory / numproc degerlerini kaldir (msconfig tuzagi)
    RepairBoot              = $true     # BCD / boot dosyalari (bcdboot) + eksik UEFI firmware (NVRAM) kaydi
    # Boot (EFI) bolumu Windows diskinde degilse (or. SSD'de Windows, HDD'de EFI) otomatik modda da
    # Windows diskinde EFI bolumu olustur (gerekirse C:'yi 300 MB kucultur). $false: sadece uyarir, menu 9 ile elle yapilir.
    MoveBootToWindowsDisk   = $false
    FixMbr                  = $true     # BIOS/MBR: MBR + VBR boot kodu (bootsect /nt60), aktif bolum
    SetLegacyBootMenu       = $false    # Win8+: F8 gelismis acilis menusunu ac
    DisableAutoRecoveryLoop = $false    # "Otomatik Onarim" dongusunu kapat (recoveryenabled No)

    # --- Alan
    CleanupWhenLowSpace     = $true     # Bos alan esigin altindaysa Windows\Temp + SoftwareDistribution\Download temizle
    LowSpaceThresholdGB     = 2

    # --- Butunluk
    RunDism                 = $true     # Win8+: ScanHealth, bozulma varsa install.wim/esd kaynagi ile RestoreHealth
    RunSfc                  = $true     # sfc /scannow /offwindir (cevrimdisi)

    # --- Guncelleme kaldirma
    # 0 = otomatik modda kaldirma YAPMA (menu 7 ile elle secilir).
    # N > 0 = otomatik modda, en son kurulan guncellemeden geriye N gun icinde kurulanlari kaldir.
    UninstallUpdatesDays    = 0

    # --- Zararli yazilim (basit tarama; hicbir dosya silinmez)
    RunMalwareScan          = $true     # Run/RunOnce, servisler, gorevler, Winlogon, IFEO, Startup, hosts analizi
    RunClamAV               = $true     # USB'de \MiniWinFix\ClamAV varsa imza taramasi
    ClamScope               = 'Quick'   # 'Quick' (Temp, AppData\Roaming, Indirilenler, Masaustu, baslangic dosyalari) | 'Full'
    ClamQuarantine          = $false    # $true: bulunanlari <WinSurucu>:\MiniWinFix_Quarantine'a TASI (silmez)
    # Supheli sayilmayacak baslangic girdileri (regex; "<ad> <komut>" ile eslesir)
    AutorunAllowList        = @(
        '^USER_ESRV_SVC_QUEENCREEK\b'       # Intel System Usage Report (Intel DSA ile gelir)
        '\\Intel\\SUR\\QUEENCREEK\\'
    )

    # --- Diger
    WriteLogToTarget        = $true     # Logu <WinSurucu>:\MiniWinFix_Logs altina da yaz
    RebootWhenDone          = $false    # Otomatik modda sorunsuz bittiyse yeniden baslat
}
