# Fix the 17 known SDK issues

- **Status:** Draft
- **Size:** Large (5 phases, each can ship alone)
- **Platforms:** iOS (tvOS not checked)
- **Code checked:** branch `fix/sdk-crash-safety`, commit `a1ffcbf`

## 0. Do this first: the Mac is infected (found 31 Dec 2026)

This is not one of the SDK issues in code. It is active malware on the development Mac.

| Where | What was seen |
|---|---|
| `APIObservabilityKit.xcodeproj/project.pbxproj` (uncommitted) | Hidden "Provision Target Device" script and `A0EB231` setting. Runs on build. |
| `~/.zshrc` line 3 | Hidden command, runs on every new shell. Changed 31 Dec 12:13. |
| `.git/hooks/pre-commit` | Hidden command, runs on every commit. Changed 31 Dec 12:14. |
| User defaults domain `rwazux` | Stored payload that `.zshrc` reads. |

All committed branches that were checked have a clean `project.pbxproj`.

Until the Mac is clean: do not build this folder, do not commit, do not open new Terminal windows.

1. Disconnect the Mac from the network.
2. From another, clean device: change passwords and revoke GitHub tokens, SSH keys, cloud keys and API keys that were on this Mac.
3. Best option: erase the Mac and reinstall macOS, then clone the repo again. An earlier version of this malware had a root startup item, so removing single files may not be enough.
4. If you cannot reinstall: remove the four items above, check other repos for the same hook and project changes, then check again after a restart and an hour of use.

## 1. Goal
- **Problem:** the SDK changes how the host app's requests behave, can block the main thread, and loses some crashes and events.
- **Goal:** adding the SDK changes nothing the app or its user can see.
- **Success:** the same requests give the same result with and without the SDK, and no public call waits on the main thread.

## 2. Are the issues real?

"Reproduced" = run on 31 Dec 2026 on a Mac, from a clean copy of `a1ffcbf`, against a local server.
"Code" = confirmed by reading the code, not run by this check.

| # | Issue | Real? | How checked | Cause |
|---|---|---|---|---|
| 1 | Cookies lost | Yes | Reproduced: `sid=abc` became `none` | New ephemeral session, `APIObservabilityURLProtocol.swift:109` |
| 2 | App's login / pinning handler not called | Yes | Code | No challenge method, `:418-493` |
| 3 | Full disk fails POST | Yes | Code | Body spooled to disk, error fails the request, `:82-88`, `:158-190` |
| 4 | Main thread can wait | Yes | Code (`queue.sync`); 1,000 saves took 2.3 s here (report: 9.4 s) | `APIAnalytics.swift:101,152,244`, `AnalyticsEventStore.swift:38` |
| 5 | Answer delayed by logging | Yes | Code; time not measured again | `captureResponse` runs before finish, `:468` |
| 6 | New connection per request | Yes | Reproduced: 1 became 21 | `:112` |
| 7 | Some crashes missed | Yes | Code | No `SA_ONSTACK`, `AnalyticsCrashReporter.swift:79-87`; no MetricKit crash data, `MetricKitReceiver.swift:119-125` |
| 8 | NaN event blocks saving | Yes | Reproduced: 0 of 2 events saved | `AnalyticsModels.swift`, `AnalyticsValue.init?` accepts NaN |
| 9 | Cannot refuse redirect | Yes | Reproduced: redirect was followed | No redirect method |
| 10 | No error code | Yes | Code | `:337` |
| 11 | Token in URL not masked | Yes | Reproduced: `access_token=SECRET123` stored | `:314` |
| 12 | Bodies printed by default | Yes | Code | `logToConsole` defaults to `true` |
| 13 | API key in demo app and git | Yes (that it is the production key comes from the code comment) | Code | `observerdemo/observerdemoApp.swift:49,66` |
| 14 | 307 POST never finishes | Yes | Reproduced: no answer in 8 s | No `needNewBodyStream` |
| 15 | Caching off | Yes | Code | ephemeral session and `.notAllowed`, `:436` |
| 16 | Freeze ending in a kill not reported | Yes | Code | Report only when main answers, `HangDetector.swift` `pongReceived` |
| 17 | Cancelled requests saved as errors | Yes | Reproduced: saved as `cancelled` | `:468` logs before checking cancel |

Video lock: the code does call AVPlayer while holding a lock (`PlayerMonitor.track`). A real freeze from it is not proven.

## 3. Scope
**Do**
1. Phase 0: clean the Mac and replace the API key (13).
2. Phase 1: stop breaking and slowing requests (1, 2, 3, 5, 6, 9, 14, 15).
3. Phase 2: never block the main thread; console off by default (4, 8, 12).
4. Phase 3: catch missed reports and protect data (7, 10, 11, 16, 17).
5. Phase 4: test on a real iPhone and iOS 27.

**Do not do**
- Upload progress. Agreed earlier to leave it out.
- Background URLSessions. Not supported today.
- A rewrite of the capture method (see section 7).

**Later:** automatic capture of custom sessions.

## 4. Impact on the existing app
| Area | File | Change | Risk |
|---|---|---|---|
| Request forwarding | `Networking/APIObservabilityURLProtocol.swift` | Shared session, forward cookies, challenges, redirects; log after finish | High |
| Public API timing | `Analytics/APIAnalytics.swift` | No `queue.sync` in public calls | Medium: `start` then `stop` order |
| Event saving | `Analytics/AnalyticsEventStore.swift` | Group saves | Medium: events of the last second can be lost on a crash |
| Event values | `Analytics/AnalyticsModels.swift` | Drop NaN and infinite | Low |
| Console default | `Configuration/APIObservabilityConfiguration.swift` | `logToConsole = false` | Low: developers must turn it on |
| URL and error text | URL protocol, `Security/APILogSanitizer.swift` | Mask query values; add error code | Low: dashboard grouping changes |
| Crash and freeze | `AnalyticsCrashReporter.swift`, `MetricKitReceiver.swift`, `HangDetector.swift` | New cases | Medium: duplicate reports |

## 5. Must stay the same
- Public API names and signatures.
- Headers and body keys masked by default (`APIObservabilityConfiguration.swift`).
- `X-Request-ID` added only when the app did not set one (`APIObservabilityURLProtocol.swift:99`).
- The SDK never captures its own upload requests (`APIObservability.swift:72`).
- Saved events and logs from the old version are still read and sent.
- Cancelling a request while it completes does not crash (`stateLock`, `takeSession`).
- Deeply nested JSON and infinite numbers in bodies do not crash (`APILogSanitizer.swift`).
- Crash handlers of other tools are still called.

## 6. Design
No UI change.

## 7. Technical approach

**Options for requests**
| Option | Good | Bad |
|---|---|---|
| A. Keep `URLProtocol`, fix how it forwards (chosen) | Smaller change, bodies still captured | It stays in the middle. A custom session's own cookie store, cache and settings cannot be copied. No upload progress. |
| B. Only observe tasks (method swizzling) | Cannot change the app's requests | Large rewrite; response bodies are hard to capture for async/await and delegate sessions |

If step 1.1 shows that challenges or redirects cannot be passed to the app, stop and reconsider B.

**Phase 1 design**
- One shared forwarding session for the whole SDK, with one delegate object that routes callbacks to the right protocol instance by task id (fixes 6).
- Base it on `URLSessionConfiguration.default` with `protocolClasses = []`, so shared cookies, credentials and cache work (1, 15). Report the real cache policy instead of `.notAllowed`.
- Pass authentication challenges to the app with `client.urlProtocol(_:didReceive:)` and a challenge sender (2).
- Pass redirects with `client.urlProtocol(_:wasRedirectedTo:redirectResponse:)` (9, 14).
- Never write the body to disk. Small bodies (up to `maxBodySize`) are kept in memory and forwarded as data, so they can be sent again. Do not capture larger ones; the request goes through untouched (3, 14).
- Tell the app "finished" first, then mask and save on a background queue (5).

**Phase 2**
- Keep `debug` and "started" in a small lock-protected value. `start` and `stop` use `queue.async` (order is kept by the serial queue) (4).
- Save the event file at most once per second, and at once when the app goes to the background (4).
- `AnalyticsValue.init?` returns nil for non-finite numbers. The existing "parameter dropped" message then appears (8).
- `logToConsole` default becomes `false` (12).

**Phase 3**
- Stack overflow: `sigaltstack` + `SA_ONSTACK`. This works per thread, so it covers the main thread only (7).
- Kills for memory or freeze: read MetricKit crash diagnostics and app exit counts (7).
- Freeze then kill: write a small file when a freeze is detected, delete it when main answers, report it on next launch (16).
- Error text becomes `NSURLErrorDomain -1202: <text>`, so no backend change is needed (10).
- Mask URL query values whose name is in the sensitive list, plus `signature`, `sig`, `key` (11).
- If the app cancelled the request (`takeSession()` returns nil), save nothing (17).

## 8. API and data
| Item | Status | Note |
|---|---|---|
| Logs upload | Exists | Same format. `error` text gets a code prefix. |
| Crash upload | Exists (`CrashReportUploader.swift`) | Needed from backend: confirm it accepts MetricKit crash and app exit data |
| Stored data | Exists | No migration |

## 9. Edge cases
| Situation | Expected result |
|---|---|
| Disk full | Request succeeds, log may be skipped |
| Upload larger than `maxBodySize` | Request untouched |
| 307 or 401 on a POST | Same result as without SDK |
| App cancels during redirect or challenge | No crash, no callback after stop |
| `stop()` while requests run | They finish normally |
| NaN parameter | Only that parameter is dropped |
| App killed within 1 s of an event | That event may be lost |

## 10. Build steps
The app must build and tests must pass after each step.

**Phase 0**
- [ ] 0.1 Clean the Mac (section 0). Done when nothing returns after restart.
- [ ] 0.2 Revoke the demo key on the backend; load a new one from an ignored plist. Done when the old key is rejected.

**Phase 1**
- [ ] 1.1 Proof first: add tests in `Tests/HostSafetyTests.swift` for issues 1, 2, 3, 6, 9, 14, 15. Try challenge and redirect forwarding, and check whether `Content-Length` is visible for body streams. Done when the tests fail for the right reason and both answers are known.
- [ ] 1.2 One shared session with task routing. Done when 6 passes.
- [ ] 1.3 Default configuration and cache policy. Done when 1 and 15 pass.
- [ ] 1.4 Forward challenges and redirects. Done when 2 and 9 pass.
- [ ] 1.5 Remove disk spooling. Done when 3 and 14 pass.
- [ ] 1.6 Finish the request before logging. Done when 5 passes.

**Phase 2**
- [ ] 2.1 Drop non-finite numbers.
- [ ] 2.2 Remove `queue.sync` from `start`, `stop`, `isDebugEnabled`.
- [ ] 2.3 Group event saves.
- [ ] 2.4 Console off by default; update README.

**Phase 3**
- [ ] 3.1 Mask URLs, add error codes, skip cancelled requests.
- [ ] 3.2 Alternate signal stack.
- [ ] 3.3 MetricKit crash and exit data (after backend answers).
- [ ] 3.4 Freeze marker file.

**Phase 4**
- [ ] 4.1 Run the host app on a real iPhone and iOS 27, with a large upload and video playback.

## 11. Acceptance criteria
| ID | Check |
|---|---|
| AC-1 | When the server sets a cookie, the next request sends it, for `URLSession.shared` and a configured session using shared cookies |
| AC-2 | When the server asks for login or uses its own certificate, the app's delegate is called and the status matches the run without SDK |
| AC-3 | When the temp folder is not writable, a POST still returns 200 |
| AC-5 | For a 1 MB response, the delay added by the SDK is under 10 ms |
| AC-6 | 50 requests in a row use 1 connection |
| AC-9 | When the app refuses a redirect, it gets the 302 |
| AC-14 | A 307 POST and a 401 POST finish with the same result as without SDK |
| AC-15 | A cacheable response is downloaded once |
| AC-4 | After 1,000 quick events, `isDebugEnabled`, `start`, `stop` each return in under 16 ms |
| AC-8 | An event with NaN and a later event are both saved; only the NaN parameter is gone |
| AC-12 | With default settings, no body is printed |
| AC-7 | A main thread stack overflow, and on a real device a memory kill, appear in the dashboard |
| AC-10 | A certificate error shows its domain and code |
| AC-11 | `?access_token=X` is stored and uploaded as `******` |
| AC-13 | The old API key is rejected and no key is in tracked files |
| AC-16 | A freeze followed by a force quit is reported on the next launch |
| AC-17 | A request cancelled by the app creates no error log |
| AC-S | All existing scripts in `scripts/test-*.sh` pass |

## 12. Risks and rollback
- Forwarding challenges and redirects may behave differently per iOS version. Test on the oldest and newest supported version.
- A shared default session stores cookies and cache for SDK-forwarded requests in the app's shared stores. This is what happens without the SDK for `URLSession.shared`, but not for a custom session with its own stores.
- Switch off: `enabled: false` or do not call `APIObservability.shared.start`. Ship each phase as its own release so one can be reverted.

Until Phase 1 is released, do not ship the SDK in apps that use cookies, app-handled logins or certificate pinning. If you must test, set `includedHosts` and `logToConsole: false`.

## 13. Assumptions and open questions
**Assumptions**
- Upload progress stays out.
- Not saving app-cancelled requests is wanted.
- Losing the last second of events on a crash is acceptable.

**Open questions**
| Question | Who |
|---|---|
| **BLOCKER:** Is the Mac cleaned or reinstalled? | User |
| Does the backend accept MetricKit crash and exit data? (blocks 3.3 only) | Backend |
| Lowest iOS version that must be supported for testing? | User |
| `SDK-SAFETY-REPORT.md`, named in the PDF, is not in this repo. Where is it? (not blocking) | User |
