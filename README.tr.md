# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | **Türkçe** | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

Mac kullanan FRC ekipleri için ücretsiz bir driver station. NI protokolü üzerinden roboRIO 1.0 ve 2.0 ile, deneysel olarak SystemCore (MRCCOMM V2) ile konuşur. Arayüz Apple'ın tasarım dilini izler; Basitleştirilmiş Çince ve İngilizce olarak gelir.

[İndir](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [Sorunlar](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ Sadece antrenman için. Üçüncü taraf driver station'lar resmî yarışmalarda kullanılamaz (R710 / R901).

## Neler yapar

- Teleop, Autonomous ve Test modları, Enable / Disable, FMS düdüğüyle E-Stop, ittifak istasyonu ve maç zamanlayıcısı, roboRIO'yu veya robot kodunu uzaktan yeniden başlatma.
- 2022–2026 maç programlarını faz sesleri, ayarlanabilir bölümler ve A-Stop ile yeniden oynatan bir Practice zaman çizelgesi; FMS olmadan tam maç provası.
- mDNS, `10.T.E.2`, USB veya manuel IP ile bağlantı. Önce radyo kontrol edilir (OM5P, Cudy TR1200 ve diğer üçüncü taraf yönlendiriciler). Cudy kılavuzu için Radio IP alanını boş bırakın: DS `10.T.E.1` adresini yoklar, roboRIO ise IP/MAC bağlama ile `10.T.E.2` kullanır. Clash Verge proxy'si ve TUN modunda ek kural olmadan çalışır; bkz. `docs/bench-checklist.md`.
- Gerçek kumanda görseli, canlı eksenler ve düğmeler, yuva sıralama ve yuva kilidiyle her HID joystick veya gamepad.
- Bağlantı kalitesi, CPU, bellek, disk, CAN durumu, güç arızaları ve pil, CPU ile bağlantı kalitesi geçmişi grafiklerini gösteren bir Robot sayfası.
- Robot konsolu, hata mesajları ve driver station olayları tek bir yerde. Her bağlantı AdvantageScope'ta açılan `.dslog` ve `.wpilog` dosyaları yazar.
- Bağlantı yokken, E-Stop kilitliyken, watchdog tetiklenmişken veya genel durdurma dinleyicisi hazır değilken Enable reddedilir. Enable ve Practice, Input Monitoring gerektirir. İzin veya dinleyici kaybolduğunda ya da Secure Event Input etkinleştiğinde çıkışlar devre dışı kalır ve Practice durur.
- Hep üstte duran bir Mini Driver Station penceresi, `http://127.0.0.1:6768` adresinde yerel bir WebUI ve `[ + ] + \` Enable kısayolu.
- Enable veya Practice sırasında Space, E-Stop uygular; Return veya sayısal klavye Enter tuşu, metin alanı düzenlenirken bile her uygulamadan devre dışı bırakır. Yarım kalan metin gönderilmez.
- Yerleşik bir roboRIO simülatörü; robot olmadan tüm akış çalışır.

## İndir

| Platform | İndir |
| --- | --- |
| macOS 14+ (Apple Silicon ve Intel) | `MatchSticks-DriverStaion-<sürüm>.dmg`, universal, her release'in Assets bölümünde |
| Windows | Yok. Windows yalnızca otomatik test matrisinde yer alır. |
| Linux | Yok. Linux yalnızca otomatik test matrisinde yer alır. |

Dosyayı aynı release'teki `SHA256SUMS` ile doğrulayın.

## Kurulum

1. `.dmg` dosyasını açın ve uygulamayı Applications'a sürükleyin.
2. macOS 15 veya sonrasında, Sistem Ayarları → Gizlilik ve Güvenlik → «Yine de Aç» üzerinden bir kez izin verin. Uygulama ücretsizdir ve notarize edilmemiştir.
3. Takım numaranızı girin, roboRIO veya SystemCore seçin ve sorulduğunda Yerel Ağ iznini verin. Robot bulunamazsa önce bu izni kontrol edin.
4. Permissions & Help bölümünü açın, Input Monitoring iznini verin ve Check Again seçeneğine tıklayın. Dinleyici hâlâ hazır değilse uygulamayı kapatıp yeniden açın. Yalnızca otomatik loopback simülatör sondaları muaftır; manuel simülatör bağlantıları da bu izni gerektirir.

## Güncellemeler

Uygulama açılışta GitHub'a bakar ve yeni sürümleri arka planda indirir. İndirme sırasında küçük mavi bir hap yüzdeyi gösterir. Mavi daire güncellemenin hazır olduğu anlamına gelir; yeniden başlatıp kurmak için bir kez tıklayın. Robot etkinken, bağlıyken veya E-Stop kilitliyken bir kilit görünür. Ayarlar'dan stable veya beta kanalını seçin. Çıkarken bir güncelleme hazırsa çıkışta kurulur.

v0.1.0-alpha.7'ye kadar olan sürümler yeni güncelleme imzasını doğrulayamaz. v0.1.0-beta.20261128.1 veya daha yenisini bir kez elle kurun; sonrasında uygulama içi güncellemeler çalışır.

## Sınırlamalar

- Resmî yarışmalar için değil.
- Yalnızca macOS.
- Gerçek robotla devreye alma sürüyor; kumanda titreşimi ve SystemCore kamera akışı banka doğrulamasını bekliyor.
- Durdurma tuşları ve etkinleştirme kapıları yalnızca otomatik testler ve yerel simülatörle doğrulandı. Gerçek Input Monitoring istemi, gerçek arka plan tuş basışları ve gerçek robot donanımı henüz test edilmedi.
- Gerçek GitHub kaynağına karşı uygulama içi güncellemeler henüz gerçek bir istemcide doğrulanmadı. Bir şey görünmezse `.dmg` dosyasını indirin.

## Gizlilik

Her şey Mac'inizde çalışır. Robot bağlantıları, günlükler ve yakalamalar orada kalır. Her etkinleştirmede ayrıca Mac'inizde bir tanı günlüğü kaydedilir ve 14 gün sonra silinir. “Tanı verilerini paylaş” ayarı varsayılan olarak kapalıdır. Açarsanız, bu günlük her etkinleştirme bittiğinde geliştiriciye yüklenir. İçinde takım numaranız ve robotun IP adresi bulunur; oyun kumandası girişi veya robot programı çıktısı bulunmaz. Başka tek ağ trafiği GitHub'a yapılan güncelleme kontrolüdür.

## Diller

Bu README ve sürüm notları English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) ve עברית dillerinde. Uygulamanın kendisi yalnızca Basitleştirilmiş Çince ve İngilizce.

## Geliştiriciler

Derleme talimatları, dal modeli, doğrulama kapısı ve sürüm kuralları: [docs/development.md](docs/development.md) ve [docs/release-kit.md](docs/release-kit.md).

## Lisans

Apache-2.0. Bkz. [LICENSE](LICENSE). Protokol referansları: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md). FIRST veya Apple ile bağlantılı değildir.
