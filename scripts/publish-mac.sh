#!/usr/bin/env bash
# Puts the Mac build that scripts/build-release-electron.sh made where people and apps can get it.
#
#   scripts/publish-mac.sh upload      the .dmg and the .zip, as a release of soderbjorn/lunamux at GitHub.
#                                      Public, but no app is told.
#   scripts/publish-mac.sh announce    writes the version into versions.json in the website's repository, and
#                                      today's date into its entry in history.json when that has none.
#                                      Pushing that repository is the release: from then on every Mac app offers it.
#
# The .dmg is for people, the .zip is what an installed app updates itself with. The text is what stands under
# "mac" in the website's history.json, for this version. Neither step commits or pushes anything.
#
# It needs `gh`, signed in. The website is ~/repo-private/lunamux-web beside this repository's folder;
# LUNAMUX_WWW=<folder> says otherwise. The whole way of a release: docs/news-and-updates.md.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
repo="soderbjorn/lunamux"
# …/lunamux/main/.git, from a worktree too.
website="${LUNAMUX_WWW:-$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/../../.." && pwd)/lunamux-web}"

refuse() {
  echo "publish-mac: REFUSED: $*" >&2
  exit 2
}

app="$(ls -d "$root"/electron/dist/mac*/Lunamux.app 2>/dev/null | head -1 || true)"
[[ -d "$app" ]] || refuse "there is no build. Run scripts/build-release-electron.sh first."
fact() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
version="$(fact CFBundleShortVersionString)"
build="$(fact CFBundleVersion)"
dmg="$(ls "$root"/electron/dist/Lunamux-"$version"-*.dmg 2>/dev/null | head -1 || true)"
zip="${dmg%.dmg}.zip"
[[ -f "$dmg" && -f "$zip" ]] || refuse "there is no .dmg and .zip of $version in electron/dist. Run scripts/build-release-electron.sh."
xcrun stapler validate -q "$app" || refuse "this build is not notarized, so other Macs would not open it."
xcrun stapler validate -q "$dmg" || refuse "the .dmg is not notarized."
tag="v$version-$build-mac"
at="https://github.com/$repo/releases/download/$tag"
sum() { shasum -a 256 | cut -d' ' -f1; }
# What other people get from there is what is here.
same() { [[ "$(curl -fsSL "$at/$(basename "$1")" | sum)" == "$(sum < "$1")" ]]; }
[[ -f "$website/history.json" && -f "$website/versions.json" ]] ||
  refuse "no history.json and versions.json in $website. LUNAMUX_WWW=<folder> says where they are."

case "${1:-}" in
  upload)
    # What is out is never replaced: somebody may be downloading it, and its checksum is known.
    ! gh release view "$tag" --repo "$repo" >/dev/null 2>&1 || refuse "$tag is there already. Give a new build a new number."
    # The tag goes on this commit, so GitHub has to have it.
    commit="$(git rev-parse HEAD)"
    [[ -z "$(git status --porcelain --untracked-files=no)" ]] || refuse "there are changes that are not committed."
    git fetch --quiet origin
    [[ -n "$(git branch --remotes --contains "$commit")" ]] || refuse "commit ${commit:0:8} is not at GitHub yet. Push it first."
    new="$(node -e '
      const [file, version] = process.argv.slice(1);
      const one = JSON.parse(require("fs").readFileSync(file, "utf8")).mac.find((it) => it.version === version);
      if (!one || !one.notes.length) process.exit(1);
      console.log(one.notes.map((note) => "• " + note.replace(/<[^>]+>/g, "")).join("\n"));
    ' "$website/history.json" "$version")" || refuse "write what is new in $version first, under \"mac\" in $website/history.json."
    echo "==> Uploading $tag"
    gh release create "$tag" --repo "$repo" --target "$commit" --title "Lunamux $version for Mac" --notes "$new" "$dmg" "$zip"
    echo "==> Checking it as other people get it"
    for file in "$dmg" "$zip"; do
      same "$file" || refuse "$at/$(basename "$file") is not what was uploaded. Take the release away again."
      echo "    $at/$(basename "$file")"
    done
    echo "==> Uploaded. No app is told yet: scripts/publish-mac.sh announce"
    ;;
  announce)
    same "$zip" || refuse "$at/$(basename "$zip") is not this build. Upload it first."
    node -e '
      const fs = require("fs"), [site, code, name, url, size, sha256, today] = process.argv.slice(1);
      const read = (file) => JSON.parse(fs.readFileSync(`${site}/${file}`, "utf8"));
      const save = (file, it) => fs.writeFileSync(`${site}/${file}`, JSON.stringify(it, null, 2) + "\n");
      const refuse = (why) => { console.error(`publish-mac: REFUSED: ${why}`); process.exit(2); };
      const history = read("history.json"), versions = read("versions.json"), mac = versions.platforms.mac;
      const entry = history.mac.find((it) => it.version === name);
      if (!entry || !entry.notes.length) refuse(`write what is new in ${name} first, under "mac" in ${site}/history.json.`);
      if (mac.latestVersionCode > Number(code)) refuse(`build ${mac.latestVersionCode} is announced, which is newer.`);
      Object.assign(mac, { latestVersionCode: Number(code), latestVersionName: name, notes: "https://lunamux.dev/#/versions-macos", download: { url, size: Number(size), sha256 } });
      if (!entry.date) entry.date = today; // the website shows only what has one
      save("history.json", history);
      save("versions.json", versions);
    ' "$website" "$build" "$version" "$at/$(basename "$zip")" "$(stat -f %z "$zip")" "$(sum < "$zip")" "$(date +%F)"
    echo "==> Written into versions.json and history.json in $website."
    echo "    Look at them, commit them and push: that is the release."
    ;;
  *) refuse "say 'upload' or 'announce'." ;;
esac
