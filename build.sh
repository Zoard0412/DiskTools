#!/bin/zsh
# A DiskTools.app összeállítása. Használat:
#   ./build.sh            → fordítás a ./build/DiskTools.app mappába (fejlesztői példány, a telepítetthez nem nyúl)
#   ./build.sh install    → fordítás és másolás az /Applications mappába
#                           (a futó példányt NEM állítja le – az új verzió a következő indításkor lép életbe)
#   ./build.sh dmg        → dist/DiskTools-<verzió>.dmg, Apple-chipes és inteles Macekre is
# Tesztkapuk (a bináris közvetlen futtatásával, <bin> = build/DiskTools.app/Contents/MacOS/DiskTools):
#   <bin> --list [--json]                 lemezek és kötetek
#   <bin> --selftest [mappa]              önteszt szimulált (valódi és hamis) tárolókkal – valódi lemezhez nem nyúl
#   <bin> --probe <diskN|fájl>            gyors kapacitás-ellenőrzés
#   <bin> --fulltest <diskN|fájl> --destroy [--expect <névrészlet>] [--format ExFAT|FAT32 --name <név>]
#   <bin> --readscan <diskN|fájl>         csak olvasó felületvizsgálat
#   <bin> --filetest <kötet|diskNsM> [--limit <MB>]
#   <bin> --speed-file <kötet|diskNsM> [--size <MB>]
#   <bin> --speed-raw <diskN|fájl> [--write]
#   <bin> --layout <diskN>                partíciók és szabad területek
#   <bin> --partition <diskN> <MBR|GPT|APM> <fs:név:MB|R>… --destroy [--expect <névrészlet>]
#   <bin> --format-part <diskNsM> <fs> <név> --destroy   |  --delete-part <diskNsM> --destroy  |  --add-part <diskN> <fs> <név> [<MB>]
#   <bin> --rename | --mount | --unmount | --eject | --firstaid <eszköz> [--repair] | --smart <diskN>
#   <bin> --wipe <diskN|fájl> [--random] --destroy [--format <fs> --name <név>]
#   <bin> --image-save <diskN|fájl> <cél> [--gzip]   |  --image-restore <diskN|fájl> <kép> --destroy [--no-verify]
#   <bin> --fix-fake <diskN> <valós MB> <fs> <név> --destroy
#   <bin> --render-preview <mappa> [--select diskN] [--tab overview|capacity|speed|partitions|tools] [--demo név] [--mode x]
#                          [--rows N] [--action format|rename|create] [--run …] [--dark]   (a teljes lista: <bin> --help)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/DiskTools.app"
MODE="${1:-}"
[[ "$MODE" == "dmg" ]] && APP="build/release/DiskTools.app"
ARCHS=("$(uname -m)")
[[ "$MODE" == "dmg" ]] && ARCHS=(arm64 x86_64)
mkdir -p build

python3 scripts/l10n.py || { echo "✗ Hiányos fordítás"; exit 1; }

BINS=()
for ARCH in $ARCHS; do
    echo "▸ Fordítás ($ARCH)…"
    LOG="build/build-$ARCH.log"
    if ! swift build -c release --arch "$ARCH" --scratch-path ".build/$ARCH" > "$LOG" 2>&1; then
        grep -E "error:" "$LOG" || tail -20 "$LOG"
        echo "✗ Fordítási hiba – a korábbi változat érintetlen maradt."
        exit 1
    fi
    grep -E "warning:" "$LOG" || true
    BIN="$(swift build -c release --arch "$ARCH" --scratch-path ".build/$ARCH" --show-bin-path)/DiskTools"
    [[ -x "$BIN" ]] || { echo "✗ Fordítási hiba: nincs meg a program ($BIN)"; exit 1; }
    BINS+=("$BIN")
done

echo "▸ App csomag összeállítása…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create $BINS -output "$APP/Contents/MacOS/DiskTools"
strip -x "$APP/Contents/MacOS/DiskTools" 2>/dev/null || true
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
plutil -lint -s "$APP"/Contents/Info.plist "$APP"/Contents/Resources/*.lproj/*.strings
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d.%H%M)" "$APP/Contents/Info.plist"

if [[ ! -f build/AppIcon.icns || scripts/make-icon.swift -nt build/AppIcon.icns ]]; then
    swift scripts/make-icon.swift build/AppIcon.iconset >/dev/null
    iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
    rm -rf build/AppIcon.iconset
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Saját használatra: állandó aláíró azonosítóval a macOS engedélyei (pl. cserélhető kötetek) újrafordítás után is megmaradnak.
# A letölthető csomag névtelen (helyi) aláírást kap, hogy a fejlesztői tanúsítvány adatai ne kerüljenek bele.
IDENTITY=""
[[ "$MODE" == "dmg" ]] || IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')"
if [[ -n "$IDENTITY" ]] && codesign --force --options runtime --sign "$IDENTITY" "$APP" 2>/dev/null; then
    :
else
    codesign --force --options runtime --sign - "$APP" 2>&1 | grep -v "replacing existing signature" || true
fi
codesign --verify --deep --strict "$APP" || { echo "✗ Aláírási hiba"; exit 1; }
echo "✓ Kész: $APP ($(du -sh "$APP" | cut -f1 | tr -d ' '))"

if [[ "$MODE" == "install" ]]; then
    DEST="/Applications/DiskTools.app"
    RUNNING=0
    pgrep -f "$DEST/Contents/MacOS/DiskTools" >/dev/null 2>&1 && RUNNING=1
    rm -rf "$DEST"
    cp -R "$APP" "$DEST"
    if [[ $RUNNING == 1 ]]; then
        echo "✓ Telepítve: $DEST – a futó példány nem lett leállítva; az új verzió a következő indításkor lép életbe."
    else
        echo "✓ Telepítve: $DEST"
    fi
fi

if [[ "$MODE" == "dmg" ]]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)"
    DMG="dist/DiskTools-$VERSION.dmg"
    STAGE="$(mktemp -d)"
    mkdir -p dist
    cp -R "$APP" "$STAGE/"
    cp Resources/*.txt "$STAGE/"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -volname "DiskTools $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov -quiet "$DMG"
    rm -rf "${STAGE:?}"
    echo "✓ Letölthető csomag: $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '))"
fi
