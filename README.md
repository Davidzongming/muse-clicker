# Muse Clicker

Muse Clicker is a native macOS menu bar utility for automatically approving configured permission prompts from AI agent tools. It lets an agent continue working without someone repeatedly clicking Allow. You choose the target application and its matching rules. **Muse was the first tested use case.** The same approach applies to any agent tool whose approval controls can be reliably identified through macOS Accessibility or on-screen text.

## What it does

- **Accessibility first.** Read accessible prompts in covered windows, then invoke the verified control without bringing the target window forward. Vision OCR is a fallback for an unobscured foreground window on the current Space.
- **Verify before approving.** Match the selected app’s bundle ID and installation path, then require the prompt context, an Allow option, and a Deny control. Two stable observations are required, and a window is locked after approval until the prompt’s disappearance is confirmed.
- **Handle approval choices.** Prefer a direct Always Allow option, then a verified Always Allow menu item, then the per-task option. If the menu has no matching item, confirm it has closed before attempting the per-task fallback.
- **Stay in control.** First launch starts paused with dry run selected. Dry run logs the intended action without clicking. A real detection settings change pauses and names the changed control in the log. Press **Control + Option + Command + P** to pause immediately.
- **Resume unattended scans.** Changes to settings and arming mode are saved immediately. The app restores a previously armed mode after launch or wake once the target and permissions pass validation. Launch at Login is enabled by default and configurable in the window. If one prompt fails revalidation, the scanner skips that card and keeps running.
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
