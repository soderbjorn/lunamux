# News, updates and releases

How Lunamux tells people about news and new versions, how the Mac app replaces itself, and what to do for a
release. It works as in Omnivern, where most of it comes from.

## What the apps fetch

About once a day, and on "Check now", every app fetches two files from https://lunamux.dev:

- `versions.json`: the newest build of each app. An app offers it when its own build number is lower than
  `latestVersionCode`. `notes` is the page behind "What's new". `download` (`url`, `size`, `sha256`) is only for
  the Mac: the .zip that the app updates itself with. An app from before 1.11.0 ignores both.
- `news.json`: the news items.

`client/.../NewsUpdatesBackingViewModel.kt` decides what is shown and in which words, for all platforms. The
phones link to their store. On the Mac there is a line at the top about a new version, and the dialog behind the bell.

## The Mac app replaces itself

`electron/updates.js` downloads the .zip, checks its size and SHA-256, and hands it to macOS (Squirrel, through
Electron's `autoUpdater`), which checks that it is signed by the same developer. `AppUpdates.kt` is around it. It
downloads only from this repository's releases and lunamux.dev.

The server outlives the app, and it also serves the user interface. So before the restart the app stops it, which
ends what runs in the terminals; the app says how many there are and asks first. Tabs, layout and scrollback come
back. Somebody who installs a new version by hand gets the same question when the app finds an older server running.

Only a packaged Mac app updates itself. From the source tree, `LUNAMUX_NEWS_FROM=http://127.0.0.1:<port>/`
makes it read the two files from somewhere else.

## Counting

With `versions.json`, the Mac app also sends a random id that it made for itself (`install-id` in its data folder)
and the main version of macOS. The website keeps one row per install and day. The phones send nothing of the kind.
Which numbers there are and how to see them: the README in the website's repository. If what is sent changes,
the privacy page there has to change with it.

## A release for the Mac

1. Raise `version`, `build.mac.bundleShortVersion` and `build.mac.bundleVersion` in `electron/package.json`,
   commit and push.
2. Write what is new under `mac` in `history.json` in the website's repository. The website shows an entry only
   once it has a `date`, so a draft can be there before.
3. `scripts/build-release-electron.sh` makes the .dmg and the .zip, signed and notarized.
4. `scripts/publish-mac.sh upload` puts both in a release here at GitHub, with that text. No app is told yet.
5. `scripts/publish-mac.sh announce` writes `versions.json` and the date.
6. Commit and push the website. **That is the release.**

If a build turns out bad after step 6, put the earlier numbers back in `versions.json` and push. Those who have it
already get the next build, so give that a higher number.

## Trying an update first

`scripts/try-update.sh` builds an old and a new "Lunamux Test" and lets one update to the other, with nothing
published. It has its own server, port and data, and does not touch your Lunamux. It can also be `slow`, lose the
connection, or give the app something damaged or unsigned.
