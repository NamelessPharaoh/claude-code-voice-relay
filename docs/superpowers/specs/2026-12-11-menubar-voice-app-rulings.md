# Menu bar voice app: rulings made during the build

Decisions the builder made without stopping to ask. Each line: what was decided, why, and the cost if wrong.
Later decisions override earlier ones. Superseded: the bare-key shortcut ban (you chose to allow bare keys), the 30 s permission hold (the real limit is about 9 s), and the 120 s close (a long talk is now sent at the next pause).

- Ruling: SocketTransport's URLSessionWebSocketTask impl lives in Core (`URLSessionSocket`) — no UI dependency — cost if wrong: a file move.
- Ruling: Task 7 defines `public struct Exchange: Equatable { role: Role (operator|agent); text: String }` — cost if wrong: rename.
- Ruling: Task 9 defines in Core `protocol Line` (RealtimeConnection conforms via extension), `protocol AudioIO { func play(_ pcm: Data); func flushPlayback() }`, `protocol ChimePlayer { func playOpen(); func playClose() }`; Task 10 makes App's AudioEngine/Chimes conform — cost if wrong: small adapter.
- Ruling: Task 9 reuses Task 3's `Clock` protocol (add a `sleep(for:)` if needed) — cost: none.
- Ruling: Task 0 had no product code, so its gate was the controller reading macos/spikes/README.md instead of a reviewer — cost if wrong: none, findings feed later tasks.
- Ruling: Operator transcript uses SFSpeechRecognizer (on-device) in Task 8; no second paid run to dump conversation.item.done — free, offline, and removes a dependency on an undocumented field — cost if wrong: a slightly worse transcript than ElevenLabs'.
- Ruling: Task 11 returns `{ decision: { behavior: 'allow' | 'deny' } }` (not a string); a voice allow is ignored by Claude Code in auto mode and some asks, a deny always works; the app must say "approve at the screen" when an allow was not honoured if detectable, else the prompt stays on screen — cost if wrong: operator approves by voice and nothing happens.
- Ruling: hook hold timeout is undocumented; keep 30 s default, Task 11 measures it in a live session and lowers the default if the hook is cut earlier.
- Ruling: duplicate names get " 2" (space), as sessions.py `_unique` does, not "-2" as the plan said; test name kept duplicateFolderNamesGetSuffix — sessions.py is the reference the plan says to keep identical — cost if wrong: rename.
- Ruling: stopping/restarting flags (bridge.py abort semantics) live in Task 7 Brain, not SessionInfo; FindError.unknown(name:linked:) accepted — carries the names the Python message needs — cost if wrong: small.
- Ruling: bridge always asks history on new link — the app is always the voice client — cost: one extra context fetch per link.
- Ruling: /claude/answer sets running=false; Task 7 Brain must call setRunning(true) on stop/restart — matches Python flags living in Brain — cost: wrong busy state if Task 7 forgets (carry into Task 7 dispatch).
- Ruling: /desktop/state, /desktop/mute, open-dedupe not ported — hook never calls them — cost: classic Chrome UI calls fail against Swift server (classic path uses Python server anyway).
- Ruling: swift-service-lifecycle dep accepted — Hummingbird's own lifecycle dep — cost: none.
- Ruling: tick timer + KeyMonitor wiring carried to Task 9 dispatch; manual Fn check deferred to Task 12 e2e — cost: lone tap never closes line if Task 9 forgets.
- Ruling: audio-output config, audio delta event name, full-config resend on update are unverified against live API — verify in Task 12 paid e2e — cost: one fix round after e2e.
- Ruling: Brain reuses Task 6 ToolSpec (RealtimeEvents.swift), does not redefine — one type — cost: none.
- Ruling: on .linked Brain calls registry.wantHistory(id:) (idempotent via historyWanted flag) instead of sending .context directly, since the bridge already calls it — no duplicate context command — cost: none.
- Ruling: Brain owns stopping/restarting flags: after abort-with-then it sets setRunning(true) because /claude/answer sets running=false (Task 4 ruling).
- Ruling: push-to-talk turns are explicit — session config sets audio.input.turn_detection = null and talkStopped sends commit + response.create (new Line.respond()); small RealtimeConnection change allowed in Task 9 with a test — cost: if ElevenLabs rejects null turn_detection, Task 12 finds it (one fix).
- Ruling: LineController takes operator transcript via operatorTranscript(_:) and calls brain.record() once per operator turn at the operator turn boundary (transcript final), never at function-call response done.
- Ruling: duringNews is true for every response started by nudgeNews until its responseDone; LineController owns that flag; takeNews() right before nudge, newsTold() at that response's responseDone.
- Ruling: TalkKey tick timer, KeyMonitor wiring, chime-setting check and device-change restart live in App wiring (Task 10); LineController gets a chimesOn from settings and skips chimes when off.
- Ruling: billing watchdog — if the line is open with no talk and no server event for 30 s, close it (and clear stuck reply count) — billed per connected second, a stuck socket is the costliest failure — cost: rare early close.
- Ruling: idle grace starts at end of audible playback: max(responseDone, last audio chunk time + queued PCM duration at 48,000 B/s).
- Ruling: add updateSettings(_:) so mute/chimes/idle grace change at runtime (Task 10 needs it).
- Ruling: AppKit NSStatusItem+popover+settings window instead of MenuBarExtra/Settings scene accepted — bridge /desktop/open must open them from outside a view — cost: more AppKit code. Permission question (Input Monitoring vs Accessibility for NSEvent global key monitor) goes to review + Task 12 manual check. Brain settings need restart (minor, deferred).
- Ruling: shortcut must include at least one modifier (Cmd/Opt/Ctrl/Shift) or be F13-F20; recorder rejects bare keys — prevents billed line while typing.
- Ruling: add Brain.updateSettings and call it on save; speed wired as session audio.output.speed in RealtimeConnection config (verify live in Task 12).
- Ruling: Accessibility (AXIsProcessTrustedWithOptions prompt) is the required grant; first run checks it, canListenGlobally reflects it; Input Monitoring also shown. Two-grant runtime check is a Task 12 manual item.
- Ruling: add the spec's optional "rules file" setting (path; empty = bundled system.md).
- Ruling: voice permission hold is capped by the hook's ~10 s per-call budget (claude-code.d.ts ~7884); accept ~9 s live hold, fall through to screen after — 30 s impossible inside a hook — cost: operator must answer within ~9 s; tell user.
- Ruling: hold only when linked through the app (Python never sends decisions) — accepted.
- Ruling: prompt nonce end to end — hook sends id with /claude/waiting, bridge/registry keep it, Brain.decide sends decision text "allow:<id>"/"deny:<id>", hook resolves only the matching waiter; one voice hold at a time (a second concurrent prompt goes straight to screen, no waiting post); on fall-through the hook clears waiting in the app. Swift + TS change allowed in this fix — cost: wider fix round.
- Ruling: no Python fallback when app installed but not answering health — accepted, show status telling the user to run /voice-relay classic.
- Ruling: docs-only diff reviewed inside the final whole-branch review instead of a separate task review — cost: none.
- Ruling: #1 health reports which server (app vs python); hook sets link.app from health on every link/relink; hold only for the app — cost: small health contract change.
- Ruling: #2 tool calls wait (≤2 s) for the turn's final transcript, transcripts tagged with their turn; no transcriber → risky tasks/approvals refused with "approve on screen" and a problem state — cost: ≤2 s delay on risky confirms.
- Ruling: #3 120 s ceiling on a single talk/latch, then close with close chime — cost: long monologues cut at 2 min.
- Ruling: #4 keep buffering from key down, but open the socket only after a 250 ms hold or a double-tap latch; a lone tap or Fn+other-key chord never opens — cost: 250 ms more first-word latency.
- Ruling: #5 after fall-through show "approve on screen" (needsOK) until next progress/answer — cost: none.
- Ruling: fix minors now: recap assistantText from transcript deltas; remove dead permissionHoldSeconds setting from UI; empty token file treated as missing and regenerated.
- Ruling: marketplace name airnxt-voice came from the user's own fork commit 25120e6, not this plan — leave it, flag to user.
- Pause-send side-effect fix done (4109cff, 180 tests). Parked — speak after pause-send then tap before its transcript loses the long turn's words for recap/tool checks — Ruling: fails closed (risky/approval refused, ask again); real, rare, deferred.
- Pause-send re-review: 5 addressed, 1 new Important (speech-threshold-dependent; loud room/echo or lost key-up keeps billed line open). Ruling: speech-independent hard limits — a hold (not latch) ends after its 120-150 s send (no second hold window); any latch closes after 10 min total regardless of audio, sending pending speech first — cost: long latched sessions end at 10 min.
