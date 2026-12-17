# Changelog

Notable user-facing changes to Erebrus AI are documented here.

## 1.1.6+8 — 2026-12-18

### Chat

- **Stop button.** While a reply is being generated, Send becomes Stop.
  Stopping keeps the partial answer, marks it as stopped rather than failed,
  and frees an on-device model's working memory. During a long prompt, Stop
  can take a few seconds to respond.
- **Network replies can't hang.** A remote model that sends nothing for
  2 minutes before its first token, or for 60 seconds between tokens, ends
  the reply with an error instead of locking the chat until restart.
- **On-device chats remember the conversation.** Local models used to see
  only the newest message. They now get the earlier turns, trimmed to what
  fits the model's context, and a desktop serving other devices passes their
  history through instead of dropping it.
- **Errors stay out of the conversation.** An error shown in the chat is no
  longer sent back to the model as one of its earlier answers.
- **Smoother streaming.** Long replies update once per frame instead of on
  every token.

### Your data

- **Chats survive a crash.** Chats, personas and the workspace cache are
  written to a temporary file and then swapped in, so a crash mid-save can't
  leave a broken file. An answer in progress is saved every few seconds, and
  one interrupted by a crash loads as finished instead of "generating"
  forever.
- **Chats moved to private storage.** On iOS, chats and transcripts were in
  the folder the Files app shows, and on Android 9 with storage permission
  in `/sdcard/ErebrusAI`. They now live in the app's private storage, and
  existing files move there on the first launch. Only models stay in a
  visible folder.
- **Phones let go of big models before the system closes the app.** On a
  memory warning, or when the app goes to the background while it is not
  serving other devices, the answer in progress is stopped and saved and the
  on-device model is unloaded.

### Web tools

- **The model asks before opening a page you didn't give it.** `fetch_url`
  opens pages from your message or this turn's search results without
  asking. Any other address, and any address with a username in it, shows
  **Open this page?** with **Allow once**, since anything in the address is
  sent to that site.
- **Web tools can't be steered onto your network.** A site name that
  resolves to a public address when checked and to a local one when
  connecting (DNS rebinding) no longer reaches your router or other local
  devices: the request goes to the exact address that was checked. NAT64 and
  6to4 addresses count as non-public.

### Local server and nearby devices

- **Loading and unloading models needs pairing.** A device that found your
  computer over mDNS can still chat with the models it has loaded, but
  loading or unloading a model now needs the key from Settings → Local
  server → Pair. A refused **Load** offers **Pair**, which opens the
  connection with **Scan QR**.
- **Rate limits use the real address.** The local server limits each device
  by its network address after checking its key, instead of trusting a
  header the device sets, so one device can no longer lock out the others.

### Model downloads

- **Downloads resume.** A model download that drops picks up where it
  stopped instead of starting over, and one that stalls for 60 seconds stops
  instead of waiting forever. The checksum is computed while the file downloads, and
  progress updates about ten times a second.
- **Every download is verified.** The older download path that saved a
  model without checking it is gone; onboarding uses the verified downloader
  too. Leftover partial downloads are cleaned up at startup.

### Build

- Third-party GitHub Actions are pinned by commit.

## 1.1.5+7 — 2026-12-15

### Nearby devices

- **A discovered device can be used from the main app** (#9). Before, a
  device found on the network showed ONLINE in Models → Network with no
  models and nothing to tap unless you had paired with it in onboarding.
  - Its card now says whether it is checking, not paired, unreachable or
    online, and lists the models it advertises before pairing.
  - Choosing a model pairs with the device and selects that model, as in
    onboarding. **Pair** opens the connection editor already filled in, and
    **Retry** checks an unreachable device again.
  - The "N nodes on your network" banner on Models → Local opens the
    Network tab.
- **Pairing reads the device's models again.** A device was asked for its
  models once, before it was paired, and kept the refused empty list. Saving,
  removing or turning off a connection now asks every discovered device
  again.
- **One card per device.** A device you paired appears once, as its saved
  connection, instead of beside a second, empty discovered card.
- **Pairing saves every model the device shares,** not only the one you
  chose, so the others can be selected without pairing again.
- **Errors say what went wrong.** Pairing and loading models used to show
  "Could not pair… Rescan or connect manually." or a raw
  `TimeoutException`. They now say whether the device did not answer or
  refused the connection, and what to check on it.

### QR pairing on phones

- **Scan QR** (#11) in onboarding step 04, in the connection editor, and on
  an unpaired device's card on Android and iOS. Scanning the code from the
  host's Settings → Local server → Pair fills in its address and key, and
  lists its models to choose from. Android asks for camera access the first
  time.

### Erebrus VPN

- **A device that does not answer behind a VPN gets a clear message** (#10).
  Erebrus VPN 1.1.0 and earlier send local network traffic through the
  tunnel, so a phone on the VPN cannot reach a computer on the same Wi-Fi.
  When a local device does not answer and a VPN is up, Erebrus AI now says
  so and how to fix it: in Erebrus VPN 1.1.1 or later, turn on
  Settings → Allow LAN access (on by default) and reconnect. On an older
  version, add Erebrus AI under Split tunneling → Bypass, or turn the VPN
  off.

## 1.1.4+6 — 2026-12-09

### Post-quantum readiness

- **Every remote model request picks a labelled path first.** Before a
  prompt leaves the device, the connection is labelled `pq_tunnel`,
  `tunnel`, `public_tls` or `local_plaintext`, or `blocked`. The decision is
  made where the connection opens, for every request, reconnect and redirect,
  never from a model reply or a server flag. HTTPS never falls back to HTTP.
- **Workspace quantum policy.** The app reads the workspace's
  `quantum_policy` from the gateway profile and caches it. Under `required`,
  remote inference goes only through a post-quantum WireGuard tunnel; public
  HTTPS inference is refused with `PQ_UNAVAILABLE`. `preferred` uses the
  tunnel when one is up. The cached policy is enforced from the first request
  after launch.
- **Plain HTTP only to this device or a paired host.** A private-looking
  address, a `.local` name or an mDNS advertisement is no longer enough on
  its own. A hosted provider's API key is never sent to an address that turns
  out to be this device or a LAN host.
- **The local server listens on this device only by default.** It used to
  listen on every interface. Settings → Serve models → **Listen on** picks
  one network so other devices can connect; until you choose one, other
  devices cannot reach this one. This is a change for anyone serving models
  to other devices on 1.1.3.

### Onboarding

- **Model setup is optional.** The fourth onboarding page now offers nearby
  models found on the network, a model download for this device, or a cloud
  provider, and **Skip for now** opens the app without a model. The app no
  longer sends you back to onboarding until a default model is configured.
- **Use a nearby model in one tap.** Choosing a model shared by another
  device pairs with that device, checks the model is still shared, saves the
  connection and selects the model. **Pair** and **Connect manually** open the
  connection editor already filled in.
- **Shared models are advertised as they change.** A device serving models
  updates its mDNS advertisement when models are downloaded, imported or
  removed, so nearby devices see the current list.

### iOS sign-in

The 1.1.3 TestFlight build could not sign in on iOS by any of three routes.
All three worked on macOS, and each turned out to be an iOS-only gap rather
than shared logic.

- **Apple sign-in failed with "Authorization error 1000".** The iOS target
  carried no entitlements file at all, so the app was never granted
  `com.apple.developer.applesignin` and `ASAuthorizationController` refused
  every request before showing a sheet. macOS has carried the same key in
  `Runner/Release.entitlements` since Apple sign-in was added, which is why
  only iOS was affected. The iOS target now has `Runner/Runner.entitlements`,
  wired into its Debug, Release and Profile configurations.

- **Google sign-in crashed the app.** Tapping the button terminated the
  process from `-[GIDSignIn signInWithOptions:]`. Android resolves its native
  OAuth client from the package name and signing certificate registered in the
  Google Cloud project, so only the server client id was ever configured; iOS
  has no such binding and needs the client id handed to it. Asked to sign in
  without one, GIDSignIn raises an Objective-C exception, which cannot be
  caught in Dart — so the failure was a crash rather than an error message.
  The app now reads `GOOGLE_IOS_CLIENT_ID` and passes it on iOS, and hides the
  Google button on iOS when it is not configured instead of offering a button
  that is fatal.

- **Google sign-in also needs its URL scheme on iOS.** GIDSignIn opens its
  OAuth redirect through the reversed client id scheme
  (`com.googleusercontent.apps.…`) and raises the same uncatchable exception
  when Info.plist does not register it. `scripts/write-google-ios-xcconfig.sh`
  writes the scheme from `GOOGLE_IOS_CLIENT_ID`, and TestFlight CI and
  `build-all-release.sh` run it; both CI workflows now pass
  `GOOGLE_IOS_CLIENT_ID`. Before signing in, the app checks that the scheme is
  registered, so a build made without it shows an error instead of closing.

- **Connect Wallet appeared to navigate back.** Reown AppKit's
  `openModalView()` calls `closeModal()` when it believes a modal is already
  open, and `closeModal()` pops the root navigator without checking that a
  modal route is on it — so with no sheet to dismiss it popped the sign-in
  page instead. AppKit can be left believing a modal is open when presenting
  one throws, which happens on iOS and not macOS because only the iOS path
  resolves the view from the stored context. Opening the wallet modal now
  rebuilds it instead of handing that state back to AppKit.

### Connections and the workspace policy

- **Hosted providers connect when one address hangs.** Requests to a hosted
  provider tried each DNS answer in turn and gave each the whole 10-second
  connection timeout. When the first answer hung (common with broken IPv6),
  the request failed before the next was tried. Answers are now tried as
  dart:io does for a host name: the next one starts 250 ms after the previous,
  or at once when it fails, and the first to connect is used.
- **A policy change applies to requests already starting.** A request was
  decided under the policy read before its DNS lookup. It is now decided
  after the lookup, and again once its connection is open, so a workspace
  that turns `required` stops it before anything is sent.
- **The policy is refreshed while the app stays open.** It was fetched only
  at launch and sign-in. It is now fetched again on resume, every 5 minutes
  while the app is open, and after accepting a workspace invite. An older
  response that arrives after a newer one does not replace it, so a `required`
  policy is not overwritten by an earlier `preferred`.
- **Sign-out forgets the workspace policy.** The cached policy belonged to the
  signed-out account and applied to whoever signed in next. Sign-out and
  another account signing in now clear it. The cache records which account it
  belongs to, so an expired or revoked session, and the same account signing
  in again, keep the policy in force (stale if the profile can't be fetched),
  and a launch still enforces it from the first request. A pasted or legacy
  session that later learns its gateway user id is still that account. A new
  session that names no account forgets the previous one.
- **Tighter path decisions.**
  - Plain HTTP to a public address is refused even inside a tunnel that
    routes everything.
  - A post-quantum tunnel address is tried first, and only addresses on the
    same path race each other. A faster public or local answer no longer
    wins over a slower tunnel one.
  - A connection whose path changed while it opened is refused and retried,
    rather than relabelled.
  - A hosted provider key keeps its protection across a same-origin redirect.
  - A refused scheme or an https-to-http redirect is refused before its host
    is looked up.
  - A TLS connection that finishes after the timeout is closed, not left open.
  - A stream the app stops reading no longer counts as an open connection.
  - The iOS build script reads `GOOGLE_IOS_CLIENT_ID` from `.env` as the app
    does: a later empty line no longer hides Google sign-in.

## 1.1.3+5 — 2026-12-03

### Android notifications

- **Downloads showed no notification at all on Android 13 and newer.** The app
  holds a `dataSync` foreground service while a model downloads or the local
  node serves, and Android requires such a service to post a notification.
  From Android 13 `POST_NOTIFICATIONS` is a runtime permission, and without it
  the system keeps the service running but shows its notice only in the Task
  Manager — never in the notification drawer. Nothing in the app asked for that
  permission on either path: the single request lived inside the legacy
  catalogue downloader, which package downloads and the serving toggle never
  reach. It is now requested once, from the tap that starts the service, which
  is where Android wants the prompt raised.

- **The download notification never moved.** It was written once when the
  download started and left alone until it ended, so it read
  `Downloading <model>` from 0% through 100% while the in-app progress bar
  advanced normally. Only the legacy catalogue path ever reported progress;
  package, Whisper and speech downloads called `startDownload` and
  `stopDownload` with nothing in between. All four report progress now, so the
  notification reads `Downloading <model> · 42%` and keeps up. Updates are
  collapsed to one per whole percent, so a fast connection no longer spends a
  platform-channel round trip on every network chunk.

- **The notification named the package, not the model.** Package downloads
  showed the raw model id — `Downloading smollm2-360m-instruct` — because that
  is the identifier the installer works in. The catalogue's display name is
  carried through now, so it reads `Downloading SmolLM2 360M Instruct`.

### Android 15 foreground-service limits

- **A long serving session could end in a crash.** `flutter_foreground_task`
  was pinned at 8.17.0, which overrides neither `Service.onTimeout` overload.
  From Android 15 the system gives all of an app's `dataSync` services six
  hours in any 24-hour period, then calls `onTimeout` and expects the service
  to call `stopSelf()` within seconds; if it does not, Android raises
  `RemoteServiceException` — "A foreground service of type dataSync did not
  stop within its timeout". The app targets SDK 36, so the cap applies, and the
  timer only resets when the user brings the app forward. A node left serving
  in the background past the budget was therefore killed by an exception
  rather than stopped.

  The plugin is now 11.0.3, which overrides both `onTimeout` overloads, stops
  the service cleanly, and passes an `isTimeout` flag to the task handler's
  `onDestroy`. Nothing in the project's Gradle setup had to move: it already
  runs ahead of what the upgrade asks for (AGP 9.0.1, Kotlin 2.3.20, Gradle
  9.1.0, and the `kotlin { compilerOptions { … } }` block the migration note
  describes). The only forced change was the checked-in iOS Swift Package
  aggregate, because the plugin gained Swift Package Manager support in 11.0.0
  and so now belongs in it.

- **The notification no longer thrashes after the system stops the service.**
  Once Android takes a timed-out service away, starting it again raises
  `ForegroundServiceStartNotAllowedException` — and the old code would have
  tried once per percent of progress for the rest of the download. Finding the
  service gone after we started it, while work is still in progress, is now
  read for what it is: the budget running out. The service is left stopped
  until the work ends, and the download itself carries on.

### Android release builds

- **Release builds now run R8.** `android/app/build.gradle.kts` carried a
  comment saying release builds already shrank and obfuscated code through
  "the Flutter Gradle plugin's defaults". They did not. There was no
  `buildTypes.release` block, so minification was off and every class shipped
  under its original name — which is what Play Console reports as DEX code
  optimisation below its threshold. `proguard-rules.pro` existed but no
  `proguardFiles` ever referenced it, so its Gson and notification keep rules
  had no effect either.

  `isMinifyEnabled` and `isShrinkResources` are on for both store flavors now,
  with `proguard-android-optimize.txt` and `proguard-rules.pro`. The keep rules
  gained what this app needs on top of the ones already there: `-dontwarn` for
  the Flutter embedding's optional Play Core references and for
  solana_mobile_client, whose adapter resolves its scenario classes
  reflectively, and a keep for annotated JNI entry points anywhere in the app.

  Dart code is unaffected either way: it ships as a native snapshot in
  `libapp.so` rather than as DEX, so Play's measurement never saw it.

- **The release workflow's mapping archive can work.** `release.yml` already
  zipped `build/app/outputs/mapping/*/mapping.txt` so a stack trace from a
  published APK can be read, under `set -euo pipefail`. R8 never ran, so that
  directory was never written and the step could only fail. Minification now
  produces the mappings it expects.

### Windows

- **The window could not be switched back to.** The app asked for
  `skipTaskbar` at startup so that a tray-owned app has no second launcher.
  That is the right request on macOS, where it means accessory mode and no Dock
  icon. On Windows the single flag behind it, `WS_EX_TOOLWINDOW`, also takes
  the window out of Alt+Tab — so switching away from a *visible* window left
  nothing to switch back to. The app stayed open behind everything else and
  reappeared only once the windows in front of it were moved or closed (#3).

  The flag is now asked for on macOS only, so a visible window on Windows
  always keeps its taskbar button and its Alt+Tab entry. Nothing is given up by
  leaving it off there: hiding to the tray hides the window outright, and
  Windows gives taskbar buttons only to visible windows, so the button goes
  away with the window and comes back with it. macOS keeps accessory mode
  exactly as before.

## 1.1.2+4 — 2026-11-02

### Model catalog

- Supports the 60-model catalog (2026.11.02). Onboarding and the model
  browser now follow the catalog's per-device recommendations for phones,
  laptops, desktops and gaming rigs, falling back to smaller bands when a
  pick does not fit the device's memory.
- Recommendations only name models the device can actually run. Previously
  a 32 GB Windows or Linux PC could be recommended an experimental model it
  could not download.
- Phones no longer offer a download for models that cannot fit in memory;
  the card shows **TOO LARGE** and the memory the smallest package needs.
- Recommendations list official/stable models first, then experimental
  packages, then uncensored (reduced-safety) community builds. Uncensored
  builds are labelled **UNCENSORED** and ask for confirmation before
  download in onboarding and the model browser. Experimental packages are
  labelled.
- Models whose only package needs a runtime this build does not include
  (such as the PrismML llama.cpp fork) are hidden instead of failing after
  download.
- Importing a GGUF that uses a quantization type the bundled runtimes cannot
  load (for example Q2_0) is refused up front. On Windows and Linux the
  TurboQuant runtime would otherwise misread such a file.
- Desktop: the download row no longer overflows for models that support GPU
  offload.

### Voice

- Two new local speech engines in Settings → Voice, running on sherpa-onnx:
  **Parakeet** (NVIDIA Parakeet TDT 0.6B v3, about 670 MB, 25 European
  languages with punctuation) and **Moonshine** (Tiny or Base, about
  120–290 MB, English only, sized for phones). Each download is pinned to an
  immutable revision and checked byte-for-byte against its SHA-256 before
  use.
- **Automatic** keeps the existing default — on-device system speech first —
  and, where that is unavailable, uses the best downloaded model for the
  device and language: Parakeet on laptops, desktops, gaming rigs and 12 GB+
  phones, then Whisper (Moonshine for English on phones).
- Choosing Parakeet, Moonshine, Whisper or System speech explicitly always
  wins when it can run. When it cannot (not downloaded, wrong language), the
  recording falls back to Automatic and the Transcribe screen says why,
  instead of failing.
- Parakeet and Moonshine recordings are split by voice activity, so saved
  transcripts carry per-utterance timecodes. Decoding runs off the UI thread
  and Cancel stops it immediately.
- The bundled sherpa-onnx and ONNX Runtime libraries add about 25 MB on
  iOS, 27 MB per Android ABI and 55 MB to the universal macOS app.

## 1.1.1+3 — 2026-10-30

### Sign-in

- Stay signed in: the app adopts the gateway's rotating refresh sessions and
  renews the access token in the background before it expires, instead of
  signing you out after 24 hours. Existing logins upgrade once, silently.
- Network errors, timeouts, rate limits and gateway errors no longer sign you
  out or clear account, organization or entitlement data. When a session
  cannot be renewed safely, Settings shows **Sign in again** and keeps your
  local data.
- A suspended account is signed out with a suspension message instead of
  "session expired".
- Sign-out revokes the session on the gateway, and says so when revocation
  could not be confirmed (for example while offline).
- Signing out or switching accounts mid-request can no longer show the
  previous account's data.
- Session credentials live in an app-specific Keychain/Keystore namespace,
  excluded from Android backups and device transfer.
- Android: launch no longer hangs when Android recreates the app in a process
  the background-serving service kept alive.
- Gateway requests identify the platform (Android, iOS or desktop), so the
  account activity log shows where you signed in.

### Builds and releases

- Push a `v*` tag matching `pubspec.yaml` to publish a GitHub Release: signed
  Play Store APK + App Bundle and dApp Store APK (certificates verified), Windows
  and Linux packages, a release manifest and SHA-256 checksums, with notes taken
  from this changelog. macOS joins once CI signing is configured.
- CI scans the git history for secrets and builds every platform again: Apple
  builds use Xcode 26+ (needed for on-device transcription), the generated
  Swift package is pinned to iOS 17 / macOS 14, Linux installs the GStreamer
  and app-indicator libraries, the Android NDK install no longer fails, and the
  Windows TurboQuant runtime install is completed when `flutter build` stops
  early.
- Apple CI builds run on macOS 26 runners with Xcode 26.4 or newer: the MLX
  runtime's Swift package needs Swift 6.3, and the older Xcode on macOS 15
  runners crashed resolving it. They also install Xcode's separately shipped
  Metal toolchain, which MLX needs to compile its GPU shaders, and trust its
  build plugin, which Xcode otherwise asks about interactively.
- The Android TurboQuant cross-compile no longer stops on a fresh checkout.
- The Linux and Windows runtime checks no longer depend on `llama-server
  --version` output, which reports this repository's commit instead of
  TurboQuant's; the pinned source is still verified by checksum.
- Failed build steps repeat their errors as workflow annotations, readable
  without signing in to GitHub.
- Android release builds are shrunk and obfuscated with R8 again (it was
  turned off when the store flavors were added, which Play Console flagged as
  1% obfuscation). The App Bundle carries its mapping file, and each GitHub
  Release attaches the mapping files for the APKs.

## 1.1.0+2 — 2026-09-29

### Sign-in fixes

- Android: resume the existing app when a wallet or browser returns the
  `erebrusai://` sign-in callback (`singleTask`), instead of starting a second
  app instance in the other app's task, which restarted the app mid sign-in.
- Close the sign-in page exactly once after a successful login; the email
  code sheet and Reown wallet modal no longer pop the home screen, which left
  a blank screen.
- Close the Reown modal before persisting the session, ignore duplicate
  wallet-connect events, and fail cleanly if the wallet disconnects before
  signing.
- Seeker/Saga: report a closed or missing wallet instead of waiting forever.
- Browser sign-in survives the OS killing the app while the browser is open
  (the anti-forgery state is persisted for 15 minutes).
- Gateway requests time out (15 s connect, 30 s response) with readable
  errors, and app launch no longer waits on the network to restore a saved
  session.
- Sign-out always completes even if the wallet disconnect fails.
- Cached organizations are scoped to the signed-in account and deleted on
  sign-out.

### Settings

- Redesign Settings as a searchable, sectioned surface (Account, General,
  Local server, Connections, Voice, Data, About): a two-pane layout on desktop
  and a drill-in section list on phones.
- Show the model resident in memory under General → Model memory, with
  one-tap Load and Offload.
- Buttons, toggles and values stay right-aligned beside their label when it
  fits on one line, and move under it (still right-aligned) only when they
  would squeeze it — so labels and buttons never wrap on small phones. The
  same rule applies to Models cards, Transcribe setup cards and Connections.

### Connections

- Add model connections for llama.cpp, Ollama, LM Studio, vLLM, other Erebrus
  nodes (by address), OpenAI, Anthropic, OpenRouter, and any OpenAI-compatible
  endpoint. API keys are stored in the system keychain.
- List a server's available models, choose which ones to use, or enter model
  IDs manually; an optional per-connection Max Tokens cap applies to requests.
- See live model memory state and load or offload models remotely on
  llama-server (router mode), Ollama, LM Studio, and Erebrus nodes.
- llama.cpp: detect router mode from `/props`; single-model servers show
  their model as loaded without Load/Offload. Router loads finish in the
  background, so the app follows the model to LOADED/FAILED; repeating a
  load or offload is treated as already done. Verified end to end against
  llama-server b11160 (list, load, streamed chat with history, offload).
- Connection models appear in Chat's model picker and in Models → Network;
  chats with network models now send recent conversation history.
- Erebrus nodes expose `POST /v1/models/load` and `/v1/models/unload`, and
  `/v1/models` reports each model's load state.

### Model loading

- On-device models load only when you press **Load** next to the model
  name in Chat, and **Eject** frees their memory. Selecting a model no
  longer loads it, sending to an unloaded model offers a Load action, and
  switching tabs no longer unloads it behind your back.
- The chat header shows the real state (NOT LOADED / LOADING / LOADED /
  GENERATING). The model picker and Models cards show LOADED only for the
  model in memory; other downloads show READY / DOWNLOADED.
- Remote models (Connections, LAN nodes) are used directly with no Load step.
  Remote devices using this Mac's LAN server still load models on demand.

### Chat formatting

- Assistant replies render Markdown instead of raw symbols: headings, bold,
  italic, strikethrough, inline code, links, bullet/numbered/nested/task
  lists, blockquotes, rules, tables, and fenced code blocks with a language
  label and Copy button. Citations like [2] are tappable and open their
  source. Replies are selectable, and partially streamed Markdown renders
  cleanly (an unfinished code block shows as code).

### Web search and tool calling

- New Settings → Tools: let tool-capable models search the web and read
  pages. Choose SearXNG (self-hosted, no key), Brave Search or Tavily (API
  key kept in the system keychain), results per search, and whether pages
  may be opened; "Test search" checks the setup.
- Chat has a globe button to turn web search on per chat. Connection models
  run an agent loop (up to 5 steps): each search or page read appears as a
  step under the answer, with numbered source chips matching [n] citations.
- Page reads only reach public sites; this device and private/local network
  addresses are refused, including via redirects. Tool output is framed as
  untrusted content for the model.
- Streamed chat requests no longer reuse a connection the server already
  closed ("Connection closed before full header"), which intermittently
  broke the request after a tool step. Verified live with llama-server
  (Qwen3-0.6B, `--jinja`), a real SearXNG instance, and real page reads.
- The composer footer now states where a message goes (on-device, network,
  or cloud provider) and which search service is used, replacing a
  hard-coded context counter.

### Voice

- Choose the dictation engine (automatic, system speech, or local Whisper),
  the Whisper model (Tiny, Base, Base English, Small, Large v3 Turbo), and
  the default dictation language; every model is checksum-verified.
- Toggle the read-aloud button on assistant responses and pick TTS voice,
  rate, and pitch from the Voice page.
- Transcribe follows Voice changes immediately (language, engine, speech
  model, downloads) instead of after a restart, and the Microphone row shows
  the real permission state.

### Desktop

- Run as a true menu-bar/system-tray app: closing the window hides it while
  keeping background services and the tray icon active.
- Remove the Dock/taskbar icon and use the tray icon as the sole way to reopen
  the window; quitting remains an explicit tray-menu action.

## 1.0.2+1 — 2026-08-19

### Authentication and sessions

- Preserve the HTTP status and gateway error code in authentication and
  organization API exceptions.
- Sign out safely when a bearer-authenticated request returns `401`, clearing
  the in-memory token and persisted session exactly once.
- Show “Your session expired. Please sign in again.” when an expired session
  moves the app into signed-out state.
- Revalidate stored authentication before restoring a session and whenever the
  app resumes.
- Keep users signed in after `403`, connectivity, and server failures so those
  errors remain recoverable.

### Model catalog

- Add a desktop catalog browser with a searchable model list and a dedicated
  details and download pane.
- Parse and display catalog-backed publisher, architecture, capabilities,
  context, usage guidance, limitations, license, provenance, runtime
  verification, and GPU-offload support.
- Present only packages compatible with the detected device and active
  inference backends, including verified GGUF and MLX variants.
- Keep imported models accessible from the desktop catalog and retain the
  compact card-based Models experience on mobile.
- Display the resolved Erebrus models-folder path on the Models screen.
- Omit mutable or unavailable metadata such as download counts, star counts,
  relative update age, remote README content, and fabricated model logos.

### Validation

- Add regression coverage for session expiry, structured API errors, catalog
  metadata parsing, desktop model details, folder-path visibility, and
  responsive Models layouts.
