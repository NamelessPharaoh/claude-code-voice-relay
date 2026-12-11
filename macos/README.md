# voice-relay for macOS

A menu bar app that lets you talk to your Claude Code sessions with a held key. It is built from
source and signed ad hoc.

```sh
cd macos
swift test
bash scripts/build-app.sh   # writes build/VoiceRelay.app
open build/VoiceRelay.app
```

## Manual checklist

Run these checks by hand after UI or wiring changes. Talking and news open a paid ElevenLabs
Realtime line. Note what each run costs.

### First run

- [ ] Remove the key (Settings › ElevenLabs API key › Remove), quit, then open the app. The
      "Set up voice-relay" window opens.
- [ ] Microphone, Speech recognition, Accessibility, Input Monitoring: each **Allow** or **Open
      Settings** button shows the system prompt or the right System Settings pane. Each step turns
      green within a second of being granted.
- [ ] Both key grants at runtime, on the built app (`build/VoiceRelay.app`, ad-hoc signed): turn
      Accessibility on and Input Monitoring off, quit and reopen, then hold the talk key in another
      app (TextEdit). Note whether the pill appears. Repeat with Accessibility off and Input
      Monitoring on, then with both on. The talk key must work in other apps with both on, and the
      icon must be red ("cannot see the talk key") with Accessibility off. Record which grant
      your macOS version actually needs.
- [ ] Settings › Talk key › Shortcut… › Record, then press Space alone. The shortcut is not saved
      and a red line explains why. ⌥Space and F13 are saved.
- [ ] With the talk key set to Fn and "Press 🌐 key to" set to anything else, the Fn step shows
      "System Settings › Keyboard › Press 🌐 key to: Do Nothing". After you change it, the step
      turns green.
- [ ] Paste a key and press **Save**. The step turns green. The key appears in Keychain Access
      under service `voice-relay`, account `ELEVENLABS_API_KEY`, and is never shown in the app.
- [ ] With no key stored, pressing the talk key opens the setup window and does not open the
      microphone (no orange mic dot).

### Menu bar icon

- [ ] Grey waveform when idle, with no number when no session is linked.
- [ ] With two sessions linked (`/voice-relay` in two Claude Code windows), the number reads 2.
- [ ] Blue while a session runs a turn. Green while the voice line is open (from key down until
      the line closes after the idle grace). Orange while a session waits for a permission. Red
      (triangle) with no key, with Accessibility off, with Fn not set to "Do Nothing", or after a
      failed open. Red wins over orange, orange over green, green over blue.

### Panel

- [ ] Clicking the icon opens the panel; clicking elsewhere closes it.
- [ ] SESSIONS shows a card per linked session with its name, state and an elapsed time that
      counts in monospaced digits. A running session shows its last progress line.
- [ ] **Stop** on a working session stops its turn. The voice does not report the stop as an answer.
- [ ] **Open ↗** opens a new terminal with Claude Code in the session's folder (the terminal command
      from Settings, or Terminal).
- [ ] A waiting session shows the action, with **Approve** and **Deny**. Each one answers the
      prompt in Claude Code.
- [ ] CONVERSATION shows "You" lines (on-device transcript) and "Agent" lines (the voice's
      captions). It keeps the last 24 lines.
- [ ] The footer names the configured key, for example "Hold Fn to talk · double-tap to keep on".
      After you change the key in Settings, the footer shows the new name.
- [ ] **On / Muted**: while muted, a finished answer does not open the line, and the icon still
      changes colour. After you unmute, the answer is told.
- [ ] Problems appear at the top in red, each with its fix path.

### Talk key and line

- [ ] Hold the key: the open chime plays, you talk, release. The reply plays. About 10 s after the
      reply ends, the close chime plays and the icon leaves green.
- [ ] Double-tap: the line stays on after you let go. Tap again to end the turn.
- [ ] Switching audio devices mid-talk (plugging in headphones, for example) keeps the capture
      going.
- [ ] Changing the talk key in Settings works at once, with no restart.

### Pill

- [ ] While the line is open, a pill shows at the top centre: "Connecting…", then "Listening…"
      while you hold the key, then the caption while the voice speaks. It does not take focus
      from the terminal.
- [ ] ✕ ends talking and hides the pill until the line closes.
- [ ] A waiting permission shows "! name wants to run: …" with **Approve** and **Deny**, even when
      the line is closed.
- [ ] A risky task the voice read back shows "Send this task? …" with **Send** and **Drop**.
- [ ] The two-line approval pill is fully visible, not clipped to the one-line height.
- [ ] Clicking **Approve** or **Deny** in the pill answers the prompt, and the terminal keeps focus.
- [ ] A failed open while a read-back task waits shows the icon red, not orange.

### Settings

- [ ] The gear in the panel and `/voice-relay settings` both open the Settings window.
      `/voice-relay` (page `client`) opens the panel.
- [ ] Every field (talk key, chimes, idle grace, model, voice, speed, narration interval,
      permission hold, projects folder, terminal command) is saved to
      `~/.config/voice-relay/app.json` and is still there after a restart.
- [ ] Turning chimes off and changing the idle grace apply to the next line with no restart.

### Bridge

- [ ] With the Python voice-relay server running, opening the app quits it and takes port 7860.
- [ ] With another program on port 7860, the app leaves it running. The app shows "port 7860 is
      taken" as a problem.
- [ ] `/voice-relay quit` quits the app.
