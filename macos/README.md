# voice-relay for macOS

A menu bar app that lets you talk to your Claude Code sessions with a held key. It is open source
(MIT), built from source and signed ad hoc. It needs macOS 14 or later.

## Build and install

```sh
cd macos && scripts/build-app.sh && cp -R build/VoiceRelay.app ~/Applications/
open ~/Applications/VoiceRelay.app
```

The build is ad-hoc signed, not notarized. To run the tests first: `swift test`.

## First run

The app opens a setup window. Each step turns green when it is done.

1. **Microphone.** Allow it when macOS asks.
2. **Accessibility.** The app needs it to see the talk key in other apps. Turn it on in System
   Settings › Privacy & Security › Accessibility. Input Monitoring is shown as a secondary step.
3. **Globe key.** Only when the talk key is Fn. Set System Settings › Keyboard › "Press 🌐 key to"
   to **Do Nothing**. Otherwise macOS takes the key for itself.
4. **ElevenLabs key.** Paste it and press **Save**. It is stored in the Keychain and never shown.

## Use it

1. Run `/voice-relay` in each Claude Code session you want to talk to. The menu bar number shows
   how many are linked.
2. Hold the talk key (Fn by default) and speak: "in api, run the tests". The line opens once you
   have held the key for a quarter second, and a chime plays. Release to send. A short tap, or
   the key pressed together with another key, sends nothing.
3. Double-tap the key to keep the line open. Tap it again to close it. A talk that runs past two
   minutes is sent at your next short pause (about half a second), or at two and a half minutes
   if you never pause. Nothing you said is dropped. A held talk then ends; a latched line stays
   open for your next turn. A latched line where you say nothing for a minute closes with the
   close chime, and silence is never sent. A latch ends after 10 minutes in total, whatever
   the room sounds like.
4. Hear progress and the answer. Say "stop" to stop a running task.
5. When a session waits for a permission, say "approve" or "deny", or use the buttons in the panel
   or the pill.

### Permission answers by voice

Claude Code gives a plugin hook about 10 seconds. A spoken approve or deny must come within about
9 seconds. After that the prompt stays on screen, the session shows "approve on screen", and you
answer it there. Without speech recognition, risky tasks and approvals are not taken by voice:
the agent asks you to approve on screen. In auto mode Claude Code ignores a plugin's allow. A deny
always works.

## Cost

ElevenLabs bills each connected second: about 6.45 credits per second plus model tokens. At list
price that is roughly $0.06 per connected minute.

- The line opens only while you talk or the app reports news.
- It closes after 10 seconds idle (you can change this in Settings).
- A 30 second watchdog closes a line that is stuck.

## Classic mode

`/voice-relay classic` stops the app and runs the old Python server with the Chrome voice window.
Use it when you want separate speech, model and voice providers or local engines. See the top-level
README.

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
- [ ] Blue while a session runs a turn. Green while the voice line is open (from the hold until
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
- [ ] **Show in the Dock** puts the app icon in the Dock and the app switcher at once. Clicking the
      Dock icon opens the panel. Cmd-, opens Settings and Cmd-Q quits. Turning it off removes the
      Dock icon; the menu bar icon and an open Settings window stay.

### Bridge

- [ ] With the Python voice-relay server running, opening the app quits it and takes port 7860.
- [ ] With another program on port 7860, the app leaves it running. The app shows "port 7860 is
      taken" as a problem.
- [ ] `/voice-relay quit` quits the app.

## End-to-end check (manual, paid: ~5 min ≈ 2,000 credits)

Ask before you run this. Keep the line open for about 5 minutes in total. Check the ElevenLabs
dashboard afterwards.

- [ ] Link two sessions with `/voice-relay` in two Claude Code windows. The icon number reads 2.
- [ ] Hold Fn. The open chime plays. Say "in api, run the tests". Release.
- [ ] You hear progress while the task runs, then the answer.
- [ ] Say "stop" during a task. The task stops and the voice does not report it as an answer.
- [ ] A permission prompt waits. Say "approve" within about 9 seconds. The prompt is answered in
      Claude Code. Repeat with "deny".
- [ ] A permission prompt waits and you stay silent for more than 9 seconds. The prompt stays on
      screen and you can still answer it there.
- [ ] Double-tap the key. The line stays open after you let go. Tap again to close it.
- [ ] After the last reply, the close chime plays about 10 seconds later and the icon leaves green.
- [ ] Two-grant runtime check: with Accessibility on and Input Monitoring off, the talk key works
      in another app. Then try the reverse. Record which grant your macOS version needs.
- [ ] Echo check: play music on the speakers during a talk. The music is not in the recording (the
      "You" lines do not contain lyrics) and the voice does not answer it.
- [ ] Device change: plug in or connect AirPods while you hold the key. Capture keeps going and the
      reply plays on the new device.
- [ ] Confirm ElevenLabs accepts the speed setting and `turn_detection: null`. Change the voice
      speed in Settings, open a line, and check there is no error in the panel or the logs.
- [ ] Dashboard durations: in the ElevenLabs dashboard, each conversation lasts about as long as
      the line was open (talk time plus about 10 seconds), and the total is near 5 minutes.
