# MiniWinFix

Windows 7 / 8 / 8.1 / 10 / 11 bilgisayarlardaki **açılış (boot)**, **güncelleme takılması** ve **BCD/MBR (bootrec)** sorunlarını otomatik tespit edip onaran, USB'den veya ISO'dan açılan bir WinPE onarım medyası.

USB'den açılınca bir menü gelir. 20 saniye içinde bir şey seçilmezse **otomatik tara + onar** başlar. Teknisyenin yapması gereken tek şey bilgisayarı USB'den açmak.

## Ne kontrol eder, ne onarır?

| # | Kontrol | Otomatik onarım |
|---|---------|-----------------|
| 0 | Çevrimdışı diskler, harfsiz Windows bölümü (WinPE'de) | SAN politikası yüzünden çevrimdışı kalan disk açılır, harfsiz veri bölümüne geçici harf atanır. İmza çakışması olan diske dokunulmaz |
| 0b | Etkin hazırda bekletme / Hızlı Başlatma imajı (`hiberfil.sys`) — "devam ettirme" döngüsü | Silinir, Windows soğuk açılış yapar. Çevrimdışı onarımdan sonra eski imajdan devam edilip diskin bozulmasını da önler |
| 1 | Disk SMART sağlığı | Sağlıksızsa uyarır; ağır işlemleri (chkdsk /f, DISM, SFC) **atlar**, önce veriyi yedekleyin |
| 2 | NTFS dirty bit + `chkdsk` (salt okunur) | Hata varsa `chkdsk /f /x` |
| 3 | Kayıt defteri hive'ları (SYSTEM, SOFTWARE, SAM, SECURITY, DEFAULT) | Bozuksa `RegBack` yedeğinden geri yükler |
| 4 | Takılı güncelleme (`WinSxS\pending.xml` + DISM'de "Pending" durumundaki paketler) — "Güncellemeler yapılandırılıyor / geri alınıyor" döngüsü. Son kurulan 3 güncelleme raporda listelenir | `DISM /RevertPendingActions`, `SoftwareDistribution` + `catroot2` sıfırlama |
| 4b | Son güncellemeleri kaldırma (menü 7) | Liste gösterilir (`[LCU]`, `[.NET]`, `[Kalici]` etiketleriyle), seçilenlerde **önce RollupFix (LCU)** kaldırılır. Hedef Windows'un güncel `dism.exe` kopyası -> WinPE `dism.exe` -> `RevertPendingActions` -> `0x800f0905` için Windows Sandbox (`Containers-DisposableClientVM`) çevrimdışı kapatma -> `Remove-WindowsPackage` şeklinde çok kademeli yedek mekanizması çalışır. Sonrasında isteğe bağlı Windows Update 35 gün duraklatılır. Otomatik modda kapalı (`UninstallUpdatesDays`) |
| 4c | Win11 24H2/25H2/26H2 güncelleme açılmama koruması (`PxHlpa64.sys` + VBS/HVCI, kayıp `Start=0` servisler) | Eski `PxHlpa64.sys` (≤ 3.1.16) tespit edilip yedeklenerek devre dışı bırakılır (`CDROM` sınıf filtresi dahil temizlenir). Eksik `.sys` dosyası olan `Start=0` çekirdek sürücüleri raporlanır |
| 4d | **Sistem Geri Yükleme / WinRE / Win11 Kurtarma (menü 0 veya S)** | WinRE tabanlı ISO'da doğrudan çevrimdışı `rstrui.exe /offline:<WinDir>=active` (ve `recenv.exe`) başlatır. Standart WinPE ISO'da tek seferlik **hedef PC'nin kendi WinRE ekranına** (`bcdedit /bootsequence`) yönlendirir. Ayrıca tek tuşla **Güvenli Mod**, **VBS/HVCI kapatma**, **Windows Update 35 gün duraklatma** ve **RegBack / MiniWinFix_Backup** kayıt defteri geri yükleme sunar |
| 5 | Disk denetleyici sürücüsü — **0x7B INACCESSIBLE_BOOT_DEVICE**. Diski süren denetleyici tespit edilir, Windows'un bu cihaz için kayıtlı sürücüsü (`Enum`) bulunur | O sürücü açılış sürücüsü yapılır (`Start=0`, `StartOverride` silinir). Windows'ta hiç yoksa (Win10/11) WinPE'deki sürücü DISM ile eklenir |
| 3b | Açılış hatası kanıtları: Windows Otomatik Onarım günlüğü (`SrtTrail.txt` kök neden) ve son mavi ekran dökümlerinin **STOP kodu** + olası neden | Sadece rapor |
| 5b | Çekirdek açılış sürücüleri (ACPI, pci, disk, partmgr, volmgr, volsnap, mountmgr, FltMgr) | `Start=0` değilse düzeltilir; dosya eksikse raporlanır |
| 5c | Disk / Volume / hdc / SCSI sınıf filtreleri (`UpperFilters` / `LowerFilters`) — kaldırılmış yedekleme, şifreleme, antivirüs yazılımından kalan filtre **0x7B** verir | Sürücüsü olmayan veya devre dışı filtre listeden çıkarılır |
| 5d | Açık kalmış **Driver Verifier** (0xC4 mavi ekran döngüsü) | Kapatılır |
| 5e | Yarım kalmış kurulum / sysprep durumu (`SYSTEM\Setup`) | Sadece rapor |
| 5f | Oturum açma zinciri dosyaları (smss, csrss, wininit, winlogon, services, lsass, userinit, explorer) ve Winlogon `Shell` / `Userinit` — 0xC000021A, giriş sonrası siyah ekran | Boş veya olmayan dosyayı gösteren değer varsayılana döndürülür; eksik dosya raporlanır |
| 6 | `BootExecute` (autochk) | Eksikse eklenir |
| 7 | Sistem bölümü (EFI / System Reserved), aktif bölüm | Gerekirse harf atar, aktif yapar |
| 8 | Boot dosyaları (`bootmgr`, `bootmgfw.efi`, `bootx64.efi`) ve **BCD** (yok / bozuk / yanlış aygıt / girdi eksik / varsayılan geçersiz) — 0xc000000f, 0xc000000e, 0xc0000034, "BOOTMGR is missing" | Yedek alıp `bcdboot` ile yeniden oluşturur |
| 8b | Boş (0 bayt) veya geçersiz boot dosyası (`bootmgfw.efi`, `bootx64.efi`, `bootmgr`), 0 baytlık çekirdek dosyası | Bozuk dosya `.mwf_<tarih>` olarak kenara alınır, `bcdboot` temiz kopyayı yazar |
| 8c | EFI / System Reserved bölümü: dosya sistemi hatası, dolu bölüm | `chkdsk /f`; alan azsa uyarır |
| 8d | **UEFI firmware (NVRAM) kaydı** — BIOS sıfırlama / güncelleme / anakart değişimi sonrası "No bootable device" | BCD sağlam olsa bile "Windows Boot Manager" kaydı yeniden oluşturulur (USB UEFI modunda açıldıysa) |
| 8e | BCD `truncatememory` / `removememory` / `numproc` (msconfig "En fazla bellek" tuzağı) | Kaldırılır |
| 8f | **Boot başka diskte** — Windows SSD'de, EFI bölümü veri HDD'sinde; HDD çıkarılınca / bozulunca Windows açılmaz | Otomatik modda uyarır. **Menü 9** Windows diskinde 260 MB EFI bölümü oluşturur (boş alan yoksa `C:` 300 MB küçültülür), boot dosyalarını + BCD'yi yazar, firmware kaydını ekler. Eski diskteki EFI bölümüne dokunulmaz. MBR/BIOS disklerde aktif bölüm + boot dosyaları + MBR zaten otomatik yazılır |
| 9 | MBR ve VBR boot kodu (BIOS/MBR diskler) | `bootsect /nt60 /mbr` (= `bootrec /fixmbr` + `/fixboot`). GRUB varsa dokunmaz |
| 10 | Güvenli moda takılı kalma (BCD `safeboot`) | Kaldırır |
| 11 | Çekirdek dosyaları (ntoskrnl, hal, winload, ci.dll) | Raporlar → SFC/DISM |
| 11b | Basit zararlı yazılım taraması: Run/RunOnce (HKLM + her kullanıcı), servisler, zamanlanmış görevler, Winlogon Shell/Userinit, IFEO, AppInit_DLLs, Başlangıç klasörleri, hosts. USB'de ClamAV varsa imza taraması | **Sadece rapor**, hiçbir şey silinmez (isteğe bağlı karantinaya taşıma) |
| 12 | Boş alan | Eşik altındaysa `Windows\Temp` + `SoftwareDistribution\Download` temizlenir |
| 13 | DISM bileşen deposu (Win8+) | Bozuksa `install.wim/esd` kaynağıyla `RestoreHealth` |
| 14 | SFC (çevrimdışı) | `sfc /scannow /offwindir` |
| + | Mavi ekran | BSOD sonrası otomatik yeniden başlatma kapatılır, STOP kodu ekranda kalır |
| + | BitLocker | Kilitli birim bulunursa kurtarma anahtarı sorar |

**Güvenlik:** Her değişiklikten önce dosyalar `<WindowsSürücüsü>:\MiniWinFix_Backup\<tarih>\` altına yedeklenir. Yeniden adlandırılan klasörler `.mwf_<tarih>` uzantısıyla saklanır, silinmez. **Tanı modu** (menü 2) hiçbir şey değiştirmez, sadece rapor üretir.

Loglar: USB'de `\MiniWinFix\Logs\` ve hedef diskte `\MiniWinFix_Logs\`.

## Medyayı oluşturma

### 1. Gereksinimler (derlemeyi yapan PC'de)
1. [Windows ADK](https://learn.microsoft.com/windows-hardware/get-started/adk-install) — kurulumda yalnızca **Deployment Tools** seçin.
2. Aynı sürümün **Windows PE add-on for the ADK** paketi.
3. Yönetici PowerShell.

### 2. (Önerilir) Sürücüleri ekleyin
Intel 11. nesil ve sonrası dizüstülerde disk **VMD/RST** modundadır ve WinPE'de görünmez. Üreticinin Intel RST/VMD `.inf` sürücüsünü `Drivers\` klasörüne koyun. RAID/sunucu denetleyicileri için de aynısı.

### 3. Derleyin
```powershell
# Sadece ISO (standart WinPE) -> .\Output\MiniWinFix.iso
powershell -ExecutionPolicy Bypass -File .\Build-MiniWinFix.ps1

# ÖNERİLEN: WinRE tabanlı ISO (gömülü çevrimdışı rstrui.exe Sistem Geri Yükleme + recenv.exe)
powershell -ExecutionPolicy Bypass -File .\Build-MiniWinFix.ps1 -UseWinRE

# Özel winre.wim ile ISO + USB bellek (F: tamamen silinir, onay ister)
powershell -ExecutionPolicy Bypass -File .\Build-MiniWinFix.ps1 -UseWinRE -WinReWim D:\winre.wim -UsbDrive F

# Mevcut MiniWinFix_Build üzerinden hızlı betik/ISO güncelleme (ADK gerektirmez)
powershell -ExecutionPolicy Bypass -File .\Build-MiniWinFix.ps1 -UpdateMediaOnly
```

Parametreler: `-WorkDir` (varsayılan `C:\MiniWinFix_Build`), `-DriversPath`, `-InputLocale` (Türkçe Q varsayılan, F klavye için `041f:0001041f`), `-TimeZone`, `-UseWinRE`, `-WinReWim`, `-UpdateMediaOnly`, `-NoIso`.

ISO'yu Rufus ile de USB'ye yazabilirsiniz (GPT+UEFI veya MBR+BIOS/CSM).

## Kullanım

1. Bilgisayarı USB'den açın. **Önemli:** Windows hangi modda kuruluysa USB'yi o modda açın (GPT disk → UEFI, MBR disk → Legacy/CSM). Araç uyumsuzluk görürse uyarır.
2. Menü:
   ```
   1) Otomatik tara ve onar (önerilen)
   2) Sadece tanı (hiçbir değişiklik yapmaz)
   3) Açılış onarımı (BCD / boot dosyaları / MBR / UEFI kaydı / açılış sürücüleri)
   4) Windows Update / takılı güncelleme onarımı
   5) Disk denetimi (CHKDSK) + boş alan
   6) Sistem dosyası onarımı (DISM + SFC)
   7) Son güncellemeleri kaldır (güncelleme sonrası açılmıyorsa)
   8) Hızlı virüs taraması (başlangıç noktaları + ClamAV)
   9) Boot'u Windows diskine taşı (başka disk / HDD olmadan açılmıyorsa)
   0) Sistem Geri Yükleme / WinRE / Win11 kurtarma (veya S)
   C) Komut istemi   L) Log   R) Yeniden başlat   K) Kapat
   ```
3. Birden fazla Windows bulunursa hangisinin işleneceği sorulur (15 sn sonra hepsi).
4. Sonunda renkli özet çıkar: `OK`, `FIXED` (onarıldı), `PROBLEM` (tespit edildi), `WARN`, `FAIL` (otomatik onarılamadı).

### USB açılmıyor, Windows giriş ekranı geliyor
Bilgisayar USB'den değil iç diskten açılmıştır. Logo ekranında tek seferlik açılış menüsünü açın (Dell **F12**, HP **F9**, Lenovo **F12**, Asus **F8/Esc**) ve **"UEFI: <USB>"** girişini seçin. MiniWinFix açılınca siyah konsolda menü görünür.

### Virüs taraması (ClamAV, isteğe bağlı)
ClamAV olmadan da başlangıç noktası analizi çalışır. İmza taraması için:
1. https://www.clamav.net/downloads adresinden **Windows x64 .zip** paketini indirin.
2. `.\Prepare-ClamAV.ps1 -ZipPath <indirilen.zip>` komutunu çalıştırın. ClamAV `ClamAV\` klasörüne açılır ve imzalar indirilir (~400 MB).
3. Yeniden derleyin **veya** `ClamAV\` klasörünü USB'deki `\MiniWinFix\ClamAV\` altına kopyalayın.
4. İmzaları güncellemek için: `.\Prepare-ClamAV.ps1 -Destination F:\MiniWinFix\ClamAV`

ClamAV imzaları belleğe yüklendiği için hedef bilgisayarda en az **4 GB RAM** önerilir. Bu yalnızca temel bir taramadır, tam bir antivirüsün yerini tutmaz.

### USB üzerinde imajı yeniden derlemeden değiştirilebilenler
| Yol | Amaç |
|-----|------|
| `\MiniWinFix\config.psd1` | Davranış ayarları (hangi onarımlar açık, zaman aşımı, otomatik yeniden başlatma…) |
| `\MiniWinFix\Drivers\` | `.inf` sürücüler, açılışta `drvload` ile yüklenir |
| `\MiniWinFix\ClamAV\` | ClamAV + imza veritabanı (`Prepare-ClamAV.ps1`) |
| `\MiniWinFix\Sources\` | DISM onarım kaynağı: hedefle aynı sürümün `install.wim` / `install.esd` dosyası |
| `\MiniWinFix\MiniWinFix.ps1` | Buraya konursa imajdaki yerine bu betik çalışır (güncelleme için) |

### Komut satırı
WinPE içinde veya bir Windows'a takılı başka bir diskte:
```powershell
X:\MiniWinFix\Start.cmd -Mode Diagnose
X:\MiniWinFix\Start.cmd -Mode Auto -TargetDrive D
```
Modlar: `Menu`, `Auto`, `Diagnose`, `Boot`, `Update`, `Disk`, `Integrity`, `Malware`, `RemoveUpdates`, `MoveBoot`, `SystemRestore`. Normal Windows içinde çalıştırılırsa çalışan sistem diski otomatik olarak atlanır. Çıkış kodu: `0` sorun yok, `2` en az bir `FAIL`.

## Sınırlamalar
- WinPE x64'tür (güncel ADK'larda x86 WinPE yok). 32-bit Windows 7 için açılış, kayıt defteri, güncelleme ve sürücü onarımları çalışır; **çevrimdışı SFC aynı mimariyi gerektirdiği için atlanır**.
- Windows 7'de çevrimdışı DISM `RestoreHealth` yoktur; SFC kullanılır.
- Windows 10 1803 ve sonrasında `RegBack` varsayılan olarak boştur; hive bozuksa Sistem Geri Yükleme veya onarım kurulumu gerekir (araç raporlar).
- Mevcut bir EFI bölümü FAT32 değilse araç onu **formatlamaz** (diğer işletim sistemlerinin yükleyicilerini korumak için); gereken komutları raporlar. EFI bölümü Windows diskinde hiç yoksa menü 9 yenisini oluşturur.
- Menü 9 yalnızca basit (basic) disklerde çalışır; dinamik disk / yazılım RAID (ayna) yapılarında bölüm düzenine dokunmaz. Donanım RAID tek disk gibi göründüğü için desteklenir.
- BitLocker'lı diskler kurtarma anahtarı olmadan onarılamaz.
- Disk arızası (SMART "Unhealthy") yazılımla onarılamaz: önce verileri kurtarın.

## Dosya yapısı
```
Build-MiniWinFix.ps1        ADK ile ISO/USB derleme
Prepare-ClamAV.ps1          ClamAV + imza veritabanı hazırlama (isteğe bağlı)
Drivers\                    İmaja gömülecek .inf sürücüler
src\startnet.cmd            WinPE açılışında çalışan betik
src\MiniWinFix\MiniWinFix.ps1  Tanı + onarım motoru
src\MiniWinFix\config.psd1     Varsayılan ayarlar
src\MiniWinFix\Start.cmd       Elle başlatıcı
```
