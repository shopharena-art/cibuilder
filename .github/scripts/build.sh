#!/usr/bin/env bash
# build.sh <target>
# اجرا داخل workflow. ورودی: پوشهٔ proj (زیپ باز شده) ؛ خروجی: پوشهٔ out
# targetها: apk aab exe msi dmg ipa deb rpm appimage linux jar war web docker wheel nupkg vsix firmware pdf
set -uo pipefail

T="${1:?target}"
W="$(cd "${GITHUB_WORKSPACE:-$PWD}" && pwd)"
P="$W/proj"
OUT="$W/out"
mkdir -p "$OUT"

die() { echo "ERROR: $*"; exit 1; }
note() { echo "==> $*"; }

# اولین فایل/پوشه با نام داده‌شده: first <maxdepth> <find-test...>
first() {
  local d="$1"; shift
  find "$P" -maxdepth "$d" "$@" -not -path '*/node_modules/*' -not -path '*/.git/*' \
    -not -path '*/build/*' -not -path '*/target/*' 2>/dev/null | sort | head -n1
}

# کپی فایل‌های خروجی: collect <dir> <glob>...
collect() {
  local dir="$1"; shift
  local n=0 g f
  for g in "$@"; do
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      cp "$f" "$OUT/" && n=$((n + 1))
    done < <(find "$dir" -type f -name "$g" -path "*${CPATH:-/}*" -not -path '*/node_modules/*' -not -path '*/CMakeFiles/*' 2>/dev/null)
  done
  echo "collected $n file(s)"
  [ "$n" -gt 0 ]
}

zipdir() { # zipdir <dir> <zip>
  local PY; PY=$(command -v python3 || command -v python)
  (cd "$1" && "$PY" -m zipfile -c "$2" .)
}

has_script() { # has_script <name> (داخل پوشهٔ جاری)
  node -e 'try{process.exit(require("./package.json").scripts&&require("./package.json").scripts[process.argv[1]]?0:1)}catch(e){process.exit(1)}' "$1"
}
has_dep() { # has_dep <package>
  node -e 'try{var p=require("./package.json");var d=Object.assign({},p.dependencies,p.devDependencies);process.exit(d[process.argv[1]]?0:1)}catch(e){process.exit(1)}' "$1"
}

npm_install() {
  if [ -f pnpm-lock.yaml ]; then npm i -g pnpm >/dev/null 2>&1; pnpm install
  elif [ -f yarn.lock ]; then yarn install --frozen-lockfile || yarn install
  elif [ -f package-lock.json ]; then npm ci || npm install
  else npm install
  fi
}

lowname() { basename "$(dirname "$1")" | tr -c 'A-Za-z0-9\n' '_'; }

# ---------------------------------------------------------------- اندروید
gradle_root() {
  local f
  f=$(first 3 \( -name gradlew -o -name settings.gradle -o -name settings.gradle.kts \))
  [ -n "$f" ] && dirname "$f"
}

run_gradle() { # run_gradle <task>...
  local GR=./gradlew
  if [ -f gradlew ]; then chmod +x gradlew; else GR=gradle; fi
  if [ -n "${KEYSTORE_BASE64:-}" ]; then
    echo "$KEYSTORE_BASE64" | base64 -d > "$RUNNER_TEMP/ks.jks"
    $GR --no-daemon "$@" \
      -Pandroid.injected.signing.store.file="$RUNNER_TEMP/ks.jks" \
      -Pandroid.injected.signing.store.password="${KEYSTORE_PASSWORD:-}" \
      -Pandroid.injected.signing.key.alias="${KEY_ALIAS:-}" \
      -Pandroid.injected.signing.key.password="${KEY_PASSWORD:-}"
  else
    $GR --no-daemon "$@"
  fi
}

build_android() { # build_android apk|aab
  local kind="$1" PUB
  PUB=$(first 3 -name pubspec.yaml)
  if [ -n "$PUB" ]; then
    note "Flutter: $(dirname "$PUB")"
    cd "$(dirname "$PUB")" || return 1
    flutter pub get || return 1
    if [ "$kind" = aab ]; then flutter build appbundle --release || return 1
    else flutter build apk --release || return 1; fi
    CPATH=outputs collect "$(pwd)/build" "*.$kind"
    return
  fi
  local ROOT; ROOT=$(gradle_root)
  [ -n "$ROOT" ] || die "پروژهٔ گردل پیدا نشد (gradlew یا settings.gradle لازم است)"
  note "project root: $ROOT"
  # React Native و مشابه: وابستگی‌های npm در پوشهٔ بالاتر
  if [ -f "$ROOT/../package.json" ]; then
    note "npm install (React Native)"
    (cd "$ROOT/.." && npm_install) || return 1
  fi
  cd "$ROOT" || return 1
  if [ "$kind" = aab ]; then
    run_gradle bundleRelease || return 1
  elif [ -n "${KEYSTORE_BASE64:-}" ]; then
    run_gradle assembleRelease || return 1
  else
    run_gradle assembleDebug || return 1
  fi
  CPATH=outputs collect "$ROOT" "*.$kind"
}

# ---------------------------------------------------------------- Tauri / Electron
tauri_build() { # tauri_build [bundles]
  local conf root; conf=$(first 4 -path '*src-tauri/tauri.conf.json')
  [ -n "$conf" ] || return 2
  root=$(dirname "$(dirname "$conf")")
  note "Tauri: $root"
  cd "$root" || return 1
  if [ -f package.json ]; then
    npm_install || return 1
    if has_dep @tauri-apps/cli; then npx tauri build ${1:+--bundles $1} || return 1; return; fi
  fi
  cargo install tauri-cli --locked || return 1
  cargo tauri build ${1:+--bundles $1} || return 1
}

# پوشهٔ خروجی بسته‌های Tauri
tauri_out() { find "$P" -type d -path '*/target/release/bundle' -not -path '*/node_modules/*' 2>/dev/null | head -n1; }

electron_root() {
  local f d
  while IFS= read -r f; do
    d=$(dirname "$f")
    (cd "$d" && has_dep electron) && { echo "$d"; return; }
  done < <(find "$P" -maxdepth 2 -name package.json -not -path '*/node_modules/*' | sort)
  return 1
}

electron_build() { # electron_build <platform-flags...>
  local root; root=$(electron_root) || return 2
  note "Electron: $root"
  cd "$root" || return 1
  npm_install || return 1
  CSC_IDENTITY_AUTO_DISCOVERY=false npx --yes electron-builder "$@" --publish never || return 1
}

# ---------------------------------------------------------------- ویندوز
build_exe() {
  local CSPROJ SLN CARGO GOMOD CMAKE BAT d
  CSPROJ=$(first 4 -name '*.csproj')
  SLN=$(first 4 -name '*.sln')
  CARGO=$(first 3 -name Cargo.toml)
  GOMOD=$(first 3 -name go.mod)
  CMAKE=$(first 3 -name CMakeLists.txt)
  BAT=$(first 3 -name build.bat)

  tauri_build nsis; local rc=$?
  if [ $rc -eq 0 ]; then
    collect "$(tauri_out)" "*.exe"; return
  elif [ $rc -ne 2 ]; then return 1; fi

  electron_build --win --x64; rc=$?
  if [ $rc -eq 0 ]; then collect "$(electron_root)/dist" "*.exe"; return
  elif [ $rc -ne 2 ]; then return 1; fi

  if [ -n "$CSPROJ" ]; then
    note "dotnet publish: $CSPROJ"
    dotnet publish "$CSPROJ" -c Release -r win-x64 --self-contained false -o "$OUT" || return 1
  elif [ -n "$SLN" ]; then
    note "dotnet build: $SLN"
    dotnet build "$SLN" -c Release || return 1
    collect "$(dirname "$SLN")" "*.exe"
  elif [ -n "$CARGO" ]; then
    d=$(dirname "$CARGO"); note "cargo: $d"
    (cd "$d" && cargo build --release) || return 1
    find "$d/target/release" -maxdepth 1 -name '*.exe' -exec cp {} "$OUT/" \;
  elif [ -n "$GOMOD" ]; then
    d=$(dirname "$GOMOD"); note "go: $d"
    (cd "$d" && go build -o "$OUT/" ./...) || return 1
  elif [ -n "$CMAKE" ]; then
    d=$(dirname "$CMAKE"); note "cmake: $d"
    cmake -S "$d" -B "$W/cmake-build" || return 1
    cmake --build "$W/cmake-build" --config Release || return 1
    collect "$W/cmake-build" "*.exe"
  elif [ -n "$BAT" ]; then
    d=$(dirname "$BAT"); note "build.bat: $d"
    (cd "$d" && cmd //c build.bat) || return 1
    collect "$d" "*.exe"
  else
    die "نوع پروژه شناخته نشد (csproj، sln، Cargo.toml، go.mod، CMakeLists.txt، build.bat، Electron یا Tauri لازم است)"
  fi
}

build_msi() {
  local WIXPROJ WXS rc
  WIXPROJ=$(first 4 -name '*.wixproj')
  WXS=$(first 4 -name '*.wxs')
  if [ -n "$WIXPROJ" ]; then
    note "wix project: $WIXPROJ"
    dotnet build "$WIXPROJ" -c Release || return 1
    collect "$(dirname "$WIXPROJ")" "*.msi"; return
  fi
  tauri_build msi; rc=$?
  if [ $rc -eq 0 ]; then collect "$(tauri_out)" "*.msi"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  electron_build --win msi --x64; rc=$?
  if [ $rc -eq 0 ]; then collect "$(electron_root)/dist" "*.msi"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  if [ -n "$WXS" ]; then
    local WB; WB="$(cygpath -u "${WIX:-C:\\Program Files (x86)\\WiX Toolset v3.14\\}")bin"
    note "WiX 3: $WXS"
    local d; d=$(dirname "$WXS"); cd "$d" || return 1
    "$WB/candle.exe" -nologo -out "$W/wixobj/" *.wxs || return 1
    "$WB/light.exe" -nologo -sval -out "$OUT/app.msi" "$W"/wixobj/*.wixobj || return 1
    return
  fi
  die "پروژهٔ WiX (.wixproj یا .wxs)، Tauri یا Electron پیدا نشد"
}

# ---------------------------------------------------------------- مک و iOS
xcode_pick() { # xcode_pick -> چاپ: <flag> <path> <scheme>
  local WS PRJ flag path
  WS=$(first 4 -name '*.xcworkspace' -not -path '*.xcodeproj/*')
  PRJ=$(first 4 -name '*.xcodeproj')
  if [ -n "$WS" ]; then flag=-workspace; path="$WS"
  elif [ -n "$PRJ" ]; then flag=-project; path="$PRJ"
  else return 1; fi
  local PY; PY=$(command -v python3 || command -v python)
  local scheme
  scheme=$(xcodebuild -list -json "$flag" "$path" 2>/dev/null | "$PY" -c '
import json,sys
raw=sys.stdin.read()
try:
    d=json.loads(raw[raw.index("{"):])
except Exception:
    sys.exit(0)
x=d.get("workspace") or d.get("project") or {}
s=[a for a in x.get("schemes",[]) if "Pods" not in a]
print(s[0] if s else "")')
  [ -n "$scheme" ] || return 1
  echo "$flag|$path|$scheme"
}

xcode_build() { # xcode_build <sdk> <config-dir-name>
  local pick flag path scheme dir
  pick=$(xcode_pick) || die "پروژهٔ Xcode (.xcodeproj یا .xcworkspace) پیدا نشد"
  flag=${pick%%|*}; path=${pick#*|}; scheme=${path#*|}; path=${path%%|*}
  dir=$(dirname "$path")
  if [ -f "$dir/Podfile" ]; then (cd "$dir" && pod install) || return 1; [ -d "${path%.xcodeproj}.xcworkspace" ] && { flag=-workspace; path="${path%.xcodeproj}.xcworkspace"; }; fi
  note "xcodebuild $flag $path scheme=$scheme sdk=$1"
  xcodebuild "$flag" "$path" -scheme "$scheme" -configuration Release -sdk "$1" \
    -derivedDataPath "$W/xbuild" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build || return 1
}

make_ipa() { # make_ipa <app-dir> <name>
  rm -rf "$W/Payload"; mkdir -p "$W/Payload"
  cp -R "$1" "$W/Payload/"
  (cd "$W" && zip -qr "$OUT/$2.ipa" Payload)
}

build_ipa() {
  local PUB; PUB=$(first 3 -name pubspec.yaml)
  if [ -n "$PUB" ]; then
    note "Flutter iOS"
    cd "$(dirname "$PUB")" || return 1
    flutter pub get || return 1
    flutter build ios --release --no-codesign || return 1
    local app; app=$(find build/ios/iphoneos -maxdepth 1 -name '*.app' | head -n1)
    [ -n "$app" ] || die "خروجی .app پیدا نشد"
    make_ipa "$app" "$(basename "$app" .app)"; return
  fi
  local PJ; PJ=$(first 3 -name package.json)
  [ -n "$PJ" ] && [ -d "$(dirname "$PJ")/ios" ] && (cd "$(dirname "$PJ")" && npm_install)
  xcode_build iphoneos || return 1
  local app; app=$(find "$W/xbuild/Build/Products" -maxdepth 2 -name '*.app' -path '*iphoneos*' | head -n1)
  [ -n "$app" ] || die "خروجی .app پیدا نشد"
  make_ipa "$app" "$(basename "$app" .app)"
  echo "توجه: فایل ipa بدون امضا است؛ برای نصب باید با امضای خودتان (مثلاً AltStore/Sideloadly) نصب شود."
}

build_dmg() {
  local rc PUB
  tauri_build dmg; rc=$?
  if [ $rc -eq 0 ]; then collect "$(tauri_out)" "*.dmg"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  electron_build --mac dmg; rc=$?
  if [ $rc -eq 0 ]; then collect "$(electron_root)/dist" "*.dmg"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  PUB=$(first 3 -name pubspec.yaml)
  local app
  if [ -n "$PUB" ]; then
    cd "$(dirname "$PUB")" || return 1
    flutter pub get && flutter build macos --release || return 1
    app=$(find build/macos/Build/Products/Release -maxdepth 1 -name '*.app' | head -n1)
  else
    xcode_build macosx || return 1
    app=$(find "$W/xbuild/Build/Products/Release" -maxdepth 1 -name '*.app' | head -n1)
  fi
  [ -n "$app" ] || die "خروجی .app پیدا نشد"
  local nm; nm=$(basename "$app" .app)
  hdiutil create -volname "$nm" -srcfolder "$app" -ov -format UDZO "$OUT/$nm.dmg" || return 1
}

# ---------------------------------------------------------------- لینوکس
linux_deps_tauri() {
  sudo apt-get update -y
  sudo apt-get install -y libwebkit2gtk-4.1-dev build-essential libssl-dev \
    libayatana-appindicator3-dev librsvg2-dev libgtk-3-dev patchelf file
}

build_deb() {
  local rc ctl CARGO
  ctl=$(first 3 -path '*debian/control')
  if [ -n "$ctl" ]; then
    local d; d=$(dirname "$(dirname "$ctl")")
    note "dpkg-buildpackage: $d"
    sudo apt-get update -y && sudo apt-get install -y devscripts debhelper build-essential fakeroot || return 1
    (cd "$d" && dpkg-buildpackage -us -uc -b) || return 1
    find "$(dirname "$d")" -maxdepth 1 -name '*.deb' -exec cp {} "$OUT/" \;
    ls "$OUT"/*.deb >/dev/null 2>&1; return
  fi
  if [ -n "$(first 4 -path '*src-tauri/tauri.conf.json')" ]; then
    linux_deps_tauri || return 1
    tauri_build deb && collect "$(tauri_out)" "*.deb"; return
  fi
  electron_build --linux deb; rc=$?
  if [ $rc -eq 0 ]; then collect "$(electron_root)/dist" "*.deb"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  CARGO=$(first 3 -name Cargo.toml)
  if [ -n "$CARGO" ]; then
    cd "$(dirname "$CARGO")" || return 1
    cargo install cargo-deb --locked || return 1
    cargo deb || return 1
    collect "$(pwd)/target/debian" "*.deb"; return
  fi
  die "برای deb پوشهٔ debian/control، Tauri، Electron یا Cargo.toml لازم است"
}

build_rpm() {
  local rc CARGO
  sudo apt-get update -y && sudo apt-get install -y rpm || return 1
  if [ -n "$(first 4 -path '*src-tauri/tauri.conf.json')" ]; then
    linux_deps_tauri || return 1
    tauri_build rpm && collect "$(tauri_out)" "*.rpm"; return
  fi
  electron_build --linux rpm; rc=$?
  if [ $rc -eq 0 ]; then collect "$(electron_root)/dist" "*.rpm"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  CARGO=$(first 3 -name Cargo.toml)
  if [ -n "$CARGO" ]; then
    cd "$(dirname "$CARGO")" || return 1
    cargo build --release || return 1
    cargo install cargo-generate-rpm --locked || return 1
    cargo generate-rpm || return 1
    collect "$(pwd)/target/generate-rpm" "*.rpm"; return
  fi
  die "برای rpm پروژهٔ Tauri، Electron یا Cargo.toml (با تنظیمات generate-rpm) لازم است"
}

build_appimage() {
  local rc
  if [ -n "$(first 4 -path '*src-tauri/tauri.conf.json')" ]; then
    linux_deps_tauri || return 1
    tauri_build appimage && collect "$(tauri_out)" "*.AppImage"; return
  fi
  electron_build --linux AppImage; rc=$?
  if [ $rc -eq 0 ]; then collect "$(electron_root)/dist" "*.AppImage"; return
  elif [ $rc -ne 2 ]; then return 1; fi
  die "برای AppImage پروژهٔ Tauri یا Electron لازم است"
}

build_linux() {
  local CSPROJ CARGO GOMOD CMAKE MK d
  CSPROJ=$(first 4 -name '*.csproj')
  CARGO=$(first 3 -name Cargo.toml)
  GOMOD=$(first 3 -name go.mod)
  CMAKE=$(first 3 -name CMakeLists.txt)
  MK=$(first 3 -name Makefile)
  if [ -n "$CARGO" ]; then
    d=$(dirname "$CARGO"); note "cargo: $d"
    (cd "$d" && cargo build --release) || return 1
    find "$d/target/release" -maxdepth 1 -type f -perm -u+x ! -name '*.so' ! -name '*.d' -exec cp {} "$OUT/" \;
  elif [ -n "$GOMOD" ]; then
    d=$(dirname "$GOMOD"); note "go: $d"
    (cd "$d" && go build -o "$OUT/" ./...) || return 1
  elif [ -n "$CMAKE" ]; then
    d=$(dirname "$CMAKE"); note "cmake: $d"
    cmake -S "$d" -B "$W/cmake-build" -DCMAKE_BUILD_TYPE=Release || return 1
    cmake --build "$W/cmake-build" -j"$(nproc)" || return 1
    find "$W/cmake-build" -type f -perm -u+x ! -name '*.so*' ! -name '*.a' -not -path '*/CMakeFiles/*' -not -name 'cmake*' -not -name '*.cmake' -exec cp {} "$OUT/" \;
  elif [ -n "$CSPROJ" ]; then
    note "dotnet publish linux-x64: $CSPROJ"
    dotnet publish "$CSPROJ" -c Release -r linux-x64 --self-contained true -o "$W/pub" || return 1
    tar -C "$W/pub" -czf "$OUT/app-linux-x64.tar.gz" .
  elif [ -n "$MK" ]; then
    d=$(dirname "$MK"); note "make: $d"
    (cd "$d" && make -j"$(nproc)") || return 1
    find "$d" -maxdepth 2 -type f -perm -u+x ! -name '*.sh' ! -name '*.o' ! -name '*.so*' ! -name Makefile -not -path '*/.git/*' -exec cp {} "$OUT/" \;
  else
    die "نوع پروژه شناخته نشد (Cargo.toml، go.mod، CMakeLists.txt، csproj یا Makefile لازم است)"
  fi
  ls "$OUT" | grep -q .
}

# ---------------------------------------------------------------- جاوا، وب، بسته‌ها
build_java() { # build_java jar|war
  local POM GR d
  POM=$(first 3 -name pom.xml)
  GR=$(first 3 \( -name build.gradle -o -name build.gradle.kts \))
  if [ -n "$POM" ]; then
    d=$(dirname "$POM"); note "maven: $d"
    (cd "$d" && mvn -B package -DskipTests) || return 1
    collect "$d/target" "*.$1"
  elif [ -n "$GR" ]; then
    d=$(dirname "$GR"); note "gradle: $d"
    (cd "$d" && { if [ -f gradlew ]; then chmod +x gradlew; ./gradlew --no-daemon build -x test; else gradle --no-daemon build -x test; fi; }) || return 1
    collect "$d/build/libs" "*.$1"
  else
    die "pom.xml یا build.gradle پیدا نشد"
  fi
}

build_web() {
  local PUB PJ d out
  PUB=$(first 3 -name pubspec.yaml)
  if [ -n "$PUB" ]; then
    cd "$(dirname "$PUB")" || return 1
    flutter pub get && flutter build web --release || return 1
    zipdir build/web "$OUT/web-build.zip"; return
  fi
  PJ=$(first 3 -name package.json)
  if [ -n "$PJ" ]; then
    d=$(dirname "$PJ"); cd "$d" || return 1
    npm_install || return 1
    if has_script build; then npm run build || return 1; fi
    for out in dist build out .output/public public; do
      if [ -d "$out" ] && [ -n "$(ls -A "$out" 2>/dev/null)" ]; then
        note "web output: $d/$out"; zipdir "$out" "$OUT/web-build.zip"; return
      fi
    done
    die "پوشهٔ خروجی وب (dist, build, out, public) پیدا نشد"
  fi
  local IDX; IDX=$(first 2 -name index.html)
  if [ -n "$IDX" ]; then
    note "سایت ایستا"; zipdir "$(dirname "$IDX")" "$OUT/web-static.zip"; return
  fi
  die "پروژهٔ وب پیدا نشد (package.json، pubspec.yaml یا index.html لازم است)"
}

build_docker() {
  local DF d name
  DF=$(first 3 -name Dockerfile)
  [ -n "$DF" ] || die "Dockerfile پیدا نشد"
  d=$(dirname "$DF"); name=$(basename "$d" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '-' | sed 's/^-*//;s/-*$//')
  [ -n "$name" ] || name=app
  [ "$name" = proj ] && name=app
  note "docker build: $d"
  docker build -t "$name:latest" -f "$DF" "$d" || return 1
  docker save "$name:latest" | gzip > "$OUT/$name-image.tar.gz"
  echo "برای استفاده: docker load < $name-image.tar.gz"
}

build_wheel() {
  local PY F d
  F=$(first 3 \( -name pyproject.toml -o -name setup.py \))
  [ -n "$F" ] || die "pyproject.toml یا setup.py پیدا نشد"
  d=$(dirname "$F")
  python3 -m venv "$W/.venv" || return 1
  . "$W/.venv/bin/activate"
  pip install --upgrade pip build || return 1
  (cd "$d" && python -m build) || return 1
  collect "$d/dist" "*.whl" "*.tar.gz"
}

build_nupkg() {
  local F; F=$(first 4 \( -name '*.sln' -o -name '*.csproj' \))
  [ -n "$F" ] || die "csproj یا sln پیدا نشد"
  note "dotnet pack: $F"
  dotnet pack "$F" -c Release -o "$OUT" || return 1
}

build_vsix() {
  local PJ d
  PJ=$(first 3 -name package.json)
  [ -n "$PJ" ] || die "package.json افزونه پیدا نشد"
  d=$(dirname "$PJ"); cd "$d" || return 1
  npm_install || return 1
  printf 'y\n' | npx --yes @vscode/vsce package --allow-missing-repository --out "$OUT/" || return 1
}

build_firmware() {
  local F d e
  F=$(first 3 -name platformio.ini)
  [ -n "$F" ] || die "platformio.ini پیدا نشد (برای فریمور از PlatformIO استفاده کنید)"
  d=$(dirname "$F")
  python3 -m venv "$W/.venv" || return 1
  . "$W/.venv/bin/activate"
  pip install --upgrade pip platformio || return 1
  (cd "$d" && pio run) || return 1
  local n=0 f
  for e in "$d"/.pio/build/*/; do
    for f in "$e"firmware.bin "$e"firmware.hex "$e"firmware.elf "$e"firmware.uf2; do
      [ -f "$f" ] && { cp "$f" "$OUT/$(basename "$e")-$(basename "$f")"; n=$((n + 1)); }
    done
  done
  echo "collected $n file(s)"
  [ "$n" -gt 0 ]
}

build_pdf() {
  local TEX d
  TEX=$(grep -rl '\\documentclass' "$P" --include='*.tex' 2>/dev/null | awk '{print length, $0}' | sort -n | head -n1 | cut -d' ' -f2-)
  [ -n "$TEX" ] || die "فایل .tex اصلی (دارای \\documentclass) پیدا نشد"
  d=$(dirname "$TEX")
  note "latex: $TEX"
  sudo apt-get update -y
  sudo apt-get install -y latexmk texlive-latex-extra texlive-fonts-recommended texlive-xetex texlive-lang-other || return 1
  (cd "$d" && { latexmk -pdf -interaction=nonstopmode -halt-on-error "$(basename "$TEX")" \
    || latexmk -xelatex -interaction=nonstopmode -halt-on-error "$(basename "$TEX")"; }) || return 1
  collect "$d" "*.pdf"
}

# ---------------------------------------------------------------- اجرا
case "$T" in
  apk)       build_android apk ;;
  aab)       build_android aab ;;
  exe)       build_exe ;;
  msi)       build_msi ;;
  dmg)       build_dmg ;;
  ipa)       build_ipa ;;
  deb)       build_deb ;;
  rpm)       build_rpm ;;
  appimage)  build_appimage ;;
  linux)     build_linux ;;
  jar)       build_java jar ;;
  war)       build_java war ;;
  web)       build_web ;;
  docker)    build_docker ;;
  wheel)     build_wheel ;;
  nupkg)     build_nupkg ;;
  vsix)      build_vsix ;;
  firmware)  build_firmware ;;
  pdf)       build_pdf ;;
  *) die "نوع خروجی ناشناخته: $T" ;;
esac
rc=$?
echo "---- output ----"
ls -la "$OUT" || true
exit $rc
