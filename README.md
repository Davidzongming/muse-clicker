# Muse Clicker

Muse Clicker is a native macOS menu bar utility that handles ordinary pending approvals visible in the Muse main chat or its approvals panel. Version 0.7.0 uses local macOS Accessibility. It leaves the selected conversation and the user's input focus alone. It makes no network or model calls.

## What it does

- Recognizes the text and ordinary Allow and Deny controls inside each named pending request. The existing redline filter applies to the request itself. A payment, messaging or production request identified by that filter stays pending.
- Requires two stable observations and re-reads the target app, main chat, request content and control before sending `AXPress`. The current card can use one initial attempt and five re-clicks. Backoff, cooldown and an incomplete AX read do not replenish that budget.
- Logs each dispatched action with a sequence number, time, request summary, fingerprint and AX result. A follow-up log records whether the same fingerprint was absent in two complete reads of the same window. AX success alone does not establish that a real card was dismissed.
- First launch starts paused with dry run selected. In dry run, the app reports candidates and sends no input. Press **Control + Option + Command + P** to pause. The existing saved setting for Launch at Login and arming is restored when the target and permissions still validate.

## Build and run

Requires macOS 15.2 or later and Apple Command Line Tools. The build produces a locally signed universal application and a ZIP in `dist/`.

```sh
bash signing/setup-signing.sh
bash build.sh
bash check.sh
```

Use the same local signing identity and application path across builds to retain the macOS Accessibility grant. The build and checks leave the running app alone.

1. Launch the authorized build, select Muse, and confirm Accessibility is enabled.
2. Leave Muse on its main chat and turn on its Approvals panel if needed. Use dry run to verify what Clicker sees.
3. To arm automatic handling, turn off dry run and start. The menu bar item and pause shortcut stop sending actions.

## 0.7.0 (build 16)

Version 0.7.0 went into service on December 6, 2026 at 20:52 New York time (PID 33960).

The 0.6.0 logs recorded several pre-input failures on December 6, including 11:43:44, 11:54:33 and 18:23:03. The button's `AXWindow` attribute returned an `AXApplication` while the verified native window was an `AXWindow`. The comparison was between AX elements. The CG window number 47787 was diagnostic only. These failures happened before `AXPress` was called. Version 0.7.0 verifies ownership with the freshly enumerated native window → main Muse document → pending request → Allow child path and verifies the control's PID. The application-element fallback is accepted with that proof. A known contradictory window owner is still rejected.

The legacy matcher also combined the entire window's text and controls. Captured wording such as “wants to operate your computer” was outside its default context list. Two matching buttons vetoed the window. Applying the redline matcher to the transcript could block an unrelated ordinary request. Version 0.7.0 applies the unchanged redline matcher on each pending request subtree and queues the separate eligible cards independently. It does not require request IDs, infer their originating chat or treat historical rows as pending.

Version 0.7.0 scans the native main chat and visible approvals sidebar using only AX. There is no chat patrol, activation, OCR or click fallback from screen coordinates in the shipping path. Existing settings files remain valid. The former whole-window and OCR matching paths are retained for offline regression checks.

### Live results and verification limits

On December 6, 2026, Clicker sent `AXPress` for two ordinary live approval cards from separate disposable chats, one opened in native Muse and one in Chrome. The logs recorded action `#285` at 20:56:46 and `#446` at 20:59:02 (New York time). Both cards disappeared. Two follow-up reads of the same main-chat window found neither card's respective fingerprint (`dbb44aca1c59` and `62887fc643ed`).

The unchanged payment, messaging and production redline filter is covered by offline checks. Live red-line verification is still outstanding. Muse rendered generic Computer control wording on the live test card and did not expose the supplied red-line label on the card itself.

The card text did not contain the test markers. The two results establish those specific main-chat approvals. Coverage across Spaces and across all chats remains unverified.

## Historical 0.6.0 (build 15) recovery notes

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

The 0.6.0 rollout checklist called for verifying the reported version/build, existing Accessibility/Screen Recording status, target path, rule text, dry-run/arming mode and login preference. It also called for ordinary live tests of foreground, covered-window and Space changes, finite pre-input retry logs (including both window identities), continued five-minute health logs, pause/resume budget retention and the first-plus-five cap. The checklist included testing another exposed side-chat window while one was cooling, with unopened chats and same-window multi-card cases unverified for 0.6.0. Live test actions should have no payment, messaging or production effects.
