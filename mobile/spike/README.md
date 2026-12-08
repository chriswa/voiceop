# Two-app audio spike

Before a Voice Operator phone app is built (2026-12-07): can it keep its audio
running beside Spaceterm's app, which will still record push-to-talk on its own
when hands-free is off, and through a phone call? No network, no page: just
Voice Operator's phone engine (`sdk/VoiceOperatorKit`) and a record.

`./install.sh` builds it and installs it on the one reachable iPhone with
Spaceterm on it (or the device named). The record is `spike-events.jsonl` in
the app's Documents: Files → On My iPhone → VO Spike, or

    xcrun devicectl device copy from --device <id> --domain-type appDataContainer \
      --domain-identifier <bundle id> --source Documents/spike-events.jsonl --destination <dir>

Each line has an ISO time, to line up with Spaceterm's
`~/.spaceterm/mobile-events.jsonl`. What answers each question:

1. **Stay awake beside Spaceterm's push-to-talk.** "Stay awake" on, the spike
   in the background; Spaceterm in front with Control **Off** (so Spaceterm
   does not keep its own engine up), a few taps of the microphone button. The
   spike should show no `launch` after, and `audio-window` lines every ten
   seconds throughout; `audio-interruption-*` and `native-engine-recovering`
   say if Spaceterm's recording stopped it and whether it came back.
2. **The microphone beside Spaceterm.** "Microphone" on instead, the same
   steps: `audio-window` `seconds` should stay near 10 while Spaceterm is in
   front, and `audio-gap` / `audio-back` mark any hole. (Spaceterm's own
   push-to-talk taking the microphone while this one holds it is the case the
   real design avoids — Spaceterm asks Voice Operator instead — but whether it
   recovers is worth knowing.)
3. **A phone call.** Either switch on, a call taken and ended in the
   background: `native-calls-changed`, `native-restart-deferred`, then the
   engine back with no new `launch` — the December 7 fix, outside Spaceterm.
