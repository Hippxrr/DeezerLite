# 🎧 Deezer Lite · iOS

![Version](https://img.shields.io/badge/version-2.6.8-a238ff)
![iOS](https://img.shields.io/badge/iOS-17%2B-black?logo=apple)
![Swift](https://img.shields.io/badge/SwiftUI-native-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/engine-Rust-B7410E?logo=rust&logoColor=white)
![License](https://img.shields.io/badge/license-AGPL--3.0-blue)

A lightweight, native Deezer client for iPhone: a **SwiftUI** interface on top of a **Rust** engine that handles
networking, the play queue and audio.

> 💬 **Contact**: on Discord, `@chippooo.` (on request).
>
> 🤖 **Vibe-coded project**: largely written with AI, and tested step by step on a real iPhone.
>
> ⚠️ **Unofficial app**, not affiliated with Deezer: see the [Disclaimer](#%EF%B8%8F-disclaimer).

**At a glance**

- 📱 **Runs on**: iPhone with iOS 17 or later (portrait). Liquid Glass on iOS 26, and the mini player inside the iOS tab bar on iOS 26.1+.
- 🎵 **Needs**: a Deezer account. FLAC requires a subscription that includes lossless.
- 🛠 **Built with**: a Mac and Xcode, one command (`bash scripts/build-ipa.sh`), producing an unsigned IPA.
- 📲 **Installed by**: sideloading only (no App Store, no TestFlight, no source to add).

| | |
|---|---|
| Device | iPhone, iOS 17 or later |
| Display name | Deezer (on purpose, for a familiar home screen; not the official app) |
| Version | 2.6.8 |
| Bundle ID | `com.hippxrr.deezerlite` |
| UI | SwiftUI, Observation, Liquid Glass on iOS 26 |
| Engine | Rust (2021 edition), bridged to Swift with UniFFI 0.29 |
| Xcode project | Described as text with XcodeGen (`ios/project.yml`) |
| Build | On a Mac, unsigned IPA |
| License | AGPL-3.0 |

---

## Contents

1. [Features](#-features)
2. [Sign-in and account](#-sign-in-and-account)
3. [Privacy](#-privacy)
4. [Architecture](#-architecture)
5. [Audio pipeline](#-audio-pipeline)
6. [Building the IPA](#-building-the-ipa)
7. [Credits](#-credits)
8. [Disclaimer](#%EF%B8%8F-disclaimer)
9. [License](#-license)

---

## ✨ Features

### Playback

- **Selectable quality**: FLAC, MP3 320 kbps or MP3 128 kbps.
- **Gapless playback** between tracks, plus an adjustable **crossfade** from 0 to 10 s.
- **5-band equalizer** (60 Hz, 230 Hz, 910 Hz, 3.6 kHz, 14 kHz) with about fifteen presets and a custom mode. When
  flat, the signal is left strictly untouched.
- **Full player**: rises from the bottom of the screen and follows the finger when pulled down to close. Synced lyrics
  (Genius as an optional plain-text fallback, online only), track credits, sharing, blurred background taken from the
  cover. Lyrics and the queue open like Apple Music: the artwork glides into the header thumbnail and the title rises
  with it.
- **Queue like Apple Music**: tracks already played ("History") sit above "Up Next" and show when scrolling up (can be
  hidden: "History in the queue" setting), and the number of tracks left comes with their total length. Tap a track to
  play it, long press to move it, swipe left to remove it.
- **Track menu like Apple Music** (long press): a row of buttons on top, then the list. Buttons, order, separators and
  hidden actions are all yours to choose (Settings → Appearance → Track menu). "Play from here" keeps the current track
  playing, then continues the album or playlist from the chosen one.
- **Mini player**: swipe sideways to change track (the carousel follows the finger's speed and lands smoothly), tap
  to open the full player; its progress bar can be hidden.
- **Lock screen and Control Center**: title, artwork, position and controls (-15 s / +30 s for podcast episodes).
- **CarPlay**: home, library and recent listens on the car screen.
- **Interruptions handled like Apple's music apps**: playback pauses when another app takes the audio (call, voice
  message, video) and resumes only if that app allows it and music was playing. Removing earbuds pauses; putting
  them back within 30 minutes resumes.
- **Resume on launch**: the last session comes back at the same position (can be turned off).
- **Weak networks**: after a cut (Wi-Fi to mobile data, busy server), the stream resumes where it stopped, with several
  tries before giving up on a track.
- **Sleep timer**: 15, 30, 45 or 60 minutes, or the end of the current track, with a gentle fade out.
- **Full-width artwork** option for the full player, in two heights: **Whole** (the square artwork, extended by its
  blurred reflection) or **Tall** (down to the title, cropped at the sides). The background blur is adjustable, and an
  optional **auto crop** keeps the subject of a tall artwork in frame (found by iOS on the device, nothing is sent).
  Its background stays, blurred and darkened, when lyrics or the queue are open.
- **Long press on the artwork**: clean view (only the artwork, title, artist and progress bar), or saving it to Photos.
- **Lyrics as an image**: pick up to 6 lines and share them as a card (Messages, Instagram, Photos…).

### 🎙 Podcasts

An option, **off by default** (Settings): while it is off, nothing about podcasts is requested from Deezer.

- **Where they show**: search, home rows, and a Podcasts row in the Library (episodes in progress, latest episodes of the
  podcasts you follow, followed podcasts).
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

### 📥 Offline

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

- 🏠 **Home**: Flow, liked tracks, pinned playlists, albums and artists, then Deezer's recommendations grouped by
  category (recently played, new releases, mixes, "Mixes inspired by"…), each one can be toggled and reordered; what is
  hidden is not requested. Flow appears in "Recently played" at the same place as on Deezer's website. Genre cards open
  their own page. The top of Home can be a list or a grid of 2, 3 or 4 squares per row.
- 🔍 **Search**: results as you type, a featured artist with their latest release, tracks, albums, playlists and
  artists; search history. Tolerant matching: accents, punctuation and small typos are ignored, and the most followed
  artist wins among close names ("booskap" finds Booska-P). A track played from the results is followed by its mix
  (similar tracks). Recent searches show again at once, and a pasted Deezer link, short links included, opens what it
  points to.
- 🎙 **Identify a song**: a button in the search field listens to the music playing around you (12 s at most) and finds
  it on Deezer, ready to play, like, download or add to a playlist. Your own music pauses meanwhile. Also available as
  an app icon shortcut. A song that is not on Deezer can be saved to Photos as an image with its title, artist and
  the date. Uses Shazam's service, unofficially; humming is not supported.
- 📚 **Library**: playlists, favorite albums and artists, your MP3s, podcasts (when turned on), downloads and stats.
- 📄 **Playlist, album and mix pages**: an action bar under the header (heart for albums, search in the list, copy
  link, download with the space it will take, shuffle); pin, select and sort folded behind "…". A heart on every
  track (removing a liked track asks first); albums show their release date, track numbers and split their discs
  (Disc 1, Disc 2…), and their artists' names open their pages. A page that fails to load has a "Try again" button.
- ✅ **Select several tracks** ("…", then the list icon): play next, add to a playlist, download, like, or remove from your
  playlist or liked tracks, all at once. "All" picks the whole page, or only the search results. In a mixed selection, download and
  like only do what is missing; when every track is already downloaded or liked, the button removes instead, after asking.
  The actions take the place of the tabs and the mini player while you select, in
  a similar bar (without their names if you hide the tab names in Settings).
- 👆 **App icon shortcuts** (touch and hold the icon): Flow, liked tracks, the last playlist played, search, downloads,
  identify a song. Up to 4, in the order you choose (Settings → Appearance).
- 🎶 **Your playlists**: create one from the Library, add any track from its long press ("Add to a playlist", with
  "New playlist" right there), rename your own playlists, or delete them after confirmation.
  **Rearrange their tracks** ("…", sort menu): drag with the handles, "OK" saves the new order on Deezer, so it shows on
  every device, and puts the page back in its original order if it was sorted. If Deezer refuses, the previous order comes back.
- 🎤 **Artist pages**: a large edge-to-edge photo with the name on it, a heart to follow, popular tracks, latest
  release, the artist's own discography, a separate "Appears on" row for albums where they are featured (other
  artists' compilations are left out), similar artists.
- ⏳ **Unreleased tracks**: shown greyed out with their release date, playable once they are out.
- 📊 **Official stats**: Deezer's monthly recap (listening time, tracks, artists, genres) as a shareable image,
  My Deezer Year (listening time, #1 artist, rankings, rhythm, genres), and the latest listens from Deezer's history.
- 👨‍👩‍👧 **Family accounts**: profile picker at launch ("Who's listening?") and profile switching in settings, where
  the family and the subscription are shown.
- 🎙 **Your own MP3s**: upload an MP3 to your Deezer account from the app, trim its start and end (drag the playhead
  to listen from any point), edit its title, artist and album, and add a cover.

### Personalization

- 🌍 **Language**: French, English, Spanish, switched without restarting the app. Home rows, subtitles, credits and errors
  follow the language too.
- 🎨 **Appearance**: dark, light or system mode; color themes; black, OLED black, slate blue or plum background;
  four app icons.
- **Tab bar** (iOS 26.1 and later): the iOS bar, with the mini player inside it; it shrinks while scrolling when
  something is playing. Tab names can be hidden. On iOS 27, search sits with Home and Library like Apple Music, or
  apart on the right ("Search apart" setting).
- **Settings** grouped by where they act (theme and icon, tab bar, full player, mini player, downloads), with short
  labels and no long explanations.
- **Custom playlist covers**, cropped inside the app; on your own playlists they are sent to Deezer too (and can be
  reset, or chosen when creating the playlist).
- **Renamable liked tracks** (on the phone only).
- **Page headers**: each main page shows its name with your profile picture, which opens the settings.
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

- **No tracking, no analytics, no ads.** The app talks to Deezer's own servers, plus genius.com only when the
  optional Genius lyrics fallback is turned on, the podcast's own host when an episode is played or downloaded, and
  shazam.com when you identify a song: the recording stays on the phone, only its acoustic fingerprint is sent (no
  account, cookie, location, time or device details), 3 times at most per listen. The microphone is only on while that window listens.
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
┌──────────────────────────── iOS app (Swift) ─────────────────────────────┐
│  SwiftUI UI      Player (@Observable)      CarPlay      Lock screen        │
│                         │                                                  │
│                 audio session · AVAudioEngine                              │
└─────────────────────────┼───────────────────────────┬──────────────────────┘
                          │ UniFFI (calls, data)       │ dz_render (C, real-time)
┌─────────────────────────┼────────── Engine (Rust) ───┼──────────────────────┐
│  dz-ffi ── dz-core (player, queue, listens) ── dz-audio (decoding, mixing)  │
│    │            │                                     │                      │
│ dz-offline   dz-api (Deezer)                    dz-stream (streams)          │
│ (downloads)                                           │                      │
│                                               dz-decrypt (decryption)       │
└───────────────────────────────────────────────────────────────────────────┘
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
- **Power saving**: iOS's audio engine is suspended while paused, then fully stopped after a minute. During playback, the decoding thread wakes up every
  100 ms when the buffer is full. Requested hardware buffer: 46 ms.

---

## 🛠 Building the IPA

Everything below happens on a Mac, in the **Terminal** app (Applications → Utilities → Terminal). Run the commands
one at a time and wait for each one to finish.

### What you need

- A Mac with **macOS Tahoe 26.6 or later** if you want Xcode 27 (iOS 27 SDK). Xcode 26 also works on older macOS
  versions.
- About **20 GB of free space** (Xcode, Rust and the build files).
- A copy of this repository (cloned with git, or downloaded as a ZIP from GitHub).

### 1. One-time setup

**Xcode.** Install it from the App Store, open it once, accept the license and let it finish installing its
components. Then point the command-line tools to it:

```bash
sudo xcode-select -s /Applications/Xcode.app
sudo xcodebuild -license accept
```

**Homebrew** (package manager for the Mac). Follow the one-line install from [brew.sh](https://brew.sh), then close
and reopen the Terminal.

**Rust** and the iPhone target. Accept the default options, then close and reopen the Terminal:

```bash
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
rustup target add aarch64-apple-ios
```

**XcodeGen** (creates the Xcode project from `ios/project.yml`):

```bash
brew install xcodegen
```

**Get the code**, either way:

- **With git**:

  ```bash
  cd ~
  git clone https://github.com/Hippxrr/DeezerLite.git
  ```

  The code is now in the `DeezerLite` folder of your home folder.

- **As a ZIP**: on the repository page on GitHub, click **Code** → **Download ZIP**, unzip it, rename the folder to
  `DeezerLite` (GitHub names it `DeezerLite-main`) and move it to your home folder.

### 2. Build

Go into the folder:

```bash
cd ~/DeezerLite
```

To get the latest changes: run `git pull` if you cloned with git, or download the ZIP again and replace the
folder.

Then build everything with one command:

```bash
bash scripts/build-ipa.sh
```

The script first checks that Xcode, Rust, the iPhone target and XcodeGen are installed, then runs four steps: Rust
engine, Xcode project, app, IPA. The first run downloads and compiles everything and can take several minutes;
later runs are much faster. It ends with:

```
✅ build/DeezerLite-x.x.x.ipa
```

where `x.x.x` is the app version (see [Versioning](#versioning)).

The IPA is in `~/DeezerLite/build/` (in Finder: Go → Home → `DeezerLite` → `build`). If the app fails
to compile, the script prints only the `error:` lines; the full log is in `build/xcodebuild.log`.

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
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

# 4. IPA: ad hoc signature with the entitlements, then zip
mkdir -p build/ipa/Payload
cp -R build/dd/Build/Products/Release-iphoneos/DeezerLite.app build/ipa/Payload/
codesign --force --sign - --entitlements ios/DeezerLite/App/DeezerLite.entitlements build/ipa/Payload/DeezerLite.app
(cd build/ipa && zip -qry ../DeezerLite-x.x.x.ipa Payload)
```

</details>

### 3. Install

The app is installed by **sideloading only**: there is no App Store release, no TestFlight and no source or repo to
add to an install app. Take the IPA from `build/` and install it on the iPhone with a sideloading tool (Sideloadly,
AltStore…), which signs it with your own Apple ID or certificate.

The IPA only carries an ad hoc signature, so it must be signed during sideloading. CarPlay only works if the signing
profile also includes the CarPlay entitlement.

### Versioning

The app version is fixed in the code: `MARKETING_VERSION` in `ios/project.yml`, currently **2.6.8**. A build made
on the Mac always carries that version, there is nothing to choose.

### If something goes wrong

| Message | Fix |
|---|---|
| `xcode-select: error` or `xcodebuild: command not found` | Xcode is not installed or not selected: run the two `sudo` commands of the Xcode step again |
| `iOS … is not installed` | Open Xcode → Settings → Components and install the iOS platform, then build again |
| `cargo: command not found` | Close and reopen the Terminal after installing Rust |
| `error:` lines during `xcodebuild` | A compilation error in the Swift code: copy those lines |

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
