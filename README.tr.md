# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | **Türkçe** | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

MatchSticks Driver Station, robotunu Mac'ten sürmek isteyen ekipler için ücretsiz, **macOS'a özgün (native) bir FRC driver station**'dır. **roboRIO 1.0 ve roboRIO 2.0** (NI protokolü) ile ve deneysel olarak **SystemCore** (MRCCOMM V2) ile konuşur; Apple'ın tasarım dilini izler — taşınmış bir uygulama gibi değil, gerçek bir Mac uygulaması gibi hissettirir.

[**Son sürümü indir**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**GitHub'da Star ver**](https://github.com/LYT259/MatchSticks-DriverStaion) · [Sorun bildir](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **Sadece antrenman için.** Üçüncü taraf driver station'lar resmî yarışmalarda kullanılamaz (kurallar R710 / R901). MatchSticks Driver Station; antrenman, hata ayıklama ve banka testi aracıdır.

## Başlarken

1. **İndirin**: [Releases sayfasından](https://github.com/LYT259/MatchSticks-DriverStaion/releases) macOS için `.dmg` dosyasını indirin ve **MatchSticks Driver Station**'ı **Applications** klasörüne sürükleyin.
2. **Bir kez açın**. macOS 15 ve sonrasında **Sistem Ayarları → Gizlilik ve Güvenlik → «Yine de Aç»** seçeneğini onaylayın (uygulama notarize edilmeden ücretsiz dağıtılır; Mac başına bir kez yapılır).
3. **Robotunuza bağlanın**. Takım numaranızı girin, roboRIO veya SystemCore seçin ve macOS sorduğunda **Yerel Ağ** iznini verin — robota ulaşılamıyorsa ilk kontrol edilecek şey bu izindir. Henüz robotunuz yok mu? Connection sayfasından **yerleşik roboRIO simülatörünü** başlatın ve sanal bir robotu sürün.

Arayüz **Basitleştirilmiş Çince ve İngilizce** olarak kullanılabilir.

## Neler yapabilirsiniz

- **Sürün** — Teleop / Autonomous / Test, Enable / Disable, FMS düdük sesiyle **E-Stop**, E-Stop sıfırlama, ittifak istasyonu ve maç zamanlayıcısı, uzaktan **roboRIO'yu Yeniden Başlat** ve **Robot Kodunu Yeniden Başlat**.
- **Gerçek bir maç gibi antrenman yapın** — Practice zaman çizelgesi 2022–2026 maç programlarını faz sesleri, sürüklenebilir bölüm süreleri ve A-Stop ile yeniden oynatır; FMS olmadan tam maç provası yapılır.
- **Her yerden bağlanın** — mDNS, statik `10.T.E.2`, USB veya manuel IP ile roboRIO; robottan önce radyo (OM5P veya Cudy TR1200 gibi üçüncü taraf yönlendiriciler) yoklanır; Clash Verge sistem proxy'si ve TUN modunda ek kural olmadan doğrudan bağlantı korunur.
- **Kendi kumandanızı kullanın** — her HID joystick veya gamepad (Attack3, Extreme 3D Pro, Xbox, PlayStation, Logitech, DireWolf 4 ve diğerleri) gerçek görseli, canlı eksenler / düğmeler / POV, yuva sıralama ve yuva kilidiyle.
- **Robotun gördüğünü görün** — Robot sayfası bağlantı kalitesi ve paket kaybı, çekirdek başına CPU, bellek, disk, CAN veri yolu sağlığı, güç arızaları ve sürüm bilgisi; ayrıca pil voltajı, CPU ve bağlantı kalitesi geçmişi grafikleri.
- **Robotu okuyun** — robot konsolu, hata mesajları ve driver station olay akışı tek bir yerde.
- **Kayıt tutun** — her bağlantı AdvantageScope'ta doğrudan açılabilen `.dslog` ve `.wpilog` dosyaları yazar; paket yakalamaları kaydedilip simülatöre karşı yeniden oynatılabilir.
- **Güvende kalın** — bağlantı yokken, E-Stop kilitliyken veya watchdog tetiklenmişken Enable reddedilir; iletişim düşerse veya uygulama donarsa robot otomatik olarak devre dışı bırakılır.
- **Mini Driver Station** — durum, Enable / Disable / E-Stop ve pil bilgisini gösteren, hep üstte küçük bir pencere; ikinci ekran için ideal.
- **Yerleşik WebUI** — Mac'te `http://127.0.0.1:6768` adresi tarayıcıdan günlükleri, ayarları ve güvenlik durumunu gösterir.
- **Kısayollar** — `Space` E-Stop · `Enter` Disable · `[ + ] + \` Enable · `Esc + I` E-Stop sıfırlama · `F1` kumandaları yeniden tara.

## İndir

| Platform | İndir |
| --- | --- |
| macOS 14+ (Apple Silicon ve Intel) | `MatchSticks-DriverStaion-<sürüm>.dmg` — universal, her release'in **Assets** bölümünde |
| Windows | **Yok** — Windows yalnızca otomatik test matrisinin parçasıdır; kurulabilir bir uygulama yoktur |
| Linux | **Yok** — Linux yalnızca otomatik test matrisinin parçasıdır; kurulabilir bir uygulama yoktur |

İndirdiğinizi aynı release'teki `SHA256SUMS` dosyasıyla doğrulayın (`shasum -a 256 -c SHA256SUMS`).

## Nasıl güncellenir

- Uygulama açılışta güncellemeleri kontrol eder ve yeni sürümleri **arka planda indirir**. Araç çubuğunda yuvarlak bir indirme düğmesi belirir; ilerlemeyi %0'dan %100'e görmek için tıklayın, sonra **yeniden başlatıp yüklemek** için yeniden tıklayın.
- Ayarlar'dan **stable** veya **beta** kanalını seçin. Her iki kanal da aynı sürüm kaynağını okur; beta sürümler yalnızca beta kanalı kullanıcılarına sunulur.
- Robot **etkin**ken, **bağlıyken** veya **E-Stop kilitliyken** güncelleme için yeniden başlatma engellenir — düğme nedenini açıklar. Zorunlu güncelleme yoktur, tam ekran iletişim kutusu yoktur.
- GitHub'a erişilemiyorsa (örneğin robotun radyo ağına yeni katıldıysanız), uygulama arka planda denemeye devam eder ve asla işinize karışmaz.
- **v0.1.0-alpha.7 veya daha eski bir sürümden mi geliyorsunuz?** Kasım 2026'da güncelleme imzalama anahtarı değişti; bu sürümler yeni güncellemeleri doğrulayamaz — **bir kez elle** v0.1.0-beta.20261128.1 veya daha yenisini kurun; sonrasında uygulama içi güncellemeler tekrar çalışır.

## Bilinen sorunlar ve sınırlamalar

- **Sadece antrenman** — resmî yarışmalar için değildir.
- **Yalnızca macOS.** Windows ve Linux protokol çekirdeği düzeyinde doğrulanır, ancak kurulabilir bir uygulamaları yoktur.
- **Gerçek robotla devreye alma devam ediyor** — fiziksel kumanda titreşimi veya SystemCore kamera akışı gibi öğeler protokol tarafında uygulanmıştır ve banka doğrulamasını beklemektedir (depodaki banka kontrol listesine bakın).
- **Gerçek GitHub kaynağına karşı uygulama içi güncellemeler henüz gerçek bir istemcide doğrulanmadı**; Cloudflare yansısı henüz dağıtılmadı. Bir güncelleme görünmezse `.dmg` dosyasını Releases sayfasından indirin.

## Gizlilik

- Uygulama tamamen Mac'inizde çalışır. Robot bağlantıları, günlükler ve yakalamalar bu bilgisayarda kalır.
- Robot dışındaki tek ağ trafiği **güncelleme kontrolüdür** — sürüm kaynağını GitHub'dan indirir. Robotunuz veya takımınızla ilgili hiçbir şey yüklenmez.

## Dokümantasyon dilleri

README ve sürüm notları **English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) ve עברית** dillerinde mevcuttur. Uygulamanın kendisi **Basitleştirilmiş Çince ve İngilizce** konuşur.

## Geri bildirim ve destek

- Hata mı buldunuz, fikriniz mi var? Bir [issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues) açın.
- MatchSticks Driver Station takımınıza yardımcı oluyorsa lütfen [bir Star verin](https://github.com/LYT259/MatchSticks-DriverStaion).

## Geliştiriciler için

Derleme talimatları, depo yapısı, dal modeli, üç platformlu doğrulama kapısı ve sürüm kuralları [docs/development.md](docs/development.md) ve [docs/release-kit.md](docs/release-kit.md) içinde; mimari kararlar [docs/decisions/](docs/decisions/) altında.

## Lisans ve atıf

- Lisans: **Apache-2.0** (bkz. [LICENSE](LICENSE)).
- Protokol bilgilerinin kaynakları: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) ve [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/).
- MatchSticks Driver Station bağımsız bir projedir; FIRST veya Apple ile bağlantılı değildir.
