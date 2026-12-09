# StripeControl

StripeControl adds app launchers, keyboard shortcuts, and widgets to the Touch Bar. The layout can switch automatically as you move between apps.

[![StripeControl running on the MacBook Pro Touch Bar with system widgets and a focus timer](images/stripecontrol-touch-bar.png)](images/stripecontrol-touch-bar.png)

## Features

- **One-tap actions.** Launch apps, send keyboard shortcuts, or open a folder and a group of apps together.
- **Per-app layouts.** Switch layouts with the active app and pin favorite controls across profiles.
- **Live system widgets.** Monitor CPU usage, memory, battery, network activity, and disk space. Open the panel automatically for critical alerts.
- **Focus and Codex.** Start a 25-minute focus timer and check your remaining weekly Codex limit.
- **ChatGPT notifications.** Show messages on the Touch Bar through an optional Secure MCP Tunnel.

## Requirements

- A MacBook Pro with a built-in Touch Bar and macOS 14 or later.
- Xcode 27.1 to build. The pinned dependencies require Swift 6.4. The first build needs an internet connection to download Swift packages and the bundled OpenAI tunnel client.

## Build and run

Open `StripeControl.xcodeproj` in Xcode, select the **StripeControl** scheme, and choose **Product → Run**. To build and launch from Terminal, run these commands from the project root.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project StripeControl.xcodeproj -scheme StripeControl -configuration Release \
  -destination 'platform=macOS' -derivedDataPath "$PWD/build/DerivedData" \
  CONFIGURATION_BUILD_DIR="$PWD/build" build

open build/StripeControl.app
```

The build verifies the tunnel client checksums and signs the app locally. StripeControl uses private macOS APIs for its system-wide Touch Bar panel and is designed to run outside the Mac App Store.

## Set up the Touch Bar

1. The layout editor opens on first launch. You can reopen it from the StripeControl icon in the macOS menu bar.
2. Click **+** and choose an app launcher, keyboard shortcut, work set, or widget. Each item has a customizable label, color, and icon. Use the arrows below the list to change its position.
3. Tap the StripeControl icon in the Control Strip or choose **Show on Touch Bar** in the app menu. If the Control Strip is hidden, enable it in **System Settings → Keyboard → Touch Bar Settings**. Swipe to scroll through longer layouts. Tap **×** to return to the previous panel.

To send keyboard shortcuts, allow StripeControl in **System Settings → Privacy & Security → Accessibility**. Switch to the app that should receive the shortcut before tapping its button.

## Profiles and widgets

- **App profiles** switch automatically as you activate apps. Items pinned in the shared layout also appear in each profile.
- A **Work Set** opens a folder and a group of apps with one tap.
- **System widgets** show CPU usage, memory, battery, network activity, and free space on internal or external disks. You can turn **Open Touch Bar for Alerts** on or off in the StripeControl menu.
- **Focus** starts a 25-minute timer. **Codex · Weekly** shows your remaining weekly limit using the installed Codex CLI. The widget requires an active Codex sign-in.

## ChatGPT notifications

1. Create or select a Secure MCP Tunnel associated with your ChatGPT workspace. To connect StripeControl, use an OpenAI key with **Tunnels Read + Use** permissions. [OpenAI Secure MCP Tunnel guide](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels)
2. Choose **Connect to ChatGPT…** in the StripeControl menu, enter the **Tunnel ID** and key, and click **Connect**.
3. Once the status reads **Connected**, add a private MCP server in ChatGPT, choose **Connection → Tunnel**, and select the same tunnel. If the form offers an authentication setting, choose **No authentication**. The bundled client supplies a separate token to the local StripeControl receiver. [Connect from ChatGPT](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels#connect-from-chatgpt)
4. Add the plugin to a chat and ask it to call `send_notification` with `id` set to `hello-touch-bar` and `text` set to `Hello from the Touch Bar!`. The `url` field is optional. The message appears on the Touch Bar and in **ChatGPT Notifications…**. Retrying with the same ID and content keeps a single entry.

The tunnel runs while StripeControl is open. Layouts and system widgets work without a ChatGPT connection.

## Local data

StripeControl stores layouts, profiles, and the selected disk in `buttons.json`, notification history in `notifications.json`, and the local receiver token in `MCP/token`. These files live under `~/Library/Application Support/StripeControl/`. The OpenAI key is stored in macOS Keychain, and the tunnel ID is stored in the app's preferences. Keep these files and credentials out of Git.

## Release archives

`./scripts/package-release.sh` creates a source archive, a universal app archive for Apple silicon and Intel, and `SHA256SUMS` in `release/`. The `macOS-local-test` archive is for local testing. For public distribution, sign with **Developer ID Application**, enable Hardened Runtime, and notarize the app. [Apple notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## License

StripeControl is available under the MIT License. Bundled dependencies are distributed under their respective licenses. [StripeControl license](LICENSE)
