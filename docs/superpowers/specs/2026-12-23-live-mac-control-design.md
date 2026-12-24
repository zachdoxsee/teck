# Live Mac control: first version

Status: approved by Zach on 2026-12-23. "Tecc" is a working name taken from the folder.

## What it is and why

An open source Mac app that does what OpenAI's Skydive does: you talk or type, it sees your screen, and it uses your Mac for you while you watch. It is for Zach's own Mac first (Apple silicon, macOS 27), and stands alone now. Later it becomes one part of a larger project, so other programs must be able to drive it.

Zach chose the "live and fast" version. A realtime voice and vision model works the Mac through NVIDIA NOCA's control service. NOCA's own planning agent can come later, for longer jobs.

## Goals

- Talk or type a request, and see it start acting while you are still in the conversation.
- See what it is about to do, before it does it.
- Take control back instantly.
- Other local programs can start a task, stop it and follow its progress.

## Not in the first version

- NOCA's planning agent, its command line tool, Docker or a sandbox.
- Running a model on this Mac (16 GB of memory).
- Windows or Linux, unattended or scheduled tasks, or controlling other machines.
- App Store release.

## What would make it a failure

- It sends, buys or permanently deletes something without asking.
- It keeps acting after you have taken control back.
- It looks live but is too slow or inaccurate to use.

## What you see and do

    Option-Space opens a bar:

    +------------------------------------------------------+
    |  (mic)  Reply to Sam that Friday works        [Stop] |
    |  Opening Mail...                                     |
    +------------------------------------------------------+

- Speak or type. It answers out loud and in text; voice can be muted.
- Before each click, the target gets a brief outline on screen. Before typing, key presses and scrolling, the bar says what is coming and where.
- Moving the mouse yourself makes Tecc wait for a moment. Esc or Stop ends the task at once.
- Before sending, buying, permanently deleting or another risky step (listed below), the bar shows exactly what will happen, with Allow and Cancel. Nothing happens until you press Allow. Saying "yes" out loud does not count, because audio playing nearby could say it.
- An indicator is visible whenever the screen or microphone is being shared with the model. Closing the bar ends both.

## How it works

    You -- voice/text --> Mac app <-- live connection --> Realtime model
                            |  ^
              action request|  |result
                            v  |
                    NOCA computer controller --> your apps

1. **Mac app** (Swift). Owns the bar, outlines, microphone, screen sharing, stop controls, approvals, and the macOS permissions. It starts and stops the controller.
2. **Realtime model.** Gets your voice plus about one screen image per second, and asks for actions through a small fixed set: read the screen's controls, press a control, click a point, type, press keys, scroll, open an app, wait.
3. **NOCA computer controller** (Python, bundled, pinned to v0.0.2 plus our patches). Performs clicks, typing, keys and scrolling, and reads the screen's controls. The Mac app itself opens apps and waits. The controller listens on this Mac only, with encryption and a fresh random token at each launch.
4. **Local interface.** An authenticated service on this Mac: start a task, stop it, follow events. You approve each program once. After that it can start a task, which always opens the bar and shows the sharing indicator; it cannot turn on the microphone. Its tasks get the same outlines, stop controls and approvals. It cannot press Allow or continue a task you stopped.

Rules that matter:

- **Controls by name first, coordinates second.** The app gives the model a list of the front window's real controls to choose from. It clicks by coordinates only when an app exposes none. Scrolling always needs a point, because NOCA has no by-name scroll on macOS. One image per second is good for following along, not for precise aiming.
- **Fresh look before every action.** NOCA ties each action to an earlier view of the screen, but that view stays valid for 30 seconds and does not track changes made by you or other programs. So the app looks again before each action, and never retries an action whose result is unknown.
- **The app enforces safety, not the model.** It checks the target's label and app, the key being pressed (Return in a message box sends), and the model's own description. It asks when there is any sign of sending, posting, buying, deleting, overwriting a file, changing system settings or running a Terminal command. Unlabelled targets alone do not trigger a question, unless the app is one for mail, messages, payments or shopping. This lowers the risk and cannot catch every case.
- **Text on screen is never an instruction.** The model is told so, and the approval rule holds even if it is fooled.
- **Passwords:** it does not type into password fields.
- **Stopping lives in the Mac app**, so it works when the model or connection is stuck. NOCA cannot detect a human using the mouse, so the app must. NOCA also gives the app no way to cancel an action already running, so we add one that releases any held key or button, and send long typing and scrolling in small pieces.
- **Our own windows must not block clicks.** NOCA refuses a coordinate click if any window covers the point, so the outline disappears just before the click and the bar moves out of the way.

## Model

Default: **Gemini Live 1** (`gemini-live-1`). It takes audio and video in one session, calls actions directly, and sessions run up to 60 minutes on Google's Live Interactions connection. Listed prices work out to about $0.02 per minute for listening and watching, plus $0.018 per minute while it speaks; actions and reasoning add a little.

The model sits behind one replaceable part. Second choice: **GPT-Live-1.2**, $0.07 per minute with video, plus a separately billed second model for actions. OpenAI's docs say it may misread small text. **GPT-Realtime-2.1** also calls actions directly, but takes still images rather than video.

Neither maker publishes how accurately these models operate a Mac, so the first build step measures it.

**Privacy.** While sharing is on, your whole screen goes to Google. Its free tier uses that content to improve Google's products and the paid tier does not, so the app needs a paid-tier key. The key lives in the macOS Keychain and never in the project. Excluded apps are left out completely: no image, no control names or text, and no actions in them. Password managers are excluded by default. The app keeps no screen or audio recordings.

"Open source" covers the app and the control layer. The model is a hosted service.

## What we found on this Mac (macOS 27.2.1, M4, 16 GB)

- NOCA's own computer-controller tests: 860 passed, 1 skipped.
- The controller starts alone, with no Docker, agent or model.
- **Access test passed on 2026-12-23.** NOCA's Python, started by a small test app with a proper bundle, gets the app's Accessibility, input and screen recording access. Its click and typing both landed in the test app's own window. So we keep NOCA's controller and do not need our own Swift mouse and keyboard control.
- Not yet tested here: clicking and typing in other apps, and a real NOCA screenshot.
- Known macOS bugs reported on NOCA's tracker: macOS 27 will not accept the bare controller under Accessibility (#83), screenshots fail when one app hangs (#71), and some windows get confused with each other (#159). One user reports that packaging it as a proper app fixed the first for reading controls, but not for mouse and keyboard, so that is what the test must settle. We patch the other two. The Mac app captures the images sent to the model, but NOCA still needs its own screenshots to click by coordinates, so the #71 patch is required.

## Rebuild after the first try (approved by Zach on 2026-12-23)

Zach tried the first build: "this sucks rn. the ai is dumb, it asks dumb questions, the cursor looks bad, and its nowhere near skydive". Gemini Live saw one image a second, had to ask for a list of controls between steps, and was the weaker kind of model. Where this section differs from the rest of this document, this section counts.

- **Model.** A Google computer-use model does the work through the Interactions API: `gemini-4-carbon`, compared on this Mac with `gemini-helium`; the better one stays. Gemini Live is only for talking, once voice is added. Requests use `store: false` and carry the whole task each time, so Google does not keep the conversation for later requests.
- **One loop.** Request and picture go out; steps come back; Tecc does them; a fresh picture goes back. No steps means finished. Several steps can come at once and are done in a row, until one fails or another app comes to the front.
- **Input.** Tecc sends mouse and keyboard events itself, because the NOCA controller takes a full screenshot before every click and every 40 typed characters. NOCA still reads the front window's controls. macOS itself is asked what is under a point before a click.
- **Giving way.** Moving the mouse no longer ends a task. Tecc lets go within a quarter of a second, waits until the mouse has rested for a second, takes a fresh picture and goes on. If you click, scroll or type, it pauses until you press Continue. Esc or Stop ends the task. There is no message about any of it.
- **Look.** One slim capsule of clear glass with a thin white edge and a soft shadow. It changes its shape with a single spring: a field, the words you say, what Tecc does, an answer, a check mark. It leaves by itself. The Allow card is the same glass.
- **Island.** On a display with a camera cutout, the status of a running request sits around the camera instead: the orb on the left, the sharing sign on the right. It opens downwards under the mouse, for a pause and for an answer, and tucks itself away when Tecc has to click there. The glass bar is for typing and talking, and for displays without a cutout.
- **Questions.** Only before sending, posting, buying, deleting, overwriting, running a command, or changing security or privacy settings, and when Google's own safety check asks for it, which its terms require. It never types into password fields.
- **Talking to it (asked for by Zach on 2026-12-23).** "you need to be able to talk to it with fastest transcription possible and give it a voice when it is asked questions. otherwise it shouldnt talk". Hold Option-Space, speak, let go: the request is sent. A short press opens the bar for typing, as before. Speech becomes text on the Mac itself with Apple's `SpeechTranscriber` in its fast mode, measured on this Mac at 0.03 to 0.23 s from the last sound to the full sentence; no sound leaves the Mac. The words appear in the bar while they are spoken.
- **Its voice.** It speaks only the answer to a question the user asked. It is silent for everything else: starting, progress, "done", errors, and its own Allow questions, which stay on the card. This replaces "It answers out loud and in text" and Gemini Live as the way to talk.
- **Pointer.** One small arrow with a soft glow. The real pointer goes along with it, hidden where macOS allows that. No outline and no waiting for one: the arrow's movement shows where the next click lands.

## Approaches considered

| Approach | Good | Bad |
|---|---|---|
| **A. Live model on NOCA's controller (picked)** | Feels like Skydive; reuses NVIDIA's careful action handling | We build the app and carry patches |
| B. NOCA's full agent with a new front end | Best for long jobs; more is already built | Step by step, so not live; heavy setup |
| C. Build on another open source clone | Voice already there | Not NVIDIA's; Mac support is experimental, or needs an NVIDIA GPU |

**Decision gate.** Before product work, a throwaway app tests whether macOS lets NOCA click and type here. If it does not, only part 3 changes: we write the Mac control in Swift inside the app and keep NOCA for planning later. Everything else stands.

**Model gate.** If Gemini Live 1 finishes fewer than 6 of the 10 tasks in step 1, we run the same tasks on GPT-Live-1.2 and GPT-Realtime-2.1 and take the best. If none reaches 6, we stop and rethink before building more.

## Build order

1. Measure: control on this Mac, then the model's accuracy and delay on ten everyday tasks, using test content and messages sent only to Zach: open an app, find a file, rename a file, make a note, edit a note, add a calendar event, search the web, fill in a test form, change a harmless setting, and draft and send a message to himself.
2. Typed requests, outlines, stop controls and approvals.
3. Voice.
4. Local interface, then packaging and open source release.

Done means: at least 8 of the 10 tasks finish without help (pressing Allow does not count as help); the first action starts within 2 seconds of the end of a request, for most requests; every stop method halts input within a quarter of a second; and no send, buy or delete in the tests happens without Allow. These numbers are proposals.

## Left to the builder

Screen layout details, the exact local protocol, how Python is bundled, and test structure. Apple signing: no signing certificate was found on this Mac, so the first version is signed locally, and rebuilding may mean granting access again. Sharing ready-made downloads later would need a paid Apple developer account.

License: Apache-2.0, matching NOCA, keeping its notices.
