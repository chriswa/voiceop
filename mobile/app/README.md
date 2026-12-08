# Voice Operator for iPhone

Hands-free, speech for the user, and "Operator, dictate …" for the Action
button, straight to Voice Operator on the Mac over Tailscale (2026-12-07).
Built on the SDK in `sdk/VoiceOperatorKit`, the same engine Spaceterm's app uses.

## Setting up

1. `./install.sh` builds it and installs it on the one reachable iPhone with
   Spaceterm on it (or the device named). Needs `Local.xcconfig` beside it
   (`DEVELOPMENT_TEAM`, `PRODUCT_BUNDLE_IDENTIFIER`; not committed) and xcodegen.
2. On the Mac, Voice Operator's menu → **Pair a Phone…** shows a QR code of a
   `voiceoperator://pair?…` link (and copies it). Point the iPhone's Camera at
   it and tap the link: the app opens and remembers the Mac.
3. The Tailscale app must be on, on both. Voice Operator listens on the Mac's
   Tailscale address only (port 7395); the macOS firewall has to allow it
   incoming connections.

## How it works

- **Two connections**, each Voice Operator's hands-free protocol after a token
  line (`PhoneLink` on the Mac): the *stream* (hands-free's audio, as
  Operator's own source, client `operator`) and the *speaker* (speech for the
  user, client `voiceoperator`; it also answers `info` for the screen).
- **Where speech goes** is Voice Operator's (`UserWhereabouts`): the last place
  the user talked from. Hands-free on here, or words heard here, make it the
  phone; a Fn dictation or typing to Control at the Mac makes it the Mac.
- **Staying awake** follows hands-free: while it is on, the speaker keeps the
  engine up, so the app runs in the background and speech reaches it with the
  phone locked. With hands-free off, speech for the user plays on the Mac.
- **Hands-free** starts from the button, from Siri ("Hey Siri, Voice Operator"), or from `voiceoperator://hands-free` (Spaceterm's
  button, later). iOS opens no microphone from the background, so each brings
  the app to the front. Opening the app by hand never starts it, and Siri
  changes nothing while it is already on or a phone call is under way. That phrase
  is the app's one App Intent: Siri knows the app as "Voice" too
  (`INAlternativeAppNames`), so `\(.applicationName) Operator` is said as two
  words, as "Space term" is for Spaceterm. No other shortcuts.
- **The record** is `Documents/events.jsonl` (Files → On My iPhone → Voice
  Operator), timestamped like Voice Operator's hands-free decision log.

## Not yet

Spaceterm's microphone buttons borrowing hands-free's audio, Spaceterm's
hands-free button opening this app, location and volume for agents (and
Operator's tools for them), and a phone-call test.
