# APIObservabilityKit

## Install

**Swift Package Manager (recommended):** in Xcode choose File > Add Package
Dependencies, enter `https://github.com/techHunting-Pegasus/ApiobservailtyKitiOS`,
pick branch `main`, and add the `APIObservabilityKit` library to your app target.
A local copy of this folder works too (Add Local...). Requires iOS 17.6+.

With SPM, the dSYM Run Script line becomes:

```sh
"${BUILD_DIR%/Build/*}/SourcePackages/checkouts/ApiobservailtyKitiOS/scripts/run-dsym-upload"
```

**XCFramework:** see "Build the XCFramework" at the end of this file.

**Using an AI coding agent?** In the dashboard open your project > Settings >
"Download AI setup guide" and give the file to Claude, Codex or Cursor.

## Capture requests from your app

Start the framework once during app startup, before creating your networking
sessions. To capture only your own API and exclude analytics requests such as
Youbora, specify the exact API host names:

```swift
import APIObservabilityKit

APIObservability.shared.start(configuration: .init(
    apikey: "YOUR_MONITORING_API_KEY",
    sensitiveHeaders: ["authorization", "cookie", "set-cookie", "x-api-key"],
    sensitiveBodyKeys: ["password", "token", "access_token", "refresh_token"],
    includedHosts: ["api.menaflix.com"]
))
```

`includedHosts` matches exact host names, ignoring case. Add any other API hosts
you want to observe. An empty set keeps the existing behavior of observing all
HTTP/HTTPS hosts except `ignoredHosts` and the monitoring endpoint. Ignored hosts
take precedence. Filtering controls logging; other requests still run normally.

For a generic networking class such as `HTTP`, create and reuse an explicitly
configured session:

```swift
private static let observedSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 30
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration:
        APIObservability.shared.configureURLSessionConfiguration(config))
}()
```

Use `observedSession.dataTask(with: request)` in both `doGet` and `doPost`.
Alternatively, in your existing `doGet`, replace only the session creation:

```swift
let observedConfig = APIObservability.shared.configureURLSessionConfiguration(config)
let urlSession = URLSession(configuration: observedConfig)
```

The helper copies the configuration, keeps its settings and other protocol
classes, and installs the interceptor once. Existing sessions must be recreated
to use the new configuration. Keep your original request URL, method, headers,
and body construction. Redaction affects the captured logs; the server receives
the original header and body values.

Match request and response entries by Request ID and URL. Concurrent SDK calls
can appear between your own console messages. A GET request without a payload
normally logs `Body: nil`. Response bodies are captured as received from the
server, before application-level decoding or decryption in `doParse`.

## Safety defaults (Phase A)

- **Redaction is on by default.** Without passing anything, these headers are
  masked: `authorization`, `proxy-authorization`, `cookie`, `set-cookie`,
  `x-api-key`, `api-key`, `x-auth-token`, `x-access-token`; and these JSON or
  form-body keys: `password`, `token`, `access_token`, `refresh_token`,
  `id_token`, `authorization`, `api_key`, `apikey`, `secret`, `client_secret`.
  Passing your own `sensitiveHeaders` / `sensitiveBodyKeys` replaces the
  defaults; use `APIObservabilityConfiguration.defaultSensitiveHeaders.union([...])`
  to extend them. URL-encoded form bodies are redacted too.
- **`logToConsole`** (default `true`) is a master switch for all SDK console
  output. Set it to `false` in Release builds:
  `logToConsole: false`.
- **Logs survive an app kill.** Pending logs are saved as small files in
  `Application Support/APIObservability/pending-logs` (excluded from backup,
  protected until first unlock) and uploaded on the next launch. The queue is
  capped at 500 logs / 5 MB; the oldest are dropped first.
- **Retries back off.** Network errors, 408, 429 and 5xx retry after the
  upload interval doubled per failure (max 5 minutes, with jitter). Other 4xx
  responses (for example an invalid key) drop that batch instead of retrying
  forever.
- `start`, `stop` and `configuration` are thread-safe, and automatic upload
  works even when `start` is called from a background thread.

## Console and upload controls

Console output and monitoring payloads have independent field controls:

| Field | Print to console | Include in monitoring upload |
| --- | --- | --- |
| Request headers | `logRequestHeaders` | `uploadRequestHeaders` |
| Request body | `logRequestBody` | `uploadRequestBody` |
| Response headers | `logResponseHeaders` | `uploadResponseHeaders` |
| Response body | `logResponseBody` | `uploadResponseBody` |

All four upload field settings default to `true`, independently of the console
settings. `uploadLogs` is the master switch for monitoring uploads. Disabling an
upload field omits that field from the JSON sent to the monitoring server; URL,
method, status, timing, errors, and configured user/device metadata remain.

For example, hide response bodies in the console but upload all four fields:

```swift
APIObservability.shared.start(configuration: .init(
    logResponseBody: false,
    uploadLogs: true,
    maxBodySize: 100_000_000,
    interval: 10,
    batchSize: 1,
    apikey: "YOUR_MONITORING_API_KEY",
    includedHosts: ["api.menaflix.com"],
    uploadRequestHeaders: true,
    uploadRequestBody: true,
    uploadResponseHeaders: true,
    uploadResponseBody: true
))
```

All captured API completions are eligible for upload, including non-2xx HTTP
responses and network errors. `includedHosts` and `ignoredHosts` still apply.
Body capture remains subject to `maxBodySize`, text decoding, and configured
redaction; oversized bodies are replaced with an omission message. Network
failures may have no response headers or body. Response content is captured
before your app decrypts it. Upload delivery still requires the monitoring server
to accept the payload and API key.

Set `uploadLogs: false` in the startup configuration for console-only debugging.
Background sessions are not supported by this URLProtocol integration.

## How a captured request is sent

```
app's URLSession -> APIObservabilityURLProtocol -> ForwardingSession -> server
                                                        |
                       logins, certificates, redirects  v
                                              the app's own delegate
```

The SDK sends the request itself, through a copy of your session's configuration. So your
cookies, cache, timeouts and connection reuse work as they do without the SDK.

**If your session has a delegate** that handles logins, certificates (SSL pinning) or
redirects, pass it here too:

```swift
let config = APIObservability.shared.configureURLSessionConfiguration(.default, delegate: self)
let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
```

- Without `delegate:`, iOS's normal handling is used: a pinned or self-signed certificate is
  then checked by iOS only, and logins and redirects do not reach your delegate.
- If you give URLSession a `delegateQueue`, pass the same one here.
- A delegate given per request (`data(for:delegate:)`) needs nothing extra.
- Your delegate gets your own task, but the `session` argument is the SDK's.
- Call the helper last, after all other changes to the configuration. It adds the header
  `X-APIObservability-Session`, which the SDK removes before sending. Setting
  `httpAdditionalHeaders` afterwards deletes it, and the session then uses the shared cookies.
  Requests the SDK does not capture (`ignoredHosts`, after `stop()`) carry this random id.
- Create a session once and reuse it. The SDK remembers the 50 last used sessions; an older one
  still works, but starts without its cookies.
- With both request body switches off, the SDK keeps no copy of the body, so a POST that the
  server redirects (307/308) or answers with a login request cannot be sent again.

Errors in the logs end with their code, e.g. `The request timed out. [NSURLErrorDomain -1001]`.
Requests cancelled by the app end with `[NSURLErrorDomain -999]`; the dashboard does not count
them as errors.

## Analytics (Firebase-style events)

`APIAnalytics` is independent of network logging; start either or both.

```swift
APIAnalytics.shared.start(configuration: .init(
    apiKey: "YOUR_API_KEY",
    debug: false,            // true = every event is sent immediately (live debug view)
    flushInterval: 30,       // seconds between batch uploads
    batchSize: 20            // upload as soon as this many events are pending
))

APIAnalytics.shared.logEvent("add_to_cart", parameters: ["sku": "A1", "price": 9.99])
APIAnalytics.shared.setDebugEnabled(true)   // switch at runtime, e.g. from a debug menu
APIAnalytics.shared.flush()                 // optional: upload pending events now
```

Events go to `POST /api/v1/analytics/events` with the `X-API-Key` header.

- **Debug on:** each event is uploaded right away with `debug: true` and a
  `debugDevice` (stable id plus `debugDeviceName`, or the device name).
- **Debug off:** events upload when `batchSize` is reached, every `flushInterval`,
  and when the app goes to the background.
- Pending events are saved to disk and survive an app kill. Network errors,
  408, 429 and 5xx are retried on the next flush; other 4xx responses drop the batch.
- Event and parameter names: letters, digits and `_`, starting with a letter,
  max 40 characters. Parameter values: `String`, `Int`, `Double`, `Bool`. A NaN or infinite
  number is left out (JSON cannot hold it); the event itself is still sent.

### Automatic events

Logged by the framework itself; the app needs no code.

| Event | When | Parameters |
|---|---|---|
| `first_open` | First launch after install | |
| `app_update` | App version differs from the last launch | `previous_app_version`, `app_version` |
| `app_open` | Launch and every return to the foreground | `source`: `launch` / `foreground` |
| `session_start` | Launch, and return after `sessionTimeout` (default 30 min) in the background | |
| `session_end` | A session timed out, or the previous run was closed or crashed (sent on the next launch, timestamped at its last activity) | `duration_ms`, `reason`: `timeout` / `app_closed` / `crash` |
| `screen_view` | A screen appears | `screen_name`, `screen_class` |
| `screen_duration` | A screen is left or the app goes to the background | `screen_name`, `screen_class`, `duration_ms` |
| `user_engagement` | App goes to the background | `engagement_time_ms` (foreground time) |
| `app_background` | App goes to the background | `foreground_duration_ms`, `session_duration_ms` |
| `app_crash` | Next launch after a crash | `crash_type`: `signal` / `exception`, `signal`, `exception_name`, `exception_reason` |

Handled errors are reported by the app: `APIAnalytics.shared.logError(error, context: "checkout")`
logs `app_error` (`error_domain`, `error_code`, `error_description`, `context`).

Crashes cannot be uploaded while the app dies, so a small marker file is written
and `app_crash` is sent on the next launch. The handlers call any crash reporter
installed before them (Crashlytics, Sentry, ...). Pass `autoTrackCrashes: false`
to install none. Force-quit and out-of-memory kills cannot be detected. Endless recursion
(stack overflow) is recorded on the main thread only.

### Screen tracking

UIKit view controllers are tracked automatically (`autoTrackScreens: true`).
Containers, Apple-internal controllers and generic `UIHostingController`s are
skipped. To rename a screen, or return `nil` to skip it:

```swift
extension CheckoutViewController: AnalyticsScreenNaming {
    var analyticsScreenName: String? { "Checkout" }
}
```

SwiftUI has no public screen lifecycle, so it cannot be tracked automatically
(Firebase has the same limit). Add one line to each screen:

```swift
var body: some View {
    List { ... }
        .trackScreen("Home")
}
```

The same screen reported twice within one second is logged once.

## Crash reports and readable stacks (dSYM)

With `autoTrackCrashes` on (the default), a crash is sent twice on the next launch:
the `app_crash` analytics event (unchanged), and a full crash report to
`POST /api/v1/crashes` on the same server as the analytics endpoint.

**What the report contains:** crash type, signal or exception name and reason,
the stack as raw addresses (up to 128), app version and build, iOS version,
device model, the analytics anonymous id, and the loaded binaries the stack
points into (name, UUID, load address, size). It has no user data. Each launch
saves its own list of loaded binaries, because the load addresses change on
every launch and the crash is reported by the next one. A report that cannot
be sent is kept (up to 10) and retried on the next launch with the same `crashId`.

**Why dSYMs:** a release build has no function names or line numbers, only
addresses. The backend turns them into `function (file:line)` with the dSYM
of the exact build (matched by UUID). Without the dSYM the issue still shows
up, but only with addresses.

### One-time setup: automatic upload after every build (like Crashlytics)

1. **Add `APIObservability-Info.plist` to the app target.** Copy
   `APIObservability-Info.example.plist` and fill in `API_KEY` and `BASE_URL`
   (e.g. `https://api-observability-backend.onrender.com`). The file holds your
   project key, so add it to `.gitignore`.
2. **Add a Run Script build phase** to the app target, as the last phase:
   ```sh
   "${SRCROOT}/path/to/ApiobservailtyKitiOS/scripts/run-dsym-upload"
   ```
   With User Script Sandboxing on, add these Input Files so the script may read them:
   ```
   ${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}/Contents/Resources/DWARF/${TARGET_NAME}
   $(BUILT_PRODUCTS_DIR)/$(INFOPLIST_PATH)
   $(BUILT_PRODUCTS_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/APIObservability-Info.plist
   ```
3. **Release → Debug Information Format = "DWARF with dSYM File"** (Build Settings).
   This is Xcode's default for Release; Debug uses plain DWARF and makes no dSYM.

The script never slows down or fails a build. It starts the upload in the
background, waits up to 30 s for Xcode to write the dSYM, uploads every `.dSYM`
in the build folder (the app and its embedded frameworks), and skips UUIDs already
uploaded to the same backend and project (API key). The build log shows one line with the log file:
`~/Library/Logs/APIObservability/dsym-upload.log`. A configuration without
dSYMs prints a `note:`. A missing plist prints a `warning:`, and the build
continues. `APIOBS_API_KEY` / `APIOBS_URL` environment variables override the plist.

### Manual upload (fallback, CI, App Store "Download dSYMs")

```sh
scripts/upload-dsyms.sh --url https://your-backend --api-key <key> --path <.xcarchive | .dSYM | folder>
```

It prints each dSYM's UUID and the server's answer. The key and URL can also come
from `APIOBS_API_KEY` / `APIOBS_URL`, and the key is never printed. It exits 0 even
when an upload fails, so an archive never breaks; add `--strict` to fail instead.
In an Archive post-action it finds the archive's dSYMs by itself.

### Check it in the dashboard

**Settings → Debug symbols** lists the uploaded dSYMs (binary, UUID, architecture).
A crash issue then shows the readable stack, e.g. `SIGTRAP in static
DebugCrashTest.crashNow()`, `DebugCrashTest.swift:43`. When a dSYM is missing,
the issue lists the missing UUIDs.

### Test crash reporting

```sh
bash scripts/test-crash-reporting.sh
```

This covers marker parsing (old and new format), loaded-image capture, payload
building, the 10-file pending cap, upload keep/delete rules, and a real SIGSEGV
in a child process. In `observerdemo` (Debug only), launch with
`-APIObsLocalE2E -APIObsCrashTest` to send to the backend in the demo's
git-ignored `APIObservability-Info.plist` and crash 3 s after launch. The
**Crash test** button does the same crash.

## Performance monitoring

`APIAnalytics.start` also watches the app's memory, CPU and battery, and finds
leaked screens, CPU hotspots and hangs with the class / file / line behind them.
It is on by default; nothing else is needed in the app.

```swift
APIAnalytics.shared.start(configuration: .init(
    apiKey: "obs_xxx",
    autoTrackPerformance: true,   // default: samples, hotspots, hangs, leaks, battery
    performanceProfiling: false   // default: allocation tracking, see below
))
```

- `autoTrackPerformance` (default `true`): a resource sample every minute plus the
  detectors below. Set `false` to turn all of it off.
- `performanceProfiling` (default `false`): memory hotspots with the allocating
  file:line. It uses `malloc_logger`, an undocumented libmalloc hook, so use it in
  **Debug and TestFlight builds only. Never enable it in App Store builds.**

### What is measured

| Kind | When | Value | Where in the code |
|---|---|---|---|
| Sample (Memory / CPU / Battery charts) | every 60 s | MB, %, %/h | the screen on display |
| `leak` | a popped / dismissed view controller still alive 3 s later | – | exact: class, its file:line, where it was created |
| `cpu_hotspot` | app CPU ≥ 70 %: 20 samples of the busiest thread, 50 ms apart | % | exact: the hottest app line |
| `hang` | main thread stuck ≥ 2 s. An app killed while frozen reports it on the next launch, with `app_killed` and 2,000 ms (the real length is unknown) | ms | exact: what main was running |
| `memory_spike` | footprint ≥ 50 % of the limit, or +150 MB in 5 s | MB | what main was running at that moment |
| `memory_warning` | iOS memory warning | MB | what main was running at that moment |
| `memory_hotspot` | only with `performanceProfiling`: ≥ 5 MB live from one stack | MB (estimated) | exact: the allocating line |
| `battery_drain` | ≥ 20 %/h for ≥ 10 min unplugged (once per hour per screen) | %/h | screen only (iOS gives no per-line battery data) |
| `cpu_exception`, `hang` | from MetricKit (iOS), usually on the next launch | CPU s, ms | exact, from Apple's stack |

The dashboard's **Performance** page has four tabs: **Memory** (chart, heaviest
screens, spikes / warnings / hotspots), **CPU** (chart, hotspots, hangs), **Battery**
(drain chart, Low Power Mode and thermal state, drain issues) and **Leaks**.

Honest limits:
- A memory spike or warning shows the main thread's stack at that moment: what was
  running, not necessarily the line that allocated. The allocating line needs
  `performanceProfiling`.
- Leaks cover view controllers (UIKit and `UIHostingController`). SwiftUI views are
  structs and cannot leak by themselves; other object leaks are not detected in v1.
- The Simulator has no battery: level and drain are empty there.
- The screen is the one analytics last logged (`screen_view`); a SwiftUI screen
  needs `.trackScreen("Name")` to be named.

### Overhead and privacy

- One serial background queue (QoS utility). The main thread only runs a tiny
  block once a second (the hang watchdog), one block per minute (battery level),
  and the 3 s leak check after a screen closes.
- Cheap checks every 5 s (two Mach calls); stack sampling only when CPU is high,
  at most once a minute.
- Data waits on disk (max 2,000 samples, 50 reports) and is uploaded every 5
  minutes, at launch and when the app goes to the background.
- No user content is collected: only numbers, class names, screen names and code
  addresses (turned into file:line on the server with your dSYMs).

### Test performance monitoring

```sh
bash scripts/test-performance.sh
```

Covers the Mach readers, stack capture of a real thread, CPU hotspot grouping,
the hang watchdog, the leak rules, the allocation tables (and the real
`malloc_logger` hook on macOS), MetricKit JSON, battery drain math, payloads,
store caps and upload keep/delete rules. In `observerdemo` (Debug only) the
buttons **Leak a screen**, **Burn CPU 5 s**, **Allocate 300 MB** and **Block main 3 s**
create each problem; launching with `-APIObsLocalE2E -APIObsPerfTest` runs all four
automatically against the local backend.

## Player Observer (AVPlayer playbacks per user)

`APIAnalytics.start` also watches every `AVPlayer` in the app: `AVPlayerViewController`,
SwiftUI `VideoPlayer`, `AVPlayerLayer` and `AVQueuePlayer`. No player code is needed.
Each playback becomes ONE small summary (about 2-3 KB) that the dashboard shows under
**Project > a user > Player Observer**:

- green: played normally
- yellow: long buffering (one buffer over 5 s, or over 15 s in total)
- red: a player error, explained in plain words ("HTTP 404: the video file was not found")

```swift
// Optional: who is watching. Saved across launches; nil = guest (shown by device ID).
APIAnalytics.shared.setUserId("user_42")      // at login, your own account ID (not an email)
APIAnalytics.shared.setUserId(nil)            // at logout

// Optional: a readable name for the video. Call it after creating the player
// (or after replaceCurrentItem) and before or right after play().
let player = AVPlayer(url: videoURL)
APIAnalytics.shared.setPlayerContent(player, id: "movie_123", title: "Big Buck Bunny")
player.play()
```

Turn it off with `APIAnalyticsConfiguration(apiKey: ..., autoTrackPlayers: false)`.

### What is sent per playback

Content ID and title, the video URL **without its query string and with token-like path
segments replaced by `:token`**, the screen, startup time, watch time, buffer count /
total / longest, the error (domain, code, underlying error, HTTP status from the item's
error log), the end reason (`ended`, `replaced`, `closed`, `error`, `app_backgrounded`,
`app_killed`), and at most 30 key events for the timeline (first frame, buffers ≥ 1 s,
seeks, pauses, warnings, errors). Nothing is sent per second.

### How it works

```
AVPlayer hooks (play / setRate / playImmediately / replaceCurrentItem) -> PlayerMonitor.track(player)
PlayerObserver (KVO timeControlStatus, currentItem, item status + notifications)
   -> PlayerMonitor (one serial utility queue) -> PlaybackSummary per player
   -> playback ends -> PlayerStore (disk, max 300) -> PlayerUploader (20 per POST)
```

- The hooks call the original AVPlayer method first, so the app's behaviour never changes.
- A running playback is checkpointed to disk every 60 s; if the app is killed it is
  sent on the next launch as `app_killed`.
- A player that is prepared but never asked to play is not reported.
- An item the app replaces within 2 s, before any frame and without an error (for example
  a new item after a DRM or token refresh), is not reported, so one video does not show
  extra 0 s rows. Longer startup waits, errors and anything that showed a frame are reported.
- `playImmediately(atRate:)` starts tracking just like `play()`.
- The screen of a playback is the app's own screen: `AVPlayerViewController` (and its
  subclasses) and overlays from Firebase In-App Messaging (`FIRIAM...`), Google Mobile Ads
  (`GAD...`) and Google IMA (`IMA...`) are not logged as screens. In SwiftUI, add
  `.trackScreen("Name")` to the screen that shows the player.
- Uploads go to `POST /api/v1/player/playbacks` on the analytics host; failures retry
  with backoff (5 s up to 10 min). 2xx and 4xx (except 408/429) delete, others keep.
- Over 300 pending playbacks (long offline), the oldest healthy ones are dropped first.

### Test the Player Observer

```sh
bash scripts/test-player.sh
```

Covers URL cleaning, error details, the buffering / seek / startup rules, the dropped
instant replacements, the ignored overlay screens, the 30-event cap, the disk store and checkpoints, the uploader (batches of 20, keep/delete rules,
backoff), the user ID, content tags, and a live `AVPlayer` playing a real audio file
(ended), a broken file (error) and a player started only with `playImmediately(atRate:)`. In `observerdemo`, **Player test** opens a screen with
a good stream, a 404 and a bad host, plus "Log in as user_42" / "Log out".

## User logs (realtime and saved, with `print`)

In the dashboard a project opens as a list of its users; a user opens every page with only
that user's data, plus **Realtime logs** and **Saved logs**. The logs need no code:

| Source | How |
|---|---|
| `print`, `NSLog` | Captured from stdout / stderr; Xcode's console still shows them |
| API calls, events, screens, player, performance, crashes, network changes | Added by the SDK |
| `APILog.debug / info / warning / error("...")` | Optional, for a level. `os_log` and `Logger` cannot be captured |

```swift
APIAnalytics.shared.setUserId("user_42")   // or pass appUserId (and appUserEmail) to APIObservabilityConfiguration
APILog.error("Payment failed")
```

Turn it off with `APIAnalyticsConfiguration(apiKey: ..., captureLogs: false)`.

### Turn the whole SDK on or off per user

Your app decides (its server, remote config, a silent push). While it is off, nothing is
captured or sent. `start` may be called any time later, and again after `stop`:

```swift
APIObservability.shared.start(configuration: ...)   // on (main thread)
APIAnalytics.shared.start(configuration: ...)

APIAnalytics.shared.stop()                          // off
APIObservability.shared.stop()
```

`observerdemo` has `isSDKEnabled` in `observerdemoApp.swift` in place of such a check.

### Debug toggle in the dashboard

The answer of each log upload tells the SDK whether **Debug** is on for this user. While it is,
events are sent at once (`liveDebug`), shown in the Debug view and counted in Analytics.
It is different from `debug: true` in the configuration, whose events are not counted.
It needs `captureLogs` and an open app.

### How it works

```
print / NSLog -> ConsoleCapture (dup2 to a pipe) -+
SDK sources, APILog ------------------------------+-> UserLogs: LogRateLimiter -> LogMasker -> UserLogStore
                                                       every 2 s, only when lines wait: UserLogUploader -> POST /api/v1/user-logs/batch
```

- All work runs on background queues; there is no timer while nothing is logged.
- At most 200 lines per second (the number of dropped lines is logged), 8,000 characters per line.
- Passwords, tokens, cookies, API keys and JWTs become `******` before a line is saved. This works
  by pattern, so still do not print secrets.
- Lines are on disk at once: the last prints before a crash are sent on the next launch. Offline, the
  newest 5 MB are kept. Failed uploads are retried after 2 s, 4 s, ... up to 60 s.
- The SDK's own console messages go past the capture, otherwise an upload message would be uploaded again.

### Test the user logs

```sh
bash scripts/test-user-logs.sh
```

In `observerdemo`, **Print test logs** writes one `print`, one `NSLog` and one `APILog` line.

## Source code snippets and AI fix suggestions (optional)

With the app's source uploaded, the dashboard shows the lines around each crash
or performance problem, and an "Explain and suggest a fix" button. Source
upload is **off** until you turn on **Upload source code at archive** in the
project's Settings.

Add it as an Archive post-action (the dSYM upload above keeps running as it is):
Edit Scheme → Archive → Post-actions → New Run Script Action, "Provide build
settings from" = your app:

```sh
mkdir -p "$HOME/Library/Logs/APIObservability"
"${SRCROOT}/path/to/ApiobservailtyKitiOS/scripts/upload-source.sh" > "$HOME/Library/Logs/APIObservability/source-upload.log" 2>&1
```

Or by hand: `scripts/upload-source.sh --archive MyApp.xcarchive --src /path/to/MyApp`
(`--dsym <.dSYM>` instead of `--archive` for a single build). It reads `API_KEY`
and `BASE_URL` from `APIObservability-Info.plist`, like `run-dsym-upload`.

**Debug / simulator builds:** `run-dsym-upload` also uploads the source for every
ordinary build that makes a dSYM (not Archive, which uses the post-action), in
the same background job, so simulator crashes show code too. Log:
`~/Library/Logs/APIObservability/source-upload.log`. If a crash's build has no
uploaded source, the dashboard shows the latest uploaded build's file instead,
labelled "Source from another build, may differ".

- **Sent**: only `.swift .m .mm .h .c .cpp` files under SRCROOT, linked to the
  build's dSYM UUIDs. Files the server already has (same sha256) are not sent again.
- **Never sent**: `Pods`, `Carthage`, `.build`, `DerivedData`, `build`, test
  folders (`*Tests`), `.git`, `node_modules`, plists, xcconfigs, `.env*`, keys,
  and anything matching a line of `SRCROOT/.obsignore` (globs, e.g. `Generated/`).
- **Secret scan**: a file with a private key block, a hard-coded
  key/secret/token/password string, or a 32+ character hex/base64 literal is
  skipped, and the reason is printed.
- It always exits 0 (an archive never fails because of it); on failure it
  prints a warning and how to run it again.

Test it (local recording server, no network): `bash scripts/test-upload-source.sh`.

## Release Monitor (automatic on every Archive)

Every Xcode **Archive** shows up on the project's **Releases** page in the
dashboard with the app version and build number, the last git commit (hash,
message, date and time), its author's name and email, the branch, and whether
there were uncommitted changes. Each release also shows how many crash and
performance reports came from that exact version and build.

**Setup: none.** `run-dsym-upload` (the Run Script phase from the dSYM section)
calls `scripts/report-release.sh` in its background job when `ACTION=install`
(Archive). Ordinary builds and Runs are not reported. Log:
`~/Library/Logs/APIObservability/release.log`.

Or by hand / from CI: `scripts/report-release.sh --archive MyApp.xcarchive --src /path/to/MyApp`
(`--version 1.2.0 --build 45` when there is no archive).

- **Same version and build archived again** updates the one entry: the newest
  commit wins, build UUIDs are merged, and "archived N times" goes up.
- **No git** (or no commit yet): the release is still saved with version and build.
- **Detached HEAD on CI**: the branch comes from `GITHUB_HEAD_REF`,
  `GITHUB_REF_NAME`, `CI_COMMIT_REF_NAME`, `BITRISE_GIT_BRANCH` or `CI_BRANCH`.
- **Privacy**: the author email is personal data. Turn off **Record commit
  author email** in the project's Settings and the server drops it before saving.
- It always exits 0 (an archive never fails because of it); on failure it
  retries 3 times, then prints a warning and how to run it again.

Test it (local recording server, no network): `bash scripts/test-report-release.sh`.

## Run networking regression tests

```sh
bash scripts/test-networking.sh
```

The tests run production networking code on macOS against a local echo server.
Only UIKit device metadata is substituted. They verify custom sessions, host
filtering, GET/POST preservation, request IDs, redaction, disabled capture, and
disabled uploads without contacting production APIs. They also verify actual
monitoring JSON and console output for all 16 upload field combinations, with
opposite console settings, and upload of a failed HTTP response.

## Run transparency tests (the app must not notice the SDK)

```sh
bash scripts/test-transparency.sh   # on macOS, about a minute; not next to other tests
```

Runs the same requests once without and once with the SDK and compares what the app gets:
cookies, logins, certificates, redirects, POST bodies, cache, connections, timeouts. Any
difference fails the test. Then it checks that the logs are right.

`bash scripts/test-analytics.sh` tests the pending events on disk and numbers JSON cannot hold.

## Run host safety tests (the SDK must never crash the app)

```sh
bash scripts/test-host-safety.sh                  # all groups, on macOS, about a minute
SANITIZE=thread bash scripts/test-host-safety.sh cancel   # also reports data races
bash scripts/test-host-app.sh                     # whole SDK in a small app, needs one booted simulator
```

| Group | What goes wrong in the test |
| --- | --- |
| `network` | The network changes while requests are being recorded |
| `cancel` | 6,000 requests, half of them cancelled, with the SDK's server down |
| `answers` | Empty, broken and extreme JSON answers |
| `bodies` | Request bodies with numbers that are too large and very deep nesting |
| `logs` | A saved log file that can be neither read nor deleted |

What the SDK does in these cases:

- State shared by `stopLoading` and the URLSession callbacks is read and changed under `stateLock`,
  because a cancelled request runs both at the same time.
- A body nested more than 64 levels is sent as `[Body omitted: nested too deep]`. Apple's JSON parser
  overflows the small stack of a background thread on such bodies.
- A damaged log file or a full disk makes the uploader wait or stop; it does not try again at once.

Known limit: the SDK is tested in the app itself, not in app extensions.

## Build the XCFramework

The framework can be built for both physical iOS devices and the iOS Simulator
as one distributable XCFramework. Requires Xcode with the iOS and iOS Simulator
SDKs installed.

From the repository root, run:

```sh
bash scripts/build-xcframework.sh
```

To preserve an existing build, pass a new output path:

```sh
bash scripts/build-xcframework.sh build/APIObservabilityKit-fixed.xcframework
```

The output is `build/APIObservabilityKit.xcframework`. Add that XCFramework to
your app target in Xcode and import the module with:

```swift
import APIObservabilityKit
```

The script creates Release archives for generic iOS and generic iOS Simulator
destinations, then combines them. It does not sign the framework; the consuming
app is signed when it is built.
