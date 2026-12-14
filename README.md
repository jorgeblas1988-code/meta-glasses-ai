# Glasses AI — a Grok / ChatGPT voice assistant for Meta glasses (iPhone)

Say your own wake word (default **"hey glasses"**) → the app grabs what the glasses camera sees → sends the
photo + your spoken question to **Grok (xAI)** or **ChatGPT (OpenAI)** → speaks the answer through the glasses'
speakers. Switch between the two AIs in the app at any time; both API keys live in the iOS Keychain.

**Punch List mode** is a hands-free walk-through for field notes: start it by voice (“start punch list”) or with the
button, then just describe each problem (no wake word). Each utterance becomes a photo + controller, station and
description, saved on the phone for later manual entry into the existing punch-list site
(https://app.nisshoca.com — this app does **not** log in or upload). Export a zip (CSV, JSON, photos) when you're done.

Built on Meta's **Wearables Device Access Toolkit (DAT) 1.1.0** (Swift package
`https://github.com/meta/meta-wearables-dat-ios`, needs iOS 17.2+ and **Xcode 26.4+**).

> **Status: written and logic-tested, but NOT yet compiled or run on a device.** See [What is and isn't verified](#what-is-and-isnt-verified).

---

## 0. Does the toolkit support the "Meta Adventurer" glasses?

**Yes, according to Meta's current docs (checked Dec 3 2026) — with caveats.**
- The Adventurer is part of Meta's **"Meta glasses"** line (launched June 23 2026; Adventurer variant $249).
- Meta's *Setup* page (updated Dec 2 2026) lists supported hardware as: Ray-Ban Meta Gen 1/2, Ray-Ban Meta Optics,
  **Meta glasses**, Meta Ray-Ban Display, Oakley Meta HSTN, Oakley Meta Vanguard. The iOS SDK 1.1 has
  `DeviceType.metaGlasses` and a `.metaGlasses` mock model.
- *Version Dependencies* (updated Nov 27 2026): SDK 1.1.0 needs **Meta AI app V292** and **"Meta glasses" firmware V130**.
  (Check: Meta AI app → Devices → your glasses → gear → General → About → Version.)
- The docs never say the word "Adventurer" — it's supported because it *is* a "Meta glasses" model. Developers on
  GitHub have run the SDK on Adventurer hardware (older SDK 0.9; some registration/session troubleshooting threads exist).
  The app's main screen shows each device's `deviceType` so you can confirm it reads `metaGlasses`.
- The camera on glasses: capture = low-res video frames (up to 720×1280), not the 12 MP stills.

## 1. Accounts / things Jorge must set up himself (nobody else can do these)

| What | Why | Cost |
|---|---|---|
| **Meta Wearables Developer Center account** — https://wearables.developer.meta.com (sign in with a Meta account, accept the Acceptable Use Policy, create an organization) | Required to use Developer Mode | free |
| **Identity verification (IDV)** in that portal: Team → Verification → "Verify my identity" (Persona: government photo ID + live selfie), then **designate your Meta account as the test account**. **Mandatory from Dec 9 2026** before Developer Mode can be enabled. | Meta's rule: https://wearables.developer.meta.com/docs/develop/verification/ | free |
| **Developer Mode** in the Meta AI app on the iPhone: Settings → App Info → tap the **App version 5×** → toggle Developer Mode → Enable | Lets an unpublished app register with the glasses | free |
| **Apple ID** (free is fine for the sideload route) | Sideloadly signs the app with it | free |
| **xAI API key** (https://console.x.ai) and/or **OpenAI API key** (https://platform.openai.com/api-keys), with credit on the account | The AI calls cost pennies; keys are typed into the app, never into this repo | pay-as-you-go |
| **GitHub account** (only if using the free GitHub-Actions build) | free macOS build | free |

**MetaAppID / ClientToken:** *not needed in Developer Mode.* Leave `META_APP_ID = 0` and `CLIENT_TOKEN =` empty
(`Config/Base.xcconfig`) — Meta's docs: the SDK then skips attestation. You only need real values (from the portal:
create a project → "Configuration" page) if you later share via release channels / leave Developer Mode.
Put them in `Config/Local.xcconfig` (see `Local.xcconfig.example`), never in source.

## 2. The two app flavors (important Apple-account detail)

Meta's SDK streams the glasses camera over **Wi-Fi** (phone joins a hotspot the glasses host). That needs the
*Hotspot Configuration* and *Access Wi-Fi Information* entitlements, which **Apple does not give to free Apple IDs**
(Meta's maintainers confirm, GitHub issue meta-wearables-dat-ios#276). Their documented free-account workaround is
**Bluetooth Classic** streaming (lower frame rate/resolution, "development only").

| Xcode target | Camera link | Apple account | Info.plist / entitlements |
|---|---|---|---|
| **`GlassesAIFree`** (default) | Bluetooth Classic | **free Apple ID OK** (Sideloadly, 7-day re-sign) | adds `external-accessory` background mode + `com.meta.ar.wearable` protocol; no restricted entitlements |
| `GlassesAI` | Wi-Fi | **paid** Apple Developer Program ($99/yr) | Hotspot Configuration + wifi-info entitlements |

Start with `GlassesAIFree`. If the camera never delivers frames on your glasses, you need the paid flavor.

## 3. Project layout

```
project.yml                  XcodeGen spec (2 targets, DAT 1.1.0 via Swift Package Manager)
Config/                      Info.plist per flavor, entitlements (Wi-Fi flavor), Base.xcconfig
GlassesAI/Logic/             pure-Foundation: WakeWordMatcher, ChatPayload, TextCleaner, ConversationHistory,
                             Conversation Assist (question detection, transcript window, settings),
                             PunchList models/parser/store, zip export
GlassesAI/Services/          GlassesManager (DAT), WakeWordListener (Speech, including continuous utterance mode),
                             ConversationAssistCoordinator (separate from the wake word),
                             Speaker (TTS), AudioRoute, ChatClient, KeychainStore, AssistantCoordinator
GlassesAI/Views/             ContentView, SettingsView, PunchListsView, share sheet
Tests/GlassesAILogicTests/   30 unit tests (pass on Linux/Swift 6.1 — run with `swift test`)
scripts/build-ipa.sh         unsigned .ipa builder for a Mac
.github/workflows/build-ipa.yml   same build on a free GitHub macOS runner
docs/RESEARCH.md             cloud-Mac rental research + prices
```

## 4. Build the `.ipa` (no Mac of your own)

### Option A — free: GitHub Actions (recommended; no rental needed)
1. Create a **public** GitHub repo and push this folder (no secrets are in it; public repos get free macOS minutes).
2. Repo → **Actions → "Build unsigned IPA" → Run workflow** (scheme `GlassesAIFree`). ~10–15 min.
3. Download the `GlassesAIFree-unsigned-ipa` artifact (zip) → unzip to get `GlassesAIFree-unsigned.ipa`.

### Option B — a rented Mac (macOS **Tahoe 26.2+** is required: Xcode 26.4 won't install on Sequoia)
1. Rent per `docs/RESEARCH.md` (e.g. MacinCloud managed M2/M4 on Tahoe, ~$32–35/mo). Connect with its remote desktop.
2. Check Xcode: `xcodebuild -version` must say **26.4 or newer**. If not: sign in at developer.apple.com with a free Apple
   ID, download Xcode 26.4.x (the `.xip`, ~3 GB; or `xcodes install 26.4.1`), `sudo xcode-select -s /Applications/Xcode.app`,
   `sudo xcodebuild -license accept`, `xcodebuild -runFirstLaunch`.
3. Copy this folder over (zip upload, Dropbox/Drive, or `git clone`), then in Terminal:
   ```bash
   cd meta-glasses-ai
   ./scripts/build-ipa.sh            # installs XcodeGen if missing, runs unit tests, builds GlassesAIFree-unsigned.ipa
   ```
4. Download `GlassesAIFree-unsigned.ipa` to the Windows PC. **Cancel the rental** when done (monthly plans renew).

Rented Macs can't install straight to your iPhone (no USB passthrough; Xcode's wireless pairing needs the phone on the
Mac's network) — that's why we build an unsigned IPA and install it from Windows.

## 5. Install on the iPhone from Windows (Sideloadly, free Apple ID)
1. Windows: install **iTunes and iCloud from apple.com (the web installers, *not* the Microsoft Store versions)**, then
   **Sideloadly** from https://sideloadly.io.
2. iPhone: Settings → Privacy & Security → **Developer Mode → On** (restarts). Plug in with USB, tap *Trust*.
3. Sideloadly: drag in `GlassesAIFree-unsigned.ipa`, enter your Apple ID, **Start**. (Free-account limits: apps expire in
   **7 days**, 3 sideloaded apps at once, 10 new App IDs per 7 days. Sideloadly's auto-refresh re-signs while the PC is on and
   the phone is on the same Wi-Fi; otherwise re-install weekly.)
4. iPhone: Settings → General → **VPN & Device Management** → trust your Apple ID profile → open **Glasses AI**.

## 6. First run (on the iPhone)
1. Meta AI app: glasses paired & updated (firmware V130+, app V292+), **Developer Mode on**.
2. Open **Glasses AI → Connect glasses** → it jumps to Meta AI to approve → returns. The card should show your device with
   `type: metaGlasses`.
3. Tap **Camera permission** (one time, opens Meta AI).
4. ⚙︎ **Settings** → paste your xAI and/or OpenAI key → **Save key** (stored in Keychain; shown only as ••••1234). Models are editable
   (defaults `grok-4.7` and `gpt-6.1-terra`; set whatever your account has). Pick the active AI on the main screen.
5. **Start listening** (allow Microphone + Speech Recognition). Put the glasses on and say *"hey glasses, what am I looking at?"*.
   A beep confirms the wake word; ask your question; stop talking; the answer plays in the glasses.
6. No glasses handy? Settings → "Allow phone mic/speaker fallback" and use the **Test** box to type a question.

## 7. Conversation Assist (v1.2.0)

A separate mode for when someone else is talking to Jorge. It does **not** use a wake word and it does **not** start Jarvis.

1. The first time, read the consent notice. Recording or transcribing a conversation can require everyone's agreement (California Penal Code § 632 is the example on that screen).
2. Optional: Settings → **My work context** (irrigation / water management, or whatever you want the whisper to know) and the **whisper volume**. The Grok voice picked under Voice is the one you hear.
3. Tap **Start Conversation Assist**, then lock the phone if you want. Listening stays up through the `audio` background mode and the glasses Bluetooth microphone (HFP, so the mic and the glasses speaker stay on the same route).
4. The phone transcribes English and Spanish with one recognizer at a time, switching language after each utterance. A local check looks for a question (what / cómo / ¿ / …). Grok then decides whether it was really asked of you. Your own voice is skipped when it matches an enrolled pitch profile, or when you are repeating the last whisper. Enroll from the card (“Enroll my voice”); only pitch numbers are kept.
5. A one- or two-sentence suggestion is spoken quietly in the glasses, in the language of the question. Current-fact questions can use the same web search as the assistant. **Repeat last answer** is the button or a double-tap on the card.
6. Audio is never saved. The rolling transcript (about two minutes) is erased when you stop the mode. Long silence pauses the recognizer until someone speaks again.
7. **v1.4.0 — Meeting Transcript**: Start meeting / End meeting. One session continues when you leave a Zoom call and walk into the room. iOS cannot record Zoom’s audio while Zoom holds the mic, so that segment is “Zoom (paused capture)” until you import a .vtt or .txt. Zoom cloud download is off and has no login in the app. The Meeting tab shows the live text, the real device name (glasses, AirPods, EarPods, Bluetooth headset, or iPhone mic), bookmarks, search, and a shareable markdown summary. Conversation Assist can stay on and use the meeting text as context.
8. **v1.3.0**: the first sentence is spoken as soon as it streams back. A question ends on a shorter pause. “How are you?” / “¿qué tal?” can be ignored or get a one-line reply (Settings). Follow-ups such as “and the other one” use the recent conversation. Settings can force English. Enroll again from the card (about 8 seconds); the note shows a confidence percent. Calls and Bluetooth route changes pause and recover, and a banner shows when the glasses are not the mic. Shortcuts: “Start conversation assist”. The lock screen shows status, Stop, and Repeat. Session history is text only (off unless you turn it on) with Clear all. Timing is on the card under Timing.

## 8. Punch List mode

Built for irrigation field walk-throughs (controller + station notes) so you don't have to say the wake word at every problem.

1. Connect the glasses as in step 6, then tap **Start punch list**, or say **“start punch list”** (works with or without the wake word once the assistant is already listening).
2. The app replies *“Punch list started…”* and listens continuously (no wake word) for up to the auto-stop time (default **60 minutes**, 5–120 in Settings). Elapsed time is on the main screen. The screen may lock; listening stays on through the `audio` background mode.
3. For each problem, look at it and say something like **“controller A, station 12, broken head.”** After a short silence it grabs a glasses photo, has Grok or ChatGPT extract controller, station and a clean description, and speaks **“Got it, item 4.”**
4. **Current controller:** say **“controller B”** once; later notes can be just **“station 7, leaking valve.”** It keeps using B until you name another controller.
5. Voice commands (whole phrase): **“undo”** / **“delete last”**, **“stop punch list”** (also “that's all”, “end punch list”).
6. If the AI call fails (no network, no key, a bad reply), the raw transcript and photo are still saved as **pending**. Open **Saved lists** later and tap **Fill in pending** when you're back online.
7. **Export zip** from Saved lists (share sheet): `items.csv`, `items.json`, and `photos/item-NN.jpg`. Use that to enter items later on https://app.nisshoca.com. Nothing is uploaded from this app.

Apple's speech recognizer dies after about a minute; the app restarts it automatically between utterances and near the time limit so a long walk isn't cut off.

## 9. How it works
- **Wake word**: `AVAudioEngine` taps the glasses' Bluetooth HFP microphone (same method as Meta's CameraAccess sample) →
  `SFSpeechRecognizer` (on-device, restarted every ~50 s) → `WakeWordMatcher` (fuzzy; tolerant of mis-hearings, letter
  initialisms like “Hey JB” / “hey jay bee” / “hey JV”). With the setting on (default), both Q&A and punch-list listening
  only act on utterances that start with the wake phrase; typed notes do not need it. The mic is
  turned off while the AI thinks/speaks, so it never hears itself.
- **English + Spanish (v1.1.3)**: Settings → Language → “English + Spanish” (the default) runs two recognizers (en-US and
  en-US, one recognizer at a time). “Hey Jarvis” (default) or “Oye Jarvis” wakes it — “Oye …” then switches to Spanish
  for the question; “Hey JB” / “Oye JB” still work as a backup. Per question the
  app picks one transcript: the one whose detected language (NLLanguageRecognizer) matches its recognizer, then higher
  confidence, then longer. If iOS won't run the second recognizer it keeps the first and says so in the status line. The
  AI answers in the language you spoke and Grok TTS / the iPhone voice speak it in that language. Spanish commands:
  “agregar/añadir/nuevo problema”, “listo/terminado/ya terminé”, “cancelar”, “deshacer/borrar el último”,
  “dile/pregúntale/manda a JB”, and action words like “manda un correo”, “recuérdame”, “envía”. Punch-list items keep
  the raw transcript and get an English description for app.nisshoca.com.
- **After the wake phrase (v1.1.4)**: nothing finishes or cancels in the first 1.5 s; a recognizer ending/erroring that
  isn't the transcript source is ignored; if every recognizer ends early they restart while the engine and mic tap stay
  up; an `AVAudioEngineConfigurationChange` / route change rebuilds the tap and keeps the question going; a flaky
  recognizer in dual mode is dropped instead of stopping. The Activity log (🔎 lines) records which recognizer ended,
  with which error code, and why a question or wake ended.
- **Camera ordering (v1.1.5)**: the glasses camera is never on while the mic is listening (the Bluetooth Classic stream
  starves the HFP mic). The question is captured first; then, with the mic paused, a photo is taken only if the
  question is visual (“what am I looking at”, “qué es esto”, “read this”, “add issue”…), for punch-list items, or when
  Settings → “Always include a photo” is on: start stream → first frame (≤ 4 s) → stop stream → AI → listen again.
  Stream errors (“Critical error, the stream should end”) are logged (🔎) and never shown as a modal alert.
  A rejected API key shows “xAI key rejected - paste a new key in Settings” and is spoken once.
- **v1.2.0** — **Conversation Assist**: a separate always-on mode (no wake word, no Jarvis). It transcribes English and Spanish, asks Grok whether someone else asked Jorge a question, and whispers a one- or two-sentence answer through the glasses. See [Conversation Assist](#7-conversation-assist-v120).
- **v1.1.10**
  - **Scoring**: a bare “Hey” no longer wins over “Hey Elsie”. The scorer always
    uses the opener plus the following 1–2 words, and the name part dominates;
    the log shows the actual best window.
  - **Train wake phrase**: Settings, under the custom phrase, prompts you to say
    it 3–5 times on the current mic (glasses if connected). Distinct name-parts
    Apple writes (for example Elsie, Kelsey for Ozzy) are stored as removable
    learned aliases, with a Reset button. They match exactly or near-exactly at
    high priority, and are added to the recognizer’s contextual strings.
    Retraining or changing the phrase replaces them.
  - **Phonetics**: a vowel/consonant-skeleton comparison gives two-syllable
    “-ee” names a reasonable log score, still below the auto-wake threshold so
    “Hey Lucy” does not fire on its own — training is the real fix.
  - **Grok STT fallback**: if hey/oye is followed by a word that does not match
    and nothing wakes within 1.5 s, that clip is sent to Grok STT in the
    foreground or when locked (still capped at 5 minutes/day). The log records
    why it fired or was skipped. (In v1.1.9 this only ran when the app was
    inactive, so an unlocked test never sent the clip.)
  - The command after the wake in the same utterance is kept (“Hey Elsie what
    do you see” wakes and asks “what do you see”).
- **v1.1.9**
  - **Custom wake phrases** get the same kind of fuzzy matching as the built-ins: generated
    spellings, known variants for names like Ozzy (ozzie, aussie, osi, oz e…), phonetic
    comparison, and a scored threshold. Ordinary speech (“hey”, “hey you”, “easy”, “is he”)
    does not wake. If a hey/oye opener is heard but the phrase does not fire, the log shows
    the verbatim transcript and the best score against your custom phrase (not “Hey JB”).
    The custom phrase and its variants are also added to the recognizer’s contextual strings.
  - **Locked phone**: the audio session, engine and mic tap stay up when the app goes
    inactive or background (`UIBackgroundModes` already includes `audio`). A silent keeper
    holds the “playing and recording” state. Apple’s on-device recognizer is kept (new tasks
    are not started on a timer while locked). If it only hears “Hey” or goes quiet, short
    speech bursts are sent to Grok STT to spot the wake phrase, capped at 5 minutes/day
    (~$0.008). Start listening before locking; Low Power Mode can still pause this.
- **v1.1.8**
  - **Custom wake phrase**: Settings now stores the chosen preset separately, so picking Custom
    shows the text field immediately and stays on Custom after you leave Settings or restart.
    A previously typed custom phrase is restored if you switch away and back; an empty custom
    phrase does not snap back to Hey Jarvis or JB listen, and listening will not start until
    you type one. A custom phrase that happens to equal a built-in name still stays Custom.
- **v1.1.7**
  - **Wake phrase**: default is **Hey Jarvis** (a real dictionary word, same in Spanish). “Oye Jarvis” means a Spanish
    question. “Hey JB” and mis-hearings (“hey judy”, “hey jervis”, “hey travis” + a question, “baby …” at the start)
    still work as a backup. Settings offers Hey Jarvis, Hey JB, JB listen, or a custom phrase. Almost-matches are logged
    with a similarity score (🔎) so variants can be tuned. “Tell JB” / “Ask JB” routing is unchanged.
  - **One recognizer**: iPhones can't run English and Spanish recognizers at once. Wake listening is en-US; after wake
    the app switches to one language for the question. English is never dropped.
  - **Better transcripts**: “Hey Judy what do you see” becomes “what do you see”. A later shorter partial can't replace a
    longer question. If the question has fewer than two real words, the app says “Sorry, I didn't catch that” and keeps
    listening (Grok is not called). After silence, the question audio is sent to **Grok Speech-to-Text**
    (`grok-voice-transcribe-2.0`, **$0.10/hour** ≈ $0.0003 per question) with the existing xAI key; Apple's recognizer is
    the fallback. HFP audio (often 8 kHz) is upsampled to 16 kHz mono for Apple and sent as a WAV to Grok.
  - **Capacity errors**: a “model at capacity / priority processing” or HTTP 429/503 is retried twice (1.5 s, 4 s), then
    once on `grok-4-fast` if the current model isn't already a fast SKU. The spoken line is “Grok is busy right now, try
    again in a minute.” Credit is only mentioned on a real billing/quota message. URLs are never read aloud.
  - **Camera**: 0.4 s settle after the mic stops, 5 s capture cap, one stream retry, blank/black first frames are skipped,
    and the exact rejection reason is logged.
  - **Audio route**: `allowBluetoothA2DP` and `defaultToSpeaker` (while the glasses are connected) are gone. The HFP route
    is re-asserted after the camera and before every chime/TTS, and a 🔎 line records the output route. If output is the
    phone speaker while the glasses are connected, the app fixes the route first.
- **v1.1.6**
  - **Web + X search**: with Settings → “Search the web when needed” on (default), Grok questions go to
    `POST /v1/responses` with the server-side tools `web_search` and `x_search`; the model decides whether to search.
    Cost caps: `max_turns: 3` per question, X search limited to the last 30 days, `store:false`, and a local daily cap
    of 50 searches / 200 X posts (≈ $1.25 worst case) after which tools are not sent until tomorrow. The answer text is
    read from the `output` message items, inline citations are disabled (`no_inline_citations`) and any leftover URLs are
    stripped before TTS. A 🔎 line shows how many web / X searches ran. If the tools request is refused (400/404/410/415/422,
    e.g. image + tools), the same question is retried on chat-completions without tools.
  - **Live punch lists**: every ~90 s (and when the app leaves the foreground) new or changed items — plus only NEW
    photos — are pushed to the same GitHub folder and announced with `{type:"punchlist_items", requestId, path, itemIds,
    site, itemCount}`. No change = no batch; failures are logged and retried next cycle. The final “done” still sends
    `type:"punchlist"` (re-uploads `list.json`, skips photos already pushed). `list.json` items now carry an `id`.
  - **Photo safety**: a frame is sent only if it was captured after the question ended (FrameStore wiped before/after
    every capture), is a real non-blank JPEG, and is < 8 s old. A visual question with no valid frame is NOT sent to the AI;
    the app says “I couldn't get a picture from the glasses, try again.” (Spanish too). With no image the system prompt
    forbids describing a scene, history never replays photo descriptions, and Last exchange shows the exact photo sent.
  - **Wake listening that survives**: 8 s to start speaking after “Hey JB”, 1.5–3 s silence ends the question, a clear
    two-note chime on wake, restarts aren't capped by count, the mic restart retries for ~1 min instead of failing, the
    audio session adds `allowBluetoothA2DP` + `mixWithOthers`, a background-task keeps the app alive while answering, and
    every stop/cancel logs its reason (🔎).
  - **Auto-routing to JB**: work questions (schedule, email, sites, controllers, stations, meters, water use, work orders,
    punch lists, Nissho, reminders…) are POSTed as `type:"command"` with `routed:"auto"`; the app says “Asking JB” /
    “Le pregunto a JB”. Keyword rules (EN + ES) first, a tiny low-effort Grok yes/no call only when unsure. “Tell/Ask JB”
    always routes, “Ask Grok” never does. Replies are polled every 5 s for 5 min (then 10 s), play a distinct tone and are
    read aloud when safe (never mid-question). Settings → JB → “Send work questions to JB” (default on).
- **Interruptions**: a phone call or Siri pauses listening, stops TTS, and keeps the punch list; in-progress notes are
  saved immediately. When the call ends, the app resumes and says “Back on, controller X”.
- **Send to JB**: optional webhook + private GitHub inbox (`jorgeblas1988-code/glasses-ai-inbox` by default). Config
  (URL, webhook secret, GitHub token, repo) is imported from a QR or pasted JSON and stored only in the Keychain.
  “Hey JB, tell JB …” (and, if enabled, other non-trivial requests) POSTs a command and then polls
  `replies/latest.json` every 10 s for up to 15 minutes. “Hey JB, done” (or **Done / Send**) ends the punch list,
  uploads resized JPEGs + `list.json` under `punchlists/<timestamp>_<site-slug>/`, then notifies the webhook.
  Local copies stay on the phone until a successful upload, and failed uploads are retried later.
- **Camera**: only on demand. On wake the app starts a short DAT stream (`.raw`, 504×896, 7 fps), keeps the freshest frame as
  JPEG while you talk, grabs it when you finish, then stops the camera (saves battery; in Wi-Fi mode frees the phone's internet).
- **AI**: `POST {base}/chat/completions` with a base64 `image_url` part. xAI = `https://api.x.ai/v1`, OpenAI =
  `https://api.openai.com/v1`; base URL, model and `reasoning_effort` are editable per provider. Short text-only memory
  (last 4 exchanges, 5-minute expiry); say "start over" to clear.
- **Voice**: default is **Grok TTS** (`POST https://api.x.ai/v1/tts`, Ara / Eve / Rex / Sal / Leo) when an xAI API key is saved, played with `AVAudioPlayer` on the app audio session (Bluetooth HFP route) → glasses speakers. Falls back to `AVSpeechSynthesizer` (the iPhone voice) on timeout (~6 s), network error, a missing key, or if you pick “iPhone voice” in Settings. Grok’s voice still works when ChatGPT is the selected AI, as long as the xAI key is saved.
- **Punch list**: the same listener switches to *utterance* mode (every silence-ended phrase is a note). Controller
  context lives on the saved list. Items and JPEGs are written under the app's Documents folder. Export is a zip
  built in-app (no third-party library).

## 10. What is and isn't verified
Verified (against Meta's official sources):
- Package URL/version 1.1.0, product names (`MWDATCore`, `MWDATCamera`), and every DAT call used here were checked against the
  1.1.0 `.swiftinterface` files and Meta's `CameraAccess` sample + `AGENTS.md` (Wearables.configure, startRegistration,
  handleUrl, createSession(AutoDeviceSelector), DeviceSession.start/stateStream, checkPermissionStatus/requestPermission(.camera),
  addCamera(config:), Stream.start/stop, videoFramePublisher + VideoFrame.makeUIImage, ListenerTokenBag, DeviceType/Compatibility).
- Info.plist keys (MWDAT dict, URL scheme + `metaWearablesAction` callback, background modes, Bluetooth/local-network keys,
  `external-accessory` + `com.meta.ar.wearable` for the Classic path, Hotspot/wifi-info entitlements for the Wi-Fi path).
- Pure logic (wake word matching, request/response JSON, text cleanup, history, punch-list commands, controller/station
  extraction, current-controller context, CSV/JSON/zip export, add/undo persistence, TTS chunking,
  Hey JB matching, Send-to-JB config/intents/replies, site/done commands) has **162** passing unit tests (`swift test`).
- All Swift files parse (`swiftc -parse`) with Swift 6.1.

**NOT verified (no Mac/iPhone/glasses here, Apple frameworks can't be compiled on Linux):**
1. **It has never been compiled.** Expect a few trivial fixes on first build (Swift 5 language mode is set to minimise strict-concurrency errors).
2. **Bluetooth Classic streaming on the Adventurer.** Meta documents it as the free-account/dev route, but I found no confirmation
   for the newest "Meta glasses" hardware. If frames never arrive, the fix is the paid flavor (`GlassesAI`, $99/yr Apple Developer Program).
3. HFP microphone + wake-word (and punch-list) accuracy in noise; audio staying alive with the screen locked / app backgrounded
   (`UIBackgroundModes` includes `audio`; punch list turns off the idle-timer lock so the screen can sleep). Opening a glasses
   camera stream while the app is backgrounded or the phone is locked is especially unverified. The beep may or may not play in the glasses.
4. Sideloadly may rewrite the bundle ID for free accounts — harmless (callbacks use the `glassesai://` scheme).
5. Model IDs (`grok-4.7`, `gpt-6.1-terra`) come from the vendors' model pages today; editable in Settings if they change.
6. If a stream starts but no Wi-Fi/Classic link comes up the SDK reports `deviceNotConnected` after ~30 s — see Meta's troubleshooting docs.
7. Punch List mode has not been walked in the field: current-controller handoff, “Got it, item N” confirmations, the 1-minute
   recognizer restart mid-walk, auto-stop at 60 minutes, and zip share-sheet handoff are untested on a device.
8. There is no login or upload to https://app.nisshoca.com — export is manual on purpose.

## 11. Troubleshooting
- "Device not connected" / stream stuck on *waiting for device*: Wi-Fi flavor on a free Apple ID (entitlements unsigned) → use `GlassesAIFree`;
  or glasses folded/not worn; or Developer Mode off; or firmware < V130 (Meta AI → update).
- `datAppOnTheGlassesUpdateRequired`: tap "Update DAT app on glasses" (Meta AI → App connections).
- Registration fails right away: Developer Mode off, account not verified (Dec 9+), or Meta AI app too old.
- Wake word never fires: Settings → try a more distinctive phrase; check the live transcript line under the status; make sure the
  audio route (Settings → Diagnostics → Show audio route) says input is the glasses (Bluetooth HFP).
- 401/403 spoken: wrong key. 404: wrong model name. 429: no credit.
