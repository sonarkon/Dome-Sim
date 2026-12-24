#!/bin/bash
# HOPE Dome Sim – builds the macOS app. (Sonarkon – https://github.com/sonarkon/Dome-Sim)
#   ./build.sh native          only the Syphon module (needed for “npm start”)
#   ./build.sh dist [arch]     the app and a ZIP in dist/ (arch: arm64 = Apple silicon, default, or x64 = Intel)
# Needs Node.js, the Xcode Command Line Tools and an internet connection for the first run.
set -euo pipefail
cd "$(dirname "$0")"
SYPHON=f13dd7e56f01ab324f136d8832c2eb8e3d049880   # fixed state of https://github.com/Syphon/Syphon-Framework
SRC=build/syphon-$SYPHON

[ -d node_modules ] || npm ci --no-audit --no-fund
[ -d node_modules/electron/dist ] || node node_modules/electron/install.js
if [ ! -d "$SRC" ]; then
  mkdir -p build && rm -rf build/tmp && git init -q build/tmp
  git -C build/tmp fetch -q --depth 1 https://github.com/Syphon/Syphon-Framework.git "$SYPHON"
  git -C build/tmp checkout -q FETCH_HEAD
  mv build/tmp "$SRC"
fi

OUT=build/syphon.node
if [ ! -f "$OUT" ] || [ -n "$(find native build.sh -newer "$OUT")" ]; then
  OBJ=build/obj; rm -rf $OBJ; mkdir -p $OBJ build/include
  ln -sfn "../syphon-$SYPHON" build/include/Syphon   # the headers include each other as <Syphon/…>
  FLAGS=(-arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -O2 -fobjc-arc -fvisibility=hidden -I"$SRC" -Ibuild/include -Wno-deprecated-declarations)
  for f in CFMessageReceiver CFMessageSender ClientBase ClientConnectionManager MessageQueue MessageReceiver MessageSender Messaging \
           MetalClient MetalServer Private ServerBase ServerConnectionManager ServerDirectory; do
    clang "${FLAGS[@]}" -w -include "$SRC/Syphon_Prefix.pch" -c "$SRC/Syphon$f.m" -o $OBJ/$f.o &
  done
  clang -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -O2 -fvisibility=hidden -w -I"$SRC" -Ibuild/include -c "$SRC/SyphonDispatch.c" -o $OBJ/Dispatch.o &
  clang "${FLAGS[@]}" -include "$SRC/Syphon_Prefix.pch" -c native/renderer.m -o $OBJ/renderer.o &
  clang++ "${FLAGS[@]}" -std=c++17 -Wall -Inode_modules/node-api-headers/include -c native/syphon.mm -o $OBJ/syphon.o &
  for j in $(jobs -p); do wait "$j"; done
  clang++ -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -bundle -undefined dynamic_lookup -framework Cocoa -framework Metal -framework IOSurface $OBJ/*.o -o "$OUT"
  echo "built mac/$OUT"
fi
[ "${1:-}" = dist ] || exit 0

ARCH=${2:-arm64}
VERSION=$(node -p "require('./package.json').version")
STAGE=build/app; rm -rf $STAGE; mkdir -p $STAGE
cp main.js preload.js package.json ../index.html $STAGE/
cp "$SRC/License.txt" build/Syphon-License.txt
npx electron-packager $STAGE "HOPE Dome Sim" --platform=darwin --arch="$ARCH" --out=dist --overwrite --asar --no-prune \
  --electron-version="$(node -p "require('./package-lock.json').packages['node_modules/electron'].version")" \
  --app-bundle-id=com.sonarkon.hope-dome-sim --app-category-type=public.app-category.graphics-design --icon=icon.icns --extend-info=info.plist \
  --extra-resource=$OUT --extra-resource=../LICENSE --extra-resource=build/Syphon-License.txt --extra-resource=node_modules/electron/dist/LICENSES.chromium.html
APP="dist/HOPE Dome Sim-darwin-$ARCH/HOPE Dome Sim.app"
codesign --force --deep --sign - "$APP"        # no developer account: signed only “ad hoc”, see README
codesign --verify --deep --strict "$APP"
ZIP="dist/HOPE-Dome-Sim-$VERSION-mac-$ARCH.zip"; rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "built mac/$ZIP ($(du -h "$ZIP" | cut -f1 | tr -d ' '))"
