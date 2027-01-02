<div align="center">

<img src="docs/app-icon.png" width="128" alt="Deezer Lite logo">

# Deezer Lite · iOS

![Version](https://img.shields.io/badge/version-2.7.1-a238ff)
![iOS](https://img.shields.io/badge/iOS-17%2B-black?logo=apple)
![Swift](https://img.shields.io/badge/SwiftUI-native-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/engine-Rust-B7410E?logo=rust&logoColor=white)
![License](https://img.shields.io/badge/license-AGPL--3.0-blue)

</div>

A lightweight, native Deezer client for iPhone: a **SwiftUI** interface on top of a **Rust** engine that handles
networking, the play queue and audio.

<p align="center">
  <a href="https://discord.gg/fusjNAugST"><img src="https://img.shields.io/badge/Join_our_Discord-5865F2?style=for-the-badge&logo=discord&logoColor=white" alt="Join our Discord"></a><br>
  Found a bug? <b>Don't hesitate to tell us!</b>
</p>

> 🐛 **Bugs and ideas**: open an [issue](https://github.com/Hippxrr/DeezerLite/issues) (see [Contributing](#-contributing)).
>
> 🤖 **Vibe-coded project**: largely written with AI, and tested step by step on a real iPhone.
>
> ⚠️ **Unofficial app**, not affiliated with Deezer: see the [Disclaimer](#%EF%B8%8F-disclaimer).

| | |
|---|---|
| **Runs on** | iPhone, iOS 17 or later, portrait. Liquid Glass on iOS 26, mini player inside the iOS tab bar on iOS 26.1 and later |
| **Needs** | A Deezer account. FLAC requires a subscription that includes lossless |
| **Get it** | [Latest release](https://github.com/Hippxrr/DeezerLite/releases/latest) (unsigned IPA, recommended), or [build it yourself](#-building-the-ipa) (newest code, may have bugs) |
| **Install** | Sideloading only: no App Store, no TestFlight, no source to add |
| **Version** | 2.7.1 |
| **Name on the phone** | Deezer (on purpose, for a familiar home screen; not the official app) |
| **Bundle ID** | `com.hippxrr.deezerlite` |
| **Built with** | SwiftUI and Observation, a Rust engine (2021 edition), UniFFI 0.29 between the two, XcodeGen |

---

## Contents

1. [Install](#-install)
2. [Features](#-features)
3. [Sign-in and account](#-sign-in-and-account)
4. [Privacy](#-privacy)
5. [Architecture](#-architecture)
6. [Audio pipeline](#-audio-pipeline)
7. [Building the IPA](#-building-the-ipa)
8. [Contributing](#-contributing)
9. [Credits](#-credits)
10. [Disclaimer](#%EF%B8%8F-disclaimer)
11. [License](#-license)

---

## 📲 Install

1. Download `DeezerLite-x.x.x.ipa` from the [latest release](https://github.com/Hippxrr/DeezerLite/releases/latest).
2. Install it with a sideloading tool (Sideloadly, AltStore…), which signs it with your own Apple ID or certificate.
3. Open the app and [sign in](#-sign-in-and-account).

Good to know:

- The IPA is not signed by Apple: it cannot be opened directly on the iPhone, it has to go through one of these tools.
- With a **free Apple ID**, iOS stops opening a sideloaded app after 7 days, until the tool signs it again.
- **CarPlay** only works if the signing profile includes the CarPlay audio entitlement, which Apple grants on request.
- **Prefer the release.** This page describes the code on `main`, which can be ahead of the latest release, even with the
  [same version number](#versioning). Its newest features come first in a [build you make yourself](#-building-the-ipa), but
  that code is still being worked on and may have bugs.

---

## ✨ Features

### Playback

- **Selectable quality**: FLAC, MP3 320 kbps or MP3 128 kbps.
- **Gapless playback** between tracks, plus an adjustable **crossfade** from 0 to 10 s.
- **5-band equalizer** (60 Hz, 230 Hz, 910 Hz, 3.6 kHz, 14 kHz) with 13 presets and a custom mode. When flat,
  the signal is left strictly untouched.
- **Lock screen and Control Center**: title, artwork, position and controls (-15 s / +30 s for podcast episodes).
- **CarPlay**: home, library and recent listens on the car screen.
- **Interruptions handled like Apple's music apps**: playback pauses when another app takes the audio (call, voice
  message, video) and resumes only if that app allows it and music was playing. Removing earbuds pauses; putting
  them back within 30 minutes resumes.
- **Resume on launch**: the last session comes back at the same position (can be turned off).
- **Resumes on its own**: music stopped by a network cut restarts at the same place when the network returns, for up to
  10 minutes, unless you pause or play something else.
- **Clear errors**: each likely problem has its own message (no network, network too weak, Wi-Fi login page, Deezer down,
  track refused, damaged file, storage full…), with the error code when there is one.
- **Weak networks**: after a cut (Wi-Fi to mobile data, busy server), the stream resumes where it stopped, with several
  tries before giving up on a track.
- **Sleep timer**: 10, 15, 30, 45 or 60 minutes, or the end of the current track, with a gentle fade out. When the time is up,
  the current track plays to its end first (a podcast episode stops right away).

### Player

- **Full player**: rises from the bottom of the screen and follows the finger when pulled down to close; swipe the
  artwork to change track. Synced lyrics (Deezer, plus LRCLIB, often synced, and Genius, plain text, as optional sources in the
  order you choose, online only; long press the lyrics button to switch a track between Deezer, LRCLIB and Genius)
  with three dots that light up one by one until the singing resumes, track credits, sharing, blurred background taken from
  the cover. Lyrics and the queue open like Apple Music: the artwork glides into the header thumbnail and the title rises
  with it.
- **Flow your way**: "Dislike" skips the track and tells Deezer not to suggest it again (long press: its artist).
  "Customize Flow" picks the styles Flow plays and lists what you refused, to undo it.
  All of it is saved on your Deezer account, so it also applies in the official app.
- **Queue like Apple Music**: tracks already played ("History") sit above "Up Next" and show when scrolling up (can be
  hidden: "History in the queue" setting), and the number of tracks left comes with their total length and where they
  come from (album, playlist, Flow, mix…). Tap a track to play it, long press to move it, swipe left to remove it.
- **Mini player**: swipe sideways to change track (iOS's own paged scrolling, like in the full player), tap to open the full
  player; its progress bar can be hidden.
- **Track menu like Apple Music** (long press): a row of buttons on top, then the list. Buttons, order, separators and
  hidden actions are all yours to choose (Settings → Appearance → Track menu). "Play from here" keeps the current track
  playing, then continues the album or playlist from the chosen one.
- **Full-width artwork** option for the full player, in two heights: **Whole** (the square artwork, extended by its
  blurred reflection) or **Tall** (down to the title, cropped at the sides). The background blur is adjustable, and an
  optional **auto crop** keeps the subject of a tall artwork in frame (found by iOS on the device, nothing is sent).
  Its background stays, blurred and darkened, when lyrics or the queue are open.
- **Long press on the artwork**: saves it to Photos (option in Settings → Appearance, off by default).
- **LRCLIB offset**: moves its lyrics earlier or later, by 0.1 s (Settings → Lyrics sources, shown when LRCLIB is on).
- **Lyrics as an image**: pick up to 6 lines and share them as a card (Messages, Instagram, Photos…).

### Podcasts

An option, **off by default** (Settings): while it is off, nothing about podcasts is requested from Deezer.

- **Where they show**: search, home rows, and a Podcasts row in the Library (episodes in progress, latest episodes of the
  podcasts you follow, followed podcasts).
- **Same position everywhere**: where you stopped in an episode is kept on your Deezer account and shared between your
  iPhone, PC and Mac; the most recent one wins.
- **Podcast page**: cover, description, follow button, episodes from newest to oldest; it can be pinned to Home and its
  link copied.
- **Episodes resume where you stopped**, even far into a long one without downloading what comes before. They can be
  marked as played, and progress is kept for each profile.
- **-15 s / +30 s buttons**, in the player and on the lock screen.
- **Playback speed**: from 0.75× to 2×, the voice keeps its natural pitch. Remembered from one episode to the next; music
  always plays at normal speed.
- **Episode downloads**: a button on every episode, then it plays without a network. The ads the app knows how to skip are
  not saved in the file.
- **No inserted ads** with several hosts (Megaphone, Audiomeans, Simplecast): the ads added by the host are skipped, so the
  length and position only count the episode. If that fails, the episode plays as published.

### Offline

- **Downloads**: single tracks, albums, playlists, liked tracks and podcast episodes, with their own download quality setting.
- **Background downloads**: they keep going when the app is closed; iOS hands the finished files back on the next
  launch.
- **Network-aware queue**: without a connection, downloads wait instead of failing, and restart when the network
  comes back. Failed items are listed and can be cleared.
- **Collections kept in sync**: at launch, downloaded playlists and albums pick up the tracks added on Deezer and
  drop the removed ones. A track downloaded on its own stays even if it leaves those collections.
- **Full offline playback**: artwork and lyrics are stored with the tracks, so the player looks the same without a
  network. The saved artwork is used on online pages too.
- **Offline listens**: listens made without a network are kept and reported to Deezer later, with their real time.
- **Downloads page**: downloads in progress first, then failures, in the order they were requested.
- **Downloaded tracks** are marked with a check before their title, in the theme color or in Deezer's green ("Green
  check" setting).
- **Download quality updates**: tracks downloaded in another quality can be updated (a different quality only, never
  above FLAC), and a failed update can be retried.
- **Removing a download** always asks first.

### Browsing

- **Home**: Flow, liked tracks, pinned playlists, albums and artists, then Deezer's recommendations grouped by
  category (recently played, new releases, mixes, "Mixes inspired by"…), each one can be toggled and reordered; what is
  hidden is not requested. Flow appears in "Recently played" at the same place as on Deezer's website. Genre cards open
  their own page. The top of Home can be small tiles or large covers, 2, 3 or 4 per row.
- **Search**: results as you type, a featured artist with their latest release, tracks, albums, playlists and
  artists; search history. Tolerant matching: accents, punctuation and small typos are ignored, and the most followed
  artist wins among close names ("booskap" finds Booska-P). A track played from the results is followed by its mix
  (similar tracks). Recent searches show again at once, and a pasted Deezer link, short links included, opens what it
  points to.
- **Search in your library**: like in Apple Music, switch from "Deezer" to "Library" under the search field to look through
  your playlists, albums, artists, liked tracks, MP3s and every downloaded track. It runs on the iPhone, so it works without
  a network.
- **Identify a song**: a button in the search field listens to the music playing around you (12 s at most) and finds
  it on Deezer, ready to play, like, download or add to a playlist. Your own music pauses meanwhile. Also available as
  an app icon shortcut. A song that is not on Deezer, or no longer available there, can be saved to Photos as an image
  with its title, artist and the date. Uses Shazam's service, unofficially; humming is not supported.
- **Library**: playlists, favorite albums and artists, your MP3s, podcasts (when turned on), downloads and stats.
- **Playlist, album and mix pages**: an action bar under the header (heart for albums, search in the list, copy
  link, download with the space it will take, shuffle); pin, select and sort folded behind "…". A heart on every
  track (removing a liked track asks first); albums show their release date, track numbers and split their discs
  (Disc 1, Disc 2…), and their artists' names open their pages. A page that fails to load has a "Try again" button.
- **Artist pages**: a large edge-to-edge photo with the name on it, a heart to follow, popular tracks, latest
  release, the artist's own discography (tap its title to see it all in a list), a separate "Appears on" row for albums where they are featured (other
  artists' compilations are left out), similar artists.
- **Unreleased tracks**: shown greyed out with their release date, playable once they are out.
- **Official stats**: Deezer's monthly recap (listening time, tracks, artists, genres),
  My Deezer Year (listening time, #1 artist, rankings, rhythm, genres), and the latest listens from Deezer's history.
  A bubble under your profile photo announces a new monthly recap until you open it (one small request a day at
  most, from the 1st to the 10th, until it's out).
- **Stats since the beginning**: every listen Deezer has kept, not just this year. The app requests your data file
  from Deezer, fetches it once it is ready (several days) or imports the one received by email, then works everything
  out on the iPhone: listening time, average per day, rankings of artists, tracks and albums (by time or by listens),
  record day and longest streak, for one year or all, with charts by year, month, day, hour and weekday. The IP
  addresses in the file are never kept.
- **Explicit content**: an option (off by default) shows an "E" on explicit tracks, like in Deezer.
- **AI-generated music**: Deezer's own filter, on or off from the settings. It is saved on your Deezer account.
- **Family accounts**: profile picker at launch ("Who's listening?") and profile switching in settings, where
  the family and the subscription are shown.

### Playlists and MP3s

- **Your playlists**: create one from the Library, add any track from its long press ("Add to a playlist", with
  "New playlist" right there), rename your own playlists, or delete them after confirmation.
  **Rearrange their tracks** ("…", sort menu): drag with the handles, "OK" saves the new order on Deezer, so it shows on
  every device, and puts the page back in its original order if it was sorted. If Deezer refuses, the previous order comes back.
- **Select several tracks** ("…", then the list icon): play next, add to a playlist, download, like, or remove from
  your playlist or liked tracks, all at once. "All" picks the whole page, or only the search results. In a mixed
  selection, download and like only do what is missing; when every track is already downloaded or liked, the button
  removes instead, after asking. While you select, the actions take the place of the tabs and the mini player, in a
  similar bar (without their names if you hide the tab names in Settings).
- **Your own MP3s**: upload an MP3 to your Deezer account from the app, trim its start and end (drag the playhead
  to listen from any point), edit its title, artist and album, and add a cover. The upload shows its progress and can be
  stopped.

### Personalization

- **Language**: French, English, Spanish, switched without restarting the app. Home rows, subtitles, credits and errors
  follow the language too.
- **Appearance**: dark, light or system mode; ten themes, each with its own background, the same as on Windows and Mac;
  four app icons.
- **Tab bar** (iOS 26.1 and later): the iOS bar, with the mini player inside it; it shrinks while scrolling when
  something is playing. Tab names can be hidden. On iOS 27, search sits with Home and Library like Apple Music, or
  apart on the right ("Search apart" setting).
- **Settings** grouped by where they act: theme and icon, navigation, player.
- **App icon shortcuts** (touch and hold the icon): Flow, liked tracks, the last playlist played, search, downloads,
  identify a song. Up to 4, in the order you choose (Settings → Appearance).
- **Custom playlist covers**, cropped inside the app; on your own playlists they are sent to Deezer too (and can be
  reset, or chosen when creating the playlist).
- **Renamable liked tracks** (on the phone only).
- **Page headers**: each main page shows its name with your profile picture, which opens the settings.
- **Update notice**: when the app opens, a window shows the new version and what changed, with a button that downloads its
  IPA; "Later" brings it back 5 days later. The automatic check can be turned off, and "Check for updates" is in Settings.
- **Storage in settings**: space used by downloads and by saved covers, with a limit to choose for the covers (80, 150, 250
  or 500 MB) and a confirmation before erasing them.

### Under the hood

- **Listens reported to Deezer** like the official app (history, stats, "My Deezer Month"): a listen counts after
  30 s, or 90 % of a shorter track. Each listen carries the album, playlist, artist, Flow or mix it was started from,
  so Deezer's "Recently played" follows what is played in the app.
- **Cover repair**: when Deezer keeps the address of a deleted image, the album's current cover is found and
  remembered.
- **Local copy** of home and library: shown instantly at launch, then refreshed.
- **Light on data**: the app asks Deezer only for what it shows. An album page is about 8 times lighter than Deezer's full
  page, an artist page 3 times, a search half.
- **Native iOS lists** for track pages, downloads, lyrics and the queue: smooth scrolling even in playlists of
  thousands of tracks.

---

## 🔑 Sign-in and account

Two ways to sign in, both from the first screen:

- **With Deezer's website** (recommended): the regular Deezer sign-in page opens inside the app. Once you are
  signed in, the app keeps only the session cookie (`arl`) and closes the page. The page runs in a private,
  in-memory browser: no cookie, cache or file from it stays on the phone.
- **With an `arl` cookie**: paste the value of the `arl` cookie from a browser where you are signed in to
  deezer.com.

The `arl` cookie gives full access to the account, like a password: never share it. The app stores it in the iOS
keychain, on this device only.

**What the account changes:**

- **Quality**: the app asks for the chosen quality and steps down when the account isn't entitled to it. FLAC needs
  a subscription that includes lossless; otherwise MP3 320 kbps, then MP3 128 kbps, are used.
- **Actual quality** is shown in the player, as delivered by Deezer, not as requested.
- **Family accounts**: after signing in, the app asks which profile is listening; the choice is remembered.

---

## 🔐 Privacy

- **No tracking, no analytics, no ads.** The app talks to Deezer's own servers, plus lrclib.net and genius.com (title and
  artist only) if you turn on these optional lyrics sources, off by default, or pick one for a track,
  the podcast's own host when an episode is played or downloaded, and shazam.com when you identify a song: the
  recording stays on the phone, only its acoustic fingerprint is sent (no account, cookie, location, time or device details), 3 times at most per listen. The microphone
  is only on while that window listens. The update check asks GitHub for the latest release, nothing more: once when the
  app starts (it can be turned off in Settings), or when you tap "Check for updates" (once a minute at most).
- **The only usage data sent to Deezer is listen reports** (which track, how long it was played, in which format,
  and when). They are what feeds your Deezer history and your official monthly and yearly stats.
- **Everything else is either content or your own actions**: requests needed to show the catalog, search and your
  library, plus what you explicitly do (liking a track, adding it to a playlist…).
- **Stays on the phone**: search history, pinned items, custom covers, the liked tracks name, settings, the cached
  home and library, and downloads. The Deezer session is kept in the iOS keychain.

### Logout and uninstall

- **Logging out** (Settings → Log out) erases everything tied to the account from the phone: the session, its
  cookies and keychain entry, the cached home, library and pages, search history, pinned items, the last session to
  resume, custom covers, the liked tracks name, and all offline downloads (downloads in progress are stopped).
- **Deleting the app**: iOS removes all of its files, settings and downloads, but keeps keychain items. To make
  sure nothing survives, the app checks on launch whether its data folder exists: if it doesn't (first launch after
  an install), any Deezer session left in the keychain by a deleted install is erased. A reinstall therefore always
  starts logged out, while regular app updates keep you logged in.

---

## 🧱 Architecture

The app is split into two parts that stay separate.

```
┌─── iOS app (Swift) ────────────────────────────────────────────────────────┐
│  SwiftUI screens       Player (@Observable)      CarPlay      Lock screen  │
│                                                                            │
│              calls and events            audio session, AVAudioEngine      │
└──────────────────────┬───────────────────────────┬─────────────────────────┘
                       │ UniFFI                    │ dz_render (C, real time)
┌─── Engine (Rust) ────┴───────────────────────────┴─────────────────────────┐
│  dz-ffi           bridge to Swift: calls, data, events                     │
│  dz-core          player, play queue, listens                              │
│  dz-api           Deezer: catalog, search, library, stats                  │
│  dz-offline       downloads                                                │
│  dz-stream        audio streams, resumed after a cut                       │
│  dz-decrypt       decryption                                               │
│  dz-audio         decoding, mixing, equalizer, output                      │
└────────────────────────────────────────────────────────────────────────────┘
```

**The engine, in Rust**, does all the business work: it talks to Deezer (catalog, search, library, listens, stats),
owns the play queue, preloads the next track, downloads, decodes and mixes audio. It is built as a static library
for `aarch64-apple-ios`, fully optimized (`lto = "fat"`, `panic = "abort"`).

**The app, in Swift**, handles everything specific to iOS: screens, the audio session, the lock screen, CarPlay and
the keychain. A single observable object, `Player`, connects both sides: it calls the engine, keeps the displayed
state and publishes it to the screens.

**The bridge** is generated by UniFFI: `scripts/build-core.sh` produces the Swift bindings and a
`DeezerLiteCore.xcframework` from the library. Calls are asynchronous on the Swift side (`async`/`await`) and never
block the UI.

**Where things are:**

| Folder | Contents |
|---|---|
| `crates/` | The Rust engine, one crate per line of the box above, plus the UniFFI generator |
| `ios/DeezerLite/` | The Swift app: `UI`, `Core`, `Audio`, `Images`, `CarPlay`, `App` |
| `ios/project.yml` | The Xcode project, described as text; the `.xcodeproj` is generated and not versioned |
| `scripts/` | Build scripts |
| `.github/workflows/` | The automatic build on GitHub |
| `docs/` | Audio checks to run on a real iPhone (in French) |

---

## 🔊 Audio pipeline

```
network ─▶ dz-stream ─▶ decoding (Symphonia) ─▶ resampling ─▶ crossfade / mixing
                                                                     │
                                       lock-free ring buffer (~500 ms)
                                                                     │
           AVAudioEngine ◀── dz_render ◀── volume · equalizer · limiter
```

- **Decoding** runs on a dedicated thread with Symphonia (FLAC, MP3, AAC…). The next track is prepared ahead of
  time for gapless playback.
- **Ring buffer**: `rtrb` (single producer, single consumer), about half a second between decoding and output.
- **Output**: an `AVAudioSourceNode` calls the C function `dz_render` on iOS's real-time thread. This path never
  allocates memory, never takes a lock and never waits: if audio is missing, it outputs silence.
- **Rendering**: volume, equalizer (biquad filters) and a soft limiter that only kicks in when gain exceeds 1.
- **No clicks**: 5 ms fades on pause and resume, and before the buffer is cleared on a seek or a track change.
- **Power saving**: iOS's audio engine is suspended while paused, then fully stopped after a minute. During playback,
  the decoding thread only wakes up 4 times per second when the buffer is full (10 times for a podcast played faster
  than normal). Requested hardware buffer: 46 ms.

---

## 🛠 Building the IPA

> ⚠️ **For everyday use, prefer the [latest release](https://github.com/Hippxrr/DeezerLite/releases/latest).** A build from
> `main` contains work in progress: it can have bugs, or features that are not finished.

Two ways, same result: an unsigned IPA, to [install](#-install) with a sideloading tool.

| | On GitHub | On a Mac |
|---|---|---|
| **You need** | A GitHub account | An Apple silicon Mac with Xcode 27 |
| **Time** | About 5 minutes | Several minutes the first time, much faster afterwards |
| **Good for** | Trying the newest code, even without a Mac | Changing the code |

**Xcode 27 is required** (iOS 27 SDK): the code uses functions that Xcode 26 does not know. The app itself still runs on
iOS 17 and later.

### On GitHub, without a Mac

Each push to `main` (except those marked `[skip ci]`) builds the IPA with [`ios.yml`](.github/workflows/ios.yml), on one of
GitHub's Macs.

**The latest build**: open [Actions](https://github.com/Hippxrr/DeezerLite/actions/workflows/ios.yml), pick the latest run
with a green check, and download `DeezerLite-x.x.x-ipa` under **Artifacts**. GitHub asks you to be signed in, keeps the
file for 7 days and delivers it as a ZIP: unzip it to get the IPA.

**Your own build**:

1. Fork the repository, then open the **Actions** tab of your fork and enable workflows.
2. Pick **iOS (IPA non signée)**, then **Run workflow**.
3. When the run is green, open it and download the IPA under **Artifacts**.

No secret or setting is needed (`DISCORD_WEBHOOK` is optional: it only posts the result to a Discord channel).

### On a Mac

Everything below happens in the **Terminal** app (Applications → Utilities → Terminal). Run the commands one at a time and
wait for each one to finish.

#### 1. What you need

- A Mac with **Apple silicon** (M1 or later) and **macOS Tahoe 26.6 or later**, as required by Xcode 27.
- About **20 GB of free space** (Xcode, Rust and the build files).

#### 2. One-time setup

**Xcode 27.** Install it from the App Store, open it once, accept the license and let it install its components, the iOS
platform included. Then point the command-line tools to it:

```bash
sudo xcode-select -s /Applications/Xcode.app
sudo xcodebuild -license accept
```

**Homebrew** (package manager for the Mac). Follow the one-line install from [brew.sh](https://brew.sh), then close
and reopen the Terminal.

**XcodeGen** (creates the Xcode project from `ios/project.yml`):

```bash
brew install xcodegen
```

**Rust.** Accept the default options:

```bash
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
```

Close and reopen the Terminal, then add the iPhone target:

```bash
rustup target add aarch64-apple-ios
```

**The code**, in your home folder:

```bash
cd ~
git clone https://github.com/Hippxrr/DeezerLite.git
```

Without git: on the repository page, click **Code** → **Download ZIP**, unzip it, rename the folder from `DeezerLite-main`
to `DeezerLite` and move it to your home folder.

#### 3. Build

```bash
cd ~/DeezerLite
bash scripts/build-ipa.sh
```

The script checks that Xcode, Rust, the iPhone target and XcodeGen are installed, then runs four steps: Rust engine, Xcode
project, app, IPA. Its messages are in French. It ends with:

```
✅ build/DeezerLite-x.x.x.ipa
```

The IPA is in `~/DeezerLite/build/` (in Finder: Go → Home → `DeezerLite` → `build`).

**To update later**: run `git pull` in the folder (or download the ZIP again and replace the folder), then run the script
again.

<details>
<summary>What the script does, step by step</summary>

```bash
# 1. Rust engine -> XCFramework + generated Swift
bash scripts/build-core.sh

# 2. Xcode project
xcodegen generate --spec ios/project.yml

# 3. App, without signing
xcodebuild -project ios/DeezerLite.xcodeproj -scheme DeezerLite -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  GIT_COMMIT="$(git describe --always --dirty --exclude '*')" build

# 4. IPA: ad hoc signature with the entitlements, then zip
rm -rf build/ipa
mkdir -p build/ipa/Payload
cp -R build/dd/Build/Products/Release-iphoneos/DeezerLite.app build/ipa/Payload/
codesign --force --sign - --entitlements ios/DeezerLite/App/DeezerLite.entitlements build/ipa/Payload/DeezerLite.app
(cd build/ipa && zip -qry ../DeezerLite-x.x.x.ipa Payload)
```

The ad hoc signature only writes the CarPlay entitlement into the app, so that the sideloading tool can keep it. It does
not replace the real signature.

</details>

### If something goes wrong

| Message | Fix |
|---|---|
| `Xcode introuvable` or `xcode-select: error` | Xcode is not installed or not selected: run the two `sudo` commands of the Xcode step again |
| `Rust introuvable` or `rustup: command not found` | Install Rust, then close and reopen the Terminal |
| `Cible iPhone absente` | Run `rustup target add aarch64-apple-ios` |
| `XcodeGen introuvable` | Run `brew install xcodegen` |
| `iOS … is not installed` | Open Xcode → Settings → Components and install the iOS platform, then build again |
| `has no member 'didBecomeInactiveNotification'` | Xcode is older than 27: update it |
| `Échec de la compilation` | The `error:` lines below it say why; the full log is in `build/xcodebuild.log` |

### Versioning

The version is **2.7.1**, written in two places that must stay the same: `MARKETING_VERSION` in `ios/project.yml` (builds on
a Mac) and `APP_VERSION` in `.github/workflows/ios.yml` (builds on GitHub).

Pushing an annotated `vX.Y.Z` tag that matches the version builds the IPA, then publishes it as a release with the tag's message
as its notes (`git tag -a vX.Y.Z --cleanup=verbatim -F notes.txt`). A regular push never publishes anything.

It only changes with a new release, so an IPA built from `main` can carry the same version as the latest release with newer
code. The line at the bottom of the app's settings tells them apart:

```
Deezer Lite 2.7.1 (245 · bd09de9)
```

- `245` is the number of the GitHub run. It starts again from 1 in a fork, and is always 1 for a build made on a Mac.
- `bd09de9` is the **commit** the app was built from: same commit, same code, wherever it was built. It ends with `-dirty` if the
  code was modified on the Mac before building, and is missing when the code was downloaded as a ZIP.

---

## 🤝 Contributing

- **Report a bug**: open an [issue](https://github.com/Hippxrr/DeezerLite/issues) with the iPhone model, the iOS version, the
  version line at the bottom of the app's settings, what you did and what happened.
- **Never post your `arl` cookie**, nor a screenshot that shows it: anyone who has it can use your account.
- **Reading the code**: names are in English, comments are in French and explain why things are done that way.

---

## 🙏 Credits

- [OpenDeezer](https://github.com/Cycl0o0/OpenDeezer) (AGPL-3.0): the `dz-decrypt` crate is based on this project,
  then reworked for Deezer Lite.
- [shazamio-core](https://github.com/shazamio/shazamio-core) (MIT, Copyright (c) 2024 dotX12), based on
  [SongRec](https://github.com/marin-m/SongRec) (GPL-3.0): the audio fingerprint used to identify a song.

---

## ⚠️ Disclaimer

Deezer Lite is an independent, personal project. It is not affiliated with, endorsed by or supported by Deezer SA.
"Deezer" and the Deezer logo are trademarks of Deezer SA. The app requires your own Deezer account, and using it
remains subject to Deezer's terms of use. This software is provided as is, without warranty of any kind.

---

## 📄 License

AGPL-3.0, see [LICENSE](LICENSE).
