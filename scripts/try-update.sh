#!/usr/bin/env bash
# Lets you go through an update of the Mac app, for real and as often as you like, with nothing published.
#
#   scripts/try-update.sh              an old version opens, and a new one waits for it
#   scripts/try-update.sh slow         the download takes about a minute
#   scripts/try-update.sh breaks       the connection is lost halfway
#   scripts/try-update.sh damaged      what comes is not what was promised
#   scripts/try-update.sh unsigned     the new version is not signed by you
#   scripts/try-update.sh --rebuild    builds both again, after a change to the app. Goes with the words above.
#
# Every start is from the beginning: the old version, and no tabs. Closing the app ends it, and so does Ctrl-C.
#
# It is an app of its own, "Lunamux Test", with its own server, port and data, all under build/try-update. Your
# Lunamux, its server and its terminals are not touched: what makes the app keep away from them is the `trial`
# field in its package.json, which only this script writes (see TRIAL in ElectronMain.kt). The website and the
# storage are a small server on this Mac (scripts/try-update-site.mjs).
#
# It signs with the same certificate as a release, but nothing goes to Apple to be notarized.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
refuse() { echo "try-update: REFUSED: $*" >&2; exit 2; }

how="works" rebuild=false
for said in "$@"; do
  case "$said" in
    slow|breaks|damaged|unsigned) how="$said" ;;
    --rebuild) rebuild=true ;;
    *) refuse "I do not know '$said'. See the top of this script." ;;
  esac
done

place="$root/build/try-update"
data="$place/data"
name="Lunamux Test"
site_port=7989
server_port=18443
installed="$place/installed/$name.app"

# The app and its helpers; the server is a Java of its own, which stays when the app quits.
app_running() { pgrep -f -- "^$place/installed/.*/Contents/(MacOS|Frameworks)/" || true; }
all_running() { pgrep -f -- "^$place/installed/" || true; }
[[ -z "$(app_running)" ]] || refuse "it is running already. Quit $name first."

if $rebuild || [[ ! -f "$place/built" ]]; then
  source "$root/scripts/mac-signing.sh"
  rm -rf "$place"
  mkdir -p "$place"
  echo "==> Staging the server, the Java runtime and the app"
  # The published toolkit, so that it does not matter which Lunula is checked out beside this folder.
  ./gradlew -Plunula.toolkit.useArtifacts=true :electron:npmInstall :electron:signServerJarNatives :electron:signBundledJre :electron:copyMainBundle

  # make <folder> <version> <build>: the settings of a real build, with another name and the `trial` field.
  make() {
    echo "==> Building $2"
    node -e '
      const fs = require("fs"), [to, output, version, build, name, port, dataDir, site] = process.argv.slice(1);
      const config = JSON.parse(fs.readFileSync("electron/package.json", "utf8")).build;
      Object.assign(config, { appId: "se.soderbjorn.lunamux.test", productName: name, forceCodeSigning: true });
      config.directories.output = output;
      config.extraMetadata = { version, productName: name, trial: { name, port: Number(port), dataDir, site } };
      Object.assign(config.mac, { bundleVersion: build, bundleShortVersion: version, notarize: false });
      fs.writeFileSync(to, JSON.stringify(config, null, 2));
    ' "$place/$1.json" "$place/$1" "$2" "$3" "$name" "$server_port" "$data" "http://127.0.0.1:$site_port/"
    (cd electron && ./node_modules/.bin/electron-builder --mac --dir --config "$place/$1.json" --publish never)
    codesign --verify --deep --strict "$(ls -d "$place/$1"/mac*/"$name.app")"
  }
  make old 0.1.0 1
  make new 0.2.0 2

  echo "==> Packing the new version"
  new="$(ls -d "$place"/new/mac*/"$name.app")"
  ditto -c -k --keepParent "$new" "$place/new.zip"
  ditto "$new" "$place/unsigned/$name.app"
  codesign --force --deep --sign - "$place/unsigned/$name.app" 2>/dev/null
  ditto -c -k --keepParent "$place/unsigned/$name.app" "$place/unsigned.zip"
  rm -rf "$place/unsigned" "$place/new"
  touch "$place/built"
fi

# Only what runs from this folder: a server that an earlier try left behind.
for pid in $(all_running); do kill "$pid" 2>/dev/null || true; done
rm -rf "$data" "$place/installed"
mkdir -p "$data" "$place/installed"
ditto "$(ls -d "$place"/old/mac*/"$name.app")" "$installed"

node "$root/scripts/try-update-site.mjs" "$site_port" "$place" "$how" &
site=$!
stop() {
  trap - EXIT INT TERM
  kill "$site" 2>/dev/null || true
  for pid in $(all_running); do kill "$pid" 2>/dev/null || true; done
}
trap stop EXIT
trap 'exit 130' INT TERM

echo
echo "==> $name 0.1.0 is opening. A line at the top says that 0.2.0 is available. (This time: $how.)"
echo "    When it has restarted, the menu $name > About says 0.2.0. Ctrl-C here ends it all."
"$installed/Contents/MacOS/$name" > "$place/app.log" 2>&1 &
# Ends when the app has been closed. It is also gone for some seconds while it is replaced, so not at once.
gone=0
while (( gone < 30 )) && kill -0 "$site" 2>/dev/null; do
  sleep 1
  if [[ -n "$(app_running)" ]]; then gone=0; else gone=$((gone + 1)); fi
done
echo "==> $name is closed."
