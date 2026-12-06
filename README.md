# Muse Clicker

Muse Clicker is a native macOS menu bar utility for automatically approving configured permission prompts from AI agent tools. It lets an agent continue working without someone repeatedly clicking Allow. You choose the target application and its matching rules. **Muse was the first tested use case.** The same approach applies to any agent tool whose approval controls can be reliably identified through macOS Accessibility or on-screen text.

## What it does

- **Accessibility first.** Read accessible prompts in covered windows, then invoke the verified control without bringing the target window forward. Vision OCR is a fallback for an unobscured foreground window on the current Space.
- **Verify before approving.** Match the selected app’s bundle ID and installation path, then require the prompt context, an Allow option, and a Deny control. Two stable observations are required, and a window is locked after approval until the prompt’s disappearance is confirmed.
- **Handle approval choices.** Prefer a direct Always Allow option, then a verified Always Allow menu item, then the per-task option. If the menu has no matching item, confirm it has closed before attempting the per-task fallback.
- **Stay in control.** First launch starts paused with dry run selected. Dry run logs the intended action without clicking. A real detection settings change pauses and names the changed control in the log. Press **Control + Option + Command + P** to pause immediately.
- **Resume unattended scans.** Changes to settings and arming mode are saved immediately. The app restores a previously armed mode after launch or wake once the target and permissions pass validation. Launch at Login is enabled by default and configurable in the window. Known pre-input failures back off before retrying; uncertain actions cool down while other windows continue scanning.
- **Keep a local record.** Timestamped activity is appended to `~/Library/Logs/MuseClicker.log`. OCR processes images in memory. The application makes no network requests.

## Build and run

Requires macOS 15.2 or later and Apple Command Line Tools. The build produces a universal app for Apple Silicon and Intel, plus a ZIP, in `dist/`.

```sh
bash signing/setup-signing.sh
bash build.sh
bash check.sh
```

The setup script creates or reuses a local signing identity in your login keychain. Keep that identity and use the same application path for future builds to preserve the signed identity macOS uses for permissions. This repository distributes source. Local builds use a self-signed identity.

1. Open `dist/Muse Clicker.app` from the location you intend to keep using. Select the application that hosts the agent’s approval dialog.
2. Grant **Accessibility** using the app’s permission button. Grant **Screen Recording** only if you want OCR fallback.
3. Enter the exact Allow label and a distinctive phrase from the request if the defaults do not fit. Keep dry run enabled and start recognition. Trigger a real prompt and confirm the planned action in the log.
4. Once the match is correct and you’re comfortable granting that approval, turn off dry run and start automatic clicking. Use the menu bar or the pause shortcut to stop.
5. Check **登录时自动启动** (Launch at Login) in the permissions section. macOS may ask you to allow **Muse Clicker** in System Settings → General → Login Items. Pause before quitting if you want the next launch to stay paused.

## Technology and verification

Swift and AppKit provide the native interface. The Accessibility API reads target windows and invokes `AXPress`. ScreenCaptureKit, Vision OCR, and Core Graphics support the visible-window fallback. macOS TCC handles Accessibility and Screen Recording permissions. The signing scripts use OpenSSL, Keychain, and a stable code signing requirement. An atomic JSON snapshot in `~/Library/Application Support/MuseClicker/state.json` stores settings and arming mode. The login item uses `SMAppService.mainApp`.

Live verification includes automatic approval of real Muse prompts, approval with the target window covered, discovery after 3 and 5 minutes idle on the current desktop, and permission retention across rebuilds with the same signing identity. The **0.5.3** noninteractive suite also exercises saved state, restart and wake decisions, and per-card abort handling.


## 0.6.0 (build 15): recovery and scan health

The 2026-12-06 incident is consistent with a pre-input AX ownership failure being incorrectly quarantined. The 10:24:13 “AX 控件不再属于目标窗口” check precedes `AXUIElementPerformAction`, so that error proves no primary action was sent. Previously every non-global `ApprovalFailure` became `skipCard`, whose `wasSkipped` hold never took the ordinary 25-second timeout path. The 10:24:25 “等待 AX 命中” line can then alternate with a silently skipped candidate; log silence alone does not prove the timer stopped. Read-only process sampling during diagnosis found `tick → Detector.inspect → AXReader.snapshot`, with the main run loop alive. No application restart was used for diagnosis.

`AppDelegate.tick` is driven by a 0.85-second common-run-loop timer, not AX notifications. Window references are rediscovered each scan. This rules out a missed AX notification or a single permanently cached window reference as the scan driver's failure mechanism. A missing screenshot completion or a stalled asynchronous scan could previously retain `busy` indefinitely; that was a separate exposed risk, not established as the cause of this particular log gap.

The Dec 5 pause/start evidence also matches the old `stop()` clearing `DetectionGate`: after a pause at 15:44:48 and restart at 15:44:56, the same card received another batch (lifetime counts 7–12) and reached its cap again at 15:47:34. In this release, stopping runtime work and resetting stable observations no longer destroys card holds, skipped markers or click histories. Manual pause/resume and genuine settings changes preserve them for the current process lifetime; sleep/session suspension retains its existing semantics. State is not newly persisted across application termination.

- **Pre-input recovery (A):** `PreInputFailure` and known-unsent scan failures refund only the current reserved attempt. Three retries wait **2, 5, 15 seconds**, each requiring two new stable observations and the full original pre-input checks. A fourth failure cools for **600 seconds**, after which another bounded validation series is possible. An action already sent or with an uncertain result remains quarantined for **600 seconds**; it is never immediately retried.
- **Ownership evidence (B):** the original AX window `CFEqual` comparison remains intact. A mismatch logs both objects' role/subrole, AX hash, PID, bounds, the candidate CG window ID and any uniquely matching on-screen CG ID. An unavailable CG ID is explicitly unknown, particularly off-Space. No identity evidence yet justifies weakening this comparison, substituting PID equality, or changing its treatment of a different native window.
- **Click budget and recovery (C/R2):** a continuous card/window retains a maximum of **one initial attempt plus five re-clicks**. Observation gaps, content/geometry drift, pause/resume, settings changes, quarantine expiry and cooldown never replenish that budget. Confirmed disappearance uses the existing two complete empty observations; a distinct known window has its own history. Capped cards become eligible for a **verification-only probe every 600 seconds** and continue supplying disappearance evidence, but receive **zero further clicks** until disappearance is confirmed. The cap notice appears once per retained history. Cooldown releases validation eligibility, not a new batch of six; this reconciles recovery with the hard cap. Without a trustworthy card/session ID, focus changes alone cannot establish a new card.
- **Scan health (D):** `ScanHealth` tracks generation, sequence, phase, start and finish; whole rounds expire after **30 seconds**, screenshot callbacks after **3 seconds**. Cancellation/deadline permits are checked before input, record possible dispatch before an AX/event call, and fence off late results. Each round has its own detector actor so a stalled old actor cannot serialize subsequent rounds. Health summaries plus sampled round start/end messages appear every **300 seconds**; timeouts/cancellations and transitions between blocked, absent, found and all-candidates-held states are logged immediately. Identical waiting states are deduplicated. AX attribute/action requests also have bounded messaging timeouts; the existing elevated discovery retry is preserved.
- **Exposed chat windows:** eligible native windows receive two consecutive samples before rotation; large scans rotate their starting window every two rounds and never claim unvisited windows are empty. This covers ordinary matching Allow cards from a main or side chat **when Muse actually exposes them in an inspectable native AX window**. It does not switch chats, activate windows or navigate Spaces. Existing computer-control context, exact Allow/Deny matching, menu verification and ambiguity checks remain; a conservative runtime filter also refuses detected payment, messaging or production-related content.

Full all-chat coverage is **conditional, not established**. AX describes rendered UI, not a pending-approval service. The available evidence does not show whether unopened side chats or scheduled jobs have AX elements. Multiple cards in one shared window still fail closed because there is no verified card container/request ID; selecting chat rows speculatively would disturb user work, mix contexts and miss short-lived cards anyway. Supporting those cases requires verified enumeration of pending chat requests and stable per-card identity, or a supported application interface; no blind chat polling is implemented.

Offline checks exercise pre-input ownership recovery, bounded backoff, preserved budgets across pause/observation gaps, repeated cap cooldowns with no extra clicks, skipped-card recovery, visible flicker/isolation transitions, window scheduling, callback/round deadlines, generation fencing and sensitive-request rejection, alongside all existing word-list positive/negative, geometry, workflow, state and packaging checks. These checks use synthetic data and in-memory images, not live approvals.

After an authorized replacement, verify the reported version/build, existing Accessibility/Screen Recording status, target path, rule text, dry-run/arming mode and login preference. Then use ordinary real cards to check foreground, covered-window and Space changes, finite pre-input retry logs (including both window identities), continued five-minute health logs, pause/resume budget retention and the first-plus-five cap. Check another exposed side-chat window can progress while one is cooling; unopened chats and same-window multi-card cases remain unverified. No payment, messaging or production action should be used as a live automatic approval test. This build is prepared locally; it has not been launched by the build/check process.
