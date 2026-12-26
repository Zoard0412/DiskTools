# DiskTools

Háttértárak tesztelése, formázása és kezelése macOS-en: valódi kapacitás, írási és olvasási sebesség, partíciók, formázás, lemezképek, elsősegély, biztonságos törlés.

*A native macOS app for testing real capacity and speed of storage devices, partitioning, formatting, disk images, first aid and secure erase. Available in Hungarian, English, German, French and Spanish.*

![Kapacitásteszt](docs/kapacitas.png)

## Mit tud?

| Fül | Funkciók |
| --- | --- |
| **Áttekintés** | A lemez és a kötetek adatai, foglaltság, a legutóbbi mérések |
| **Kapacitásteszt** | Gyors ellenőrzés (kb. 1 perc, az adatok megmaradnak), teljes felületteszt (mindent töröl), fájlalapú teszt a szabad helyen, felületolvasás |
| **Sebességteszt** | Szekvenciális és véletlen 4K írás/olvasás a köteten vagy a nyers eszközön, a sebesség a pozíció függvényében, értékelés (V30, V60, A1…) |
| **Partíciók** | Particionálás (MBR, GPT, Apple), partíció létrehozása és törlése, formázás (ExFAT, FAT32, APFS, Mac OS Extended), átnevezés, csatolás |
| **Eszközök** | Kiadás, elsősegély, SMART-állapot, lemezkép mentése és kiírása (.img, .iso, .xz, .gz, .bz2, .zip, .zst), biztonságos törlés |

A kapacitásteszt felismeri a hamis (felülcímkézett) kártyákat és pendrive-okat, megbecsüli a valós méretüket, és kérésre a valós méretre particionálja őket.

| Sebességteszt | Partíciók |
| --- | --- |
| ![Sebességteszt](docs/sebesseg.png) | ![Partíciók](docs/particiok.png) |

## Telepítés

1. Töltsd le a legújabb `DiskTools-….dmg` fájlt a **Releases** oldalról.
2. Nyisd meg, és húzd a DiskTools ikont az Alkalmazások mappára.
3. A program nincs az Apple-lel hitelesítve, ezért a macOS az első indítást letiltja. Nyisd meg egyszer, majd a **Rendszerbeállítások › Adatvédelem és biztonság** oldal alján válaszd a **Megnyitás mindenképp** gombot.

Rendszerigény: macOS 14 vagy újabb, Apple-chipes vagy inteles Mac. A SMART-állapothoz a `smartmontools`, a `.zst` lemezképekhez a `zstd` kell (`brew install smartmontools zstd`).

## Nyelv

Magyar, angol, német, francia és spanyol. A program alapból a rendszer nyelvét követi (ismeretlen nyelvnél angol); a **Beállításokban** (⌘, vagy a fogaskerék az oldalsáv alján) más is választható, és a váltás azonnali.

![Beállítások](docs/beallitasok.png)

## Biztonság

- Belső lemezen, írásvédett lemezen és azon a lemezen, amelyről a rendszer fut, minden adatvesztéssel járó művelet le van tiltva.
- Törlés előtt a program mindig rákérdez, és közvetlenül a művelet előtt ellenőrzi, hogy még ugyanaz a lemez van-e csatlakoztatva.
- A nyers eszköz eléréséhez a macOS saját ablaka kér rendszergazdai jóváhagyást; a program a jelszót nem látja.
- Megszakításkor a gyors ellenőrzés visszaírja az eredeti adatokat, és szól, ha ez nem sikerült.

### Ismert korlátok

- A beépített SD-kártyaolvasóba tett kártyát a macOS belső lemezként jelenti, ezért azon az írással járó műveletek le vannak tiltva. USB-s olvasóval nincs ilyen korlátozás.
- Az inteles változat csak Rosettával, az önteszttel lett ellenőrizve.

## Fordítás forrásból

Xcode parancssori eszközök kellenek hozzá.

```bash
./build.sh            # build/DiskTools.app
./build.sh install    # telepítés az /Applications mappába
./build.sh dmg        # letölthető csomag a dist mappába (Apple-chipes + inteles)
```

Önteszt szimulált (valódi, hamis és hibás) tárolókkal, valódi lemez érintése nélkül:

```bash
build/DiskTools.app/Contents/MacOS/DiskTools --selftest
```

A program parancssorból is használható, a kapcsolókat a `--help` sorolja fel.

### Új fordítás

A szövegek kulcsa maga a magyar mondat, a fordítások a `Resources/<nyelv>.lproj/Localizable.strings` fájlokban vannak. A `scripts/l10n.py` minden fordításkor ellenőrzi, hogy egyik nyelvből sem hiányzik semmi. Új nyelvhez egy új `.lproj` mappa, egy sor a `Language.swift` listájába és egy az `Info.plist` nyelvlistájába kell.
