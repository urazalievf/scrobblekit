# ScrobbleKit

[![CI](https://github.com/urazalievf/scrobblekit/actions/workflows/ci.yml/badge.svg)](https://github.com/urazalievf/scrobblekit/actions/workflows/ci.yml)

A free, open-source Apple Music scrobbler for Mac and iPhone. Every play goes
to [ListenBrainz](https://listenbrainz.org), and to [Last.fm](https://www.last.fm)
if you use it.

[Download for Mac](https://github.com/urazalievf/scrobblekit/releases/latest) ·
[Join the iPhone beta](https://testflight.apple.com/join/RyrHZXcX) ·
[What it can capture](#what-it-can-and-cant-capture) ·
[Privacy](#privacy-and-credentials) · [Building](#building)

- **ScrobbleKit for Mac**: a menu bar app that follows Music.app in real time
  and, if you turn it on, catches the plays from your iPhone, iPad and CarPlay
  too.
- **ScrobbleKit for iPhone**: a companion app that catches what iOS lets it catch.
- **ScrobbleCore**: the shared Swift package (API clients, queue, matching, storage).
- **Listens widget**: a small HTML/CSS/JS embed that shows recent ListenBrainz listens.

| Mac menu bar | iPhone | Listens widget |
| :---: | :---: | :---: |
| <img src="docs/screenshots/mac-menu-bar.png" height="400" alt="The Mac menu bar window: the track playing now and when it will scrobble, All caught up with ListenBrainz and Last.fm both connected, and the five latest scrobbles with their times and which services have them, above Sync Now, Preferences and Quit."> | <img src="docs/screenshots/iphone-scrobbles.png" height="400" alt="The iPhone app's Scrobbles screen: a card saying All caught up, with ListenBrainz and Last.fm connected and a Sync button, the track playing now, this week's scrobbles counted by day, and today's scrobbles below."> | <img src="docs/screenshots/listens-widget.png" height="400" alt="The Listens widget on a web page: the track playing now at the top, then the last ten listens with each artist and how long ago it played."> |

The pictures show made-up data: the artists, tracks and accounts are invented
(see [Screenshots](#screenshots)).

## Why ScrobbleKit

- **Both services, kept apart.** Each play has its own sent flag for
  ListenBrainz and for Last.fm, so when one service is down only that one is
  retried, and the other never sees a duplicate.
- **Careful matching.** A play goes to ListenBrainz with a MusicBrainz
  recording ID only on an exact title, artist and length match; otherwise
  ListenBrainz matches it itself.
- **One play, one scrobble.** Plays the iPhone sees twice, or that another of
  your devices already sent, merge into one.
- **Your keys stay in the Keychain.** It talks only to ListenBrainz, Last.fm,
  MusicBrainz, the Cover Art Archive and Apple Music.

## Install

**Mac:** download `ScrobbleKit-mac-<version>.zip` from the
[latest release](https://github.com/urazalievf/scrobblekit/releases/latest),
unzip it and move **ScrobbleKit** to Applications. It's signed and notarized
by Apple, and needs macOS 14 or later. It sends to ListenBrainz, and to
Last.fm with a Last.fm API key you paste in once (see below).

**iPhone:** a free public beta that anyone can join:
[join on TestFlight](https://testflight.apple.com/join/RyrHZXcX). You can also
build it yourself (see [Building](#building)).

## Last.fm and API keys

Every Last.fm app talks to Last.fm with an API key, which identifies the app,
not the listener: you still log in with your own Last.fm account. Since
December 1, 2026, [making a new key needs Last.fm
Pro](https://support.last.fm/t/api-keys-will-require-pro-from-1st-december/121030),
but [logging in and scrobbling work with any
key](https://support.last.fm/t/api-update-pro-will-not-be-required-to-use-scrobbling-methods/121188),
Pro or not, and a key keeps scrobbling after its owner's Pro ends. Listeners
never need Pro to scrobble. Other API methods (loving a track, for example)
answer error 33 unless the key's owner has Pro.

What that means here:

- **A build with a key built in** (from `.env`, see [Building](#building))
  needs nothing from you: open Last.fm in the app and log in.
- **A build without one**, like the current download, asks for a key once.
  Paste the API key and shared secret: on Mac in Preferences → Accounts →
  Last.fm, on iPhone in Settings → Last.fm. A key you made before is listed
  under [your API accounts](https://www.last.fm/api/accounts); a new one is
  made at [last.fm/api/account/create](https://www.last.fm/api/account/create)
  (any application name; leave Callback URL empty). ScrobbleKit checks the
  pair with Last.fm before keeping it in the Keychain, then you log in. A
  pasted key takes the place of a built-in one.
- **ListenBrainz needs no key.** It's free, needs only the token from your
  ListenBrainz settings, and ScrobbleKit works fully with ListenBrainz alone.
- **If Last.fm refuses the key** (error 10, invalid key; 13, the shared
  secret doesn't match; 26, suspended; 33, Pro needed, which Last.fm says
  scrobbling never answers), ScrobbleKit stops sending to Last.fm, says so in
  the menu bar and on the Last.fm account screen, and keeps sending to
  ListenBrainz. Plays are kept. Once the key works again, **Check Again**
  sends what was waiting (Last.fm takes plays up to about 14 days old), or
  **Use Another Key** replaces it.

## What it can and can't capture

**Mac: every play in Music.app on that Mac.** Music posts a
`com.apple.Music.playerInfo` notification on each play, pause, stop and
track change. ScrobbleKit listens for it, with no polling. When the app starts while
something is already playing, it asks Music for the current track once
(you'll see an Automation prompt the first time).

**Mac, with "Catch plays from my other devices": your other devices too.**
Every 3 minutes while the Mac is awake, ScrobbleKit reads your Apple Music
account's Recently Played (the same list the iPhone app reads), which covers
the iPhone, iPad and CarPlay, and HomePod when it reports there. It scrobbles
what no device has sent yet. Nothing has to run on the iPhone. Times are
estimated to within a few minutes, and a song replayed between two checks
counts once. Turn it on in Preferences → General; it asks for Apple Music
access the first time.

Preferences also shows a measured figure: of the plays the Mac caught exactly
in the last 7 days, how many Apple's Recently Played also listed. That's the
honest ceiling for any Recently Played–based capture, including the iPhone
app's.

**iPhone: roughly 85–95% of plays.** iOS doesn't let apps watch Apple Music
continuously, so ScrobbleKit combines three things:

1. **While the app is open**, plays are caught in real time from the system
   music player.
2. **In the background**, iOS runs ScrobbleKit's refresh task every so often
   (it asks for every 15 minutes; iOS decides). Each run reads the last 120
   entries of Apple Music's Recently Played and scrobbles what's new.
3. **Shortcuts automations** fill the gaps. Add personal automations that run
   **Sync Scrobbles** without asking: when your headphones disconnect
   (Bluetooth), when CarPlay disconnects, and once late at night (Time of
   Day), each with **Ask Before Running** off. A listening session ends, and
   its plays go out.

Recently Played is read from the Apple Music API with library songs included.
Since August 2026 Apple leaves out plays started from your library or your
own playlists unless the request asks for them, which MusicKit's built-in
request can't do.

What gets missed: Recently Played lists each song once, so playing the same
song twice between check-ins counts once. Songs without a play date in your
library get an estimated time, worked back from the songs played after them.
There are no silent-audio tricks or private APIs, so this is the ceiling.

## When a play counts

A track is scrobbled once it has played for half its length or 4 minutes,
whichever comes first. Tracks of 30 seconds or less never count; podcasts are
skipped. Scrubbing to the end counts (Last.fm filters what it doesn't want).
Timestamps are the track's start time in Unix UTC seconds.

Last.fm gets the play as soon as it counts. For a play the Mac or the open
iPhone app watched live, ListenBrainz gets it when the track ends, with how
long you actually listened (`duration_played`) and the track's length
(`duration_ms`). If the track never ends as far as the app can tell (it quit,
or iOS suspended it), ListenBrainz gets the play a couple of minutes after
the track would have ended, without a played time.

## Both services, tracked separately

Each play is stored once with a separate sent flag per service. If Last.fm
accepts it and ListenBrainz is down, only ListenBrainz is retried. Retries
back off: 30 s, 2 min, 10 min, 1 h, 6 h, then daily, and give up after 10
attempts (you can retry by hand). ListenBrainz's rate-limit wait is honoured.
If Last.fm refuses the API key (error 10, 13, 26 or 33), Last.fm sending stops
and the app says so prominently. ListenBrainz keeps working.

## MusicBrainz matching

Before a play is sent to ListenBrainz, ScrobbleKit looks up the MusicBrainz
recording. It is deliberately strict, because a wrong recording ID is worse
than none (ListenBrainz trusts a submitted ID over its own matching):

- It fetches 25 candidates for `artist + title`, using the album to rank them.
- It accepts only an exact title and artist match (ignoring case, accents
  and curly quotes) whose length is within 10 seconds of the track.
- Otherwise it sends no ID and lets ListenBrainz match the listen itself.

Results are cached: matches forever, misses for 7 days. Requests carry an
identifying User-Agent and are limited to one per second.

## Duplicates and other devices

Plays are deduplicated by artist, title and the **minute** they started. If
the iPhone sees a play through both the foreground monitor and Recently
Played, or iCloud brings back old plays, they merge into one record.

The tradeoff: two reports of the same play whose start times fall on either
side of a minute boundary are kept as two plays. Matching on a wider window
would merge genuine back-to-back repeats instead. ScrobbleKit picks the
mistake that's easier to spot and delete (swipe a row to remove it).

**Plays another device already sent.** Recently Played covers every device on
your Apple ID and doesn't say which device played what. Before storing a
play found there, ScrobbleKit checks it against the plays this device caught
live and, with ListenBrainz connected, your ListenBrainz history:

- A play with a date in your library matches the same track within 15
  minutes of that date.
- A play without a date only has an estimated time. All that's certain is
  that Apple listed it after the previous check, and Apple can list plays
  hours late, so it matches the same track anywhere from 2 hours before the
  previous check until now.
- Listens this device sent from earlier Recently Played checks don't count
  as "another device", so a song you replay later isn't mistaken for its own
  earlier play.

The cost: replaying a song on a device that doesn't scrobble (a HomePod)
within that span of scrobbling it elsewhere counts once. On iPhone the
ListenBrainz part of the check is the **Ignore other devices** switch (on by
default); on the Mac it's always on with "Catch plays from my other devices".

## Scrobbles by day, and Last.fm-style charts

**Scrobbles** (the first tab on iPhone, a Preferences tab on the Mac) shows a
week at a time: each day with its number of plays, and the chosen day's
plays below with their times and whether each service has them. Arrows (or
a swipe on iPhone) move a week back or forward. The Mac menu shows today's
count.

**Charts** shows one period at a time: **Day**, **Week**, **Month**, **Year**
or **All Time**. It gives the number of scrobbles, a per-day average and the
busiest hour, day or month, a bar chart of when you listened, and your top
five artists, albums or tracks. Day, week and month are counted from your
plays, current to the minute. Year and all time come from ListenBrainz's
statistics when it's connected (they update about once a day), otherwise
from the device's own scrobbles.

## Ask Siri

Both apps add these to Siri, Spotlight and Shortcuts:

- "What did I listen to in ScrobbleKit" (any day: today if you don't say)
- "My top artists in ScrobbleKit" / "Top artists this month in ScrobbleKit"
- "My top tracks in ScrobbleKit"
- "Love this song in ScrobbleKit": loves what's playing on Last.fm, and on
  ListenBrainz when the track has a MusicBrainz match
- "Sync scrobbles in ScrobbleKit"

Answers come from ListenBrainz when it's connected (every device that
scrobbles there) and from the device's own scrobbles otherwise. Long periods
use ListenBrainz's statistics, which update about once a day.

## Privacy and credentials

The full policy is in [PRIVACY.md](PRIVACY.md).

- The Last.fm session key, your own Last.fm API key and shared secret, and
  the ListenBrainz token are stored in the Keychain, never in files.
- A build can also carry a Last.fm API key and shared secret from a
  git-ignored `.env` file, copied into the app at build time (like every
  Last.fm client app, the built app then contains them).
- ScrobbleKit talks only to ListenBrainz, Last.fm, MusicBrainz, the Cover Art
  Archive and Apple Music (for Recently Played, through MusicKit).

## Building

Requirements: macOS 14+ and iOS 17+ to run; Xcode 16 or later to build (the
project uses Xcode 16's folder-synchronized groups); an Apple Developer
account.

1. Clone the repository.
2. Optional, to build a Last.fm key into the app: `cp .env.example .env`,
   then fill in `LASTFM_API_KEY` and `LASTFM_SHARED_SECRET` from
   [your Last.fm API account](https://www.last.fm/api/accounts). With a key
   built in, people just log in to Last.fm. Making a new key needs Last.fm
   Pro, and it keeps scrobbling after Pro ends (see above). Without a key,
   each user pastes one into the app to use Last.fm.
3. Open `Apps/ScrobbleKit.xcodeproj`. The targets are signed with the
   author's team; change **Signing & Capabilities → Team** to yours, and the
   bundle identifiers if needed.
4. In the Apple Developer portal, enable the **MusicKit** app service for
   both apps' identifiers (the iPhone app reads Recently Played; the Mac app
   does when "Catch plays from my other devices" is on).
5. Run **ScrobbleKitMac** or **ScrobbleKitiOS**.

Then, on Mac: click the waveform in the menu bar → **Connect an Account…**
(or Preferences → Accounts) → ListenBrainz, and paste your token from
[listenbrainz.org/settings](https://listenbrainz.org/settings/). For Last.fm,
choose Last.fm there, paste your API key and shared secret, and log in:
Last.fm opens in a secure window and returns to the app. Turn on **Catch
plays from my other devices** if you want your iPhone's plays caught from the
Mac. On iPhone: onboarding asks where plays should go and connects
ListenBrainz or Last.fm the same way (later, in Settings → Accounts); then
add the Sync Scrobbles automations in Shortcuts.

### Releasing

`scripts/release-mac.sh` builds the Mac app for direct download: Developer ID
signing, Apple notarization, stapling and a zip. `scripts/release-ios.sh`
archives the iPhone app and uploads it to App Store Connect for TestFlight
(`DESTINATION=export` writes the `.ipa` instead). Both read an App Store
Connect API key from `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID`; the
comments at the top of each script list the certificates and profiles they
expect.

### Tests

```sh
swift test
```

The shared package is tested headless: signatures, API clients against
canned responses, the playback rules, Recently Played reading and diffing,
dedup and the other-devices check, retry, the queue and statistics. The apps
are build-checked in CI.

### Screenshots

The pictures at the top come from debug builds run as a preview: an
in-memory database and Keychain, made-up accounts, four weeks of plays by
invented artists, and nothing sent to Last.fm or ListenBrainz. The preview
never reads the Keychain or the plays saved on the device. Release builds
leave all of it out.

- **Mac:** start the Debug build of ScrobbleKitMac with `open -g -n --stdout
  <log file> ScrobbleKit.app --args -ScrobbleKitPreview YES
  -ScrobbleKitSamplePlays YES -ScrobbleKitPreviewListenBrainz example-listener
  -ScrobbleKitPreviewLastFM example-listener -ScrobbleKitPreviewMenu YES
  -ScrobbleKitSnapshot mac-menu-bar`. It shows the menu bar window's view in
  a panel of its own (an app can't open its own menu bar window), saves it as
  a PNG in its temporary folder, prints where, and quits. With `-g` the panel
  stays behind your windows. For Preferences, leave out the last two options
  and take the picture with `screencapture -x -o -l<window id>`: the app's own
  picture shows the selected row of an inactive window as a black box. Add
  `-ScrobbleKitPreviewDark YES` for dark mode.
- **iPhone:** launch the Debug build in the Simulator with the same first
  four arguments and `-onboardingComplete YES`, then take the picture with
  `xcrun simctl io booted screenshot`. The picture at the top also uses
  `-AppleLocale en_US@fw=mon`, so that the week starts on Monday.
- **Listens widget:** open `Web/listens-widget/sample.html` (see
  [Listens widget](#listens-widget)).

## Listens widget

`Web/listens-widget/` is a framework-free embed. Copy `listens.css` and
`listens.js` next to your page and add:

```html
<section class="lb-widget" data-user="your-listenbrainz-name"></section>
<link rel="stylesheet" href="listens.css">
<script src="listens.js" defer></script>
```

It shows what's playing now and the last 10 listens with cover art, caches
results for 60 seconds, shows the last saved listens if ListenBrainz is
unreachable, and refreshes every 60 seconds while the tab is visible.

To see it without a ListenBrainz account, open `sample.html` in a browser:
`sample-listens.js` answers the widget's requests with made-up listens, and
nothing is fetched.

## Not included

Microphone listening, Spotify / YouTube Music / Tidal (Spotify scrobbles to
Last.fm by itself, and [Web Scrobbler](https://webscrobbler.com) covers web
players), social features, multiple users, Apple Watch and iPad layouts.

## Sponsor

The code and the TestFlight beta are free. If ScrobbleKit is useful to you,
you can back my work through
[GitHub Sponsors](https://github.com/sponsors/urazalievf) or
[Patreon](https://www.patreon.com/furazaliev). Backing it is a thank-you: it
doesn't unlock anything, and the beta is open to everyone either way.

## License

MIT. See [LICENSE](LICENSE).

**No warranty, no support.** This is a personal project, shared as is. Issues
and pull requests may go unanswered.
