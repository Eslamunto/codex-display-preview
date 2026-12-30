# iPhone and Mac guide

Start with [the simulator](#try-it-now-on-the-mac) or [install on iPhone](#install-on-iphone). To try the browser samples without Xcode, see [the standalone guide](standalone.md).

<img src="phone.png" width="280" alt="Codex Display in iOS Simulator with the camera off and Pair Mac available">

*The iOS Simulator before pairing. The camera stays off until you open it.*

## Browse saved Mac threads

If Demo or Live is running, leave it open. Open [Start Threads.command](../Start%20Threads.command) on the Mac for a separate read-only Tailscale connection to this project. Tap the **two speech bubbles** next to Settings. [Pair Threads and try the Neural Band](glasses.md#browse-with-the-neural-band). This is a foreground feature. No camera, microphone or new Codex request is needed to read saved replies.

For build 32 or later, open [Start Voice Replies.command](../Start%20Voice%20Replies.command) separately. [Pair Voice Replies](glasses.md#reply-by-voice) to dictate a short follow-up, review it on the lens and choose whether to send it to the selected Mac conversation. Keep the original Threads window open. With build 35 and the updated bridge, **Open on Mac** means the conversation is read-only while desktop Codex holds it. Choose another thread showing **Pinch Reply**.

## Use the paired iPhone

Leave the Mac awake, keep the Live launcher open in Terminal and connect both devices to Tailscale. After pairing and Live setup, you can unplug the cable. Use **Demo** while trying these examples.

For phone-only use, turn off **Settings → Reconnect glasses on launch**. After the next app launch, tap **Glasses** or **Settings → Connect glasses** when you want to use the glasses again. [How reconnect works](glasses.md#choose-when-to-connect).

| Try | On the phone | Expected result |
| --- | --- | --- |
| Read a card privately | On the Mac, open [the offline cards](test-cards.html) and press **1**. Choose **iPhone → Open camera → Take frame → Read text offline**. | PINE 27 and Sunday. This also works with the Mac offline. |
| Ask through the glasses | Press **2** on the Mac. Select **Glasses**, take a fresh frame and dictate “What’s the code and what should I pack?” Stop dictation, then **Review → Send to Codex**. | CAMP 64, Friday, tea, a lantern and a sleeping bag. The optional voice and lens switches are in Settings. |
| Review a file | Ask “Make that a Markdown checklist.” Set **Draft file** in Review, send and choose **Review file**. | Inspect the destination and text. **Decline** leaves the project unchanged. **Approve and save once** creates a new Markdown file. |
| Try voice and video | **Start live voice → Start voice** uses separately billed API access. Open the camera on a harmless object and opt in with **Share live**. | Look for **SHARING LIVE**. **Stop video** lets you continue talking. The red **End call** button ends the session. |

**Switch back to iPhone** and press **1** on the Mac. A switch clears the old preview, selected frame and offline text. Take a fresh frame and check that **Review** shows iPhone as the image source. Ask for the code again. Look for PINE 27. An earlier answer can stay visible with its original source label. Live video requires a new **Share live** tap after switching.

If the image, project or Mac connection changes while you review, close the sheet and review the request again. Check the destination even if the same project name reappears. **Remove image** inside the sheet lets you send just the question. Check that the sheet says **Text only** first.

If **Checking Mac…** appears after sending, wait for the result or tap **Check Mac status** when available. The phone checks the original request without resending it. If a save is still unconfirmed, inspect the file on the Mac before trying again. The recovery record keeps the task ID and checksums to verify the project, action and file after restart. It contains no question, photo or draft text. From build 26, a new pairing also gets its own local check. Pairing again, even with the same Mac, cannot resume an older pairing’s task. Existing pairings continue to work.

If the Mac launcher closed, follow [the pairing steps](#install-on-iphone) again. The phone’s **Settings → Live voice and video → Check device token without starting a call** checks the saved route without sending audio or video.

## Develop with the Chrome glasses simulator

Double-click [Start Glasses Simulator.command](../Start%20Glasses%20Simulator.command) and select **Display Preview** in Device Hub. Chrome opens the [local display](http://127.0.0.1:9000/). Enable **Meta Ray-Ban Display Simulator** on that tab if needed. Use the arrow keys and Return to explore two sample threads. Control-C in Terminal stops the preview. See [setup and automated tests](glasses.md#chrome-and-mockdevice-mcp) for the extension, project MCP and simulated Neural Band.

## Try it now on the Mac

Open [Try in Simulator.command](../Try%20in%20Simulator.command) in Terminal. It builds a separate **Display Demo**, pairs it with a loopback-only demo project and connects simulated glasses. Leave Terminal open. In Xcode 27, select **iPhone 17** or the model printed by the launcher in [Device Hub](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/). The ready screen shows a green Mac indicator. No Live API key is needed.

1. Choose **Open camera → Take frame**. The preview stops. **Read text offline** should recognize “Pack for Sunday” and three items.
2. Ask “What should I pack? Also read the marker in Welcome.md.” Choose **Review**, check the image and Demo project, then **Send to Codex**. The expected answer includes a water bottle, map, rain jacket and **Aurora 42**. This uses the Mac’s signed-in Codex account.
3. Ask “Make that a Markdown checklist.” Select **Draft file**. Inspect the proposed file, then decline it or approve the single save. The demo prints the folder for any approved files. Control-C disconnects the demo.

For a fresh Mac, install Xcode with the iOS SDK and an iPhone simulator, XcodeGen, Python 3, Node.js 24.12 or newer, Git and the Codex CLI. Complete Xcode’s first launch and `codex login`. Run `scripts/bootstrap.sh` to fetch the pinned [Meta Wearables DAT 1.2.0](https://github.com/meta/meta-wearables-dat-ios/releases/tag/1.2.0) and [WebRTC M159](https://github.com/stasel/WebRTC/releases/tag/159.0.0) binaries and generate the project. The app targets iOS 17.2 or later. The Wi-Fi Aware option requires a newer device, OS and profile.

## Install on iPhone

1. Connect and unlock the iPhone, trust this Mac and enable [Apple Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device). Restart and confirm on the phone. Xcode needs an Apple account capable of signing the app.
2. Set a unique identifier in [the local signing configuration](glasses.md#install-from-the-mac). Run [Install on iPhone.command](../Install%20on%20iPhone.command). It checks the phone, uses Xcode automatic signing, installs the app and opens it. Use `scripts/install-iphone.sh --check` for a read-only check or `scripts/install-iphone.sh --install-only` to update without launching. The default uses Bluetooth Classic to avoid requiring the Wi-Fi entitlements that Personal Teams lack.
3. Open the [two camera cards](test-cards.html) from the local checkout on the Mac. Try **iPhone → Open camera → Take frame → Read text offline** and look for **PINE 27**. After [Meta AI developer setup](glasses.md), use **Settings → Testing → Run glasses check** for the lens and a single decoded frame. Then select **Glasses**, press **2** on the Mac and look for **CAMP 64** on the new frame. Enable spoken replies and lens cards only if wanted.
4. Start with [Start with Tailscale.command](../Start%20with%20Tailscale.command) on the awake Mac. For optional Live after setup, use [Start Live with Tailscale.command](../Start%20Live%20with%20Tailscale.command). Keep only one launcher open. Scan the Terminal QR with iPhone Camera or type `usb` in that Terminal to send the address to one connected, unlocked iPhone. Check the fingerprint, then enter the separate eight-digit code on the phone. The code expires after five minutes. Type `pair` for a fresh one or `revoke` to end the pairing.
5. Select the **Demo** folder first. To allow other folders, use the [Mac bridge instructions](../server/README.md). Restarting the bridge requires a new pairing. If needed, choose **Forget locally** in Settings and pair again.

**If pairing fails**, keep the Mac awake and check Tailscale on both devices. You can enter the full address manually, including the fingerprint after `#`. Compare the last ten characters with Terminal. A new scan, an address edit, closing Settings or backgrounding clears the code. For an expired code, type `pair` in Terminal and enter the new digits. The app never resends them automatically. If the Mac reports a pairing that the phone could not save, type `revoke` on that Mac before requesting another code. Revoking disconnects the current phone and cancels its pending tasks.

## Use cellular with the Mac awake

1. Finish [Tailscale for Mac](https://tailscale.com/docs/install/mac) and [Tailscale for iPhone](https://tailscale.com/docs/install/ios) setup. Allow the VPN configuration and connect both to the same private network. Restrict access to the intended phone using [Tailscale access controls](https://tailscale.com/docs/features/access-control/grants).
2. Start [Start with Tailscale.command](../Start%20with%20Tailscale.command) instead of the Wi-Fi launcher. For Live, open [Start Live with Tailscale.command](../Start%20Live%20with%20Tailscale.command) after completing [Live setup](live.md). Keep that Terminal open. The bridge binds only to the Mac's verified Tailscale IPv4 address. No public tunnel, DNS change or router port forwarding is needed.
3. Pair with the new address and matching fingerprint. Ask Demo “Read Welcome.md and tell me just the project marker.” Tap **Review → Send to Codex**. Turn Wi-Fi off on the iPhone, keep Tailscale connected and ask for the marker again. The answer should contain **Aurora 42**. The app never resends a submission on reconnect. If a reply is lost, check the original request before retrying.
4. Keep the Mac awake and connected while away. Type `quit` in the launcher to disconnect the bridge. The next launch requires a fresh pairing.

## Choose the connection you need

| Task | Requirements | Data path |
| --- | --- | --- |
| Preview, selected still, offline text | iPhone, plus DAT for the glasses | Stays on the phone. System photo selection may retrieve an iCloud asset. |
| Ask about a file or picture, draft a file | Signed-in Codex CLI on an awake paired Mac | One confirmed request goes to the Mac. Codex receives the text, optional frame and allowed project context. |
| Work over cellular | An authenticated private network to the awake Mac | Use private HTTPS as described in [Away from home](../server/README.md#away-from-home). A LAN fingerprint alone does not provide remote access. |
| Talk and interrupt, share video | A configured [Live broker](live.md), enabled OpenAI project and API budget | Audio and explicitly shared video go to OpenAI. The phone never needs the OpenAI key. |
| Mac asleep | Offline text recognition remains available | This installation keeps Live on the Mac. Starting a new call and submitting a task both require it to be awake. |

For Live, leave [Start Live with Tailscale.command](../Start%20Live%20with%20Tailscale.command) open and pair the iPhone as above. Keep the phone unlocked and connected by cable. Open [Set up Live via USB.command](../Set%20up%20Live%20via%20USB.command) once. The phone verifies the Mac and saves the Live device token in Keychain. This step uses no clipboard and starts no call. See [Live setup](live.md) for troubleshooting.

Live voice uses separately billed API access. Video starts off. The app ends calls after five minutes. The default broker accepts up to 12 starts per UTC day. These controls do not cap all provider spending. Configure project alerts and check [current pricing](https://developers.openai.com/api/docs/models/gpt-live-1.2) before a field trial.

## Development

- Edit `ios/project.yml` and regenerate with `scripts/bootstrap.sh`. Open `ios/CodexDisplay.xcodeproj` for Xcode development. `scripts/plists.py` generates the three transport profiles.
- `scripts/verify.sh` runs the offline iPhone selection tests, TypeScript checks, standalone browser logic, broker and Worker tests, local Worker bundle, unsigned device build, simulator app and UI tests, and native WebRTC loopback. It uses the installed simulator and downloads locked development dependencies. Override the chosen simulator with `CODEX_DISPLAY_SIMULATOR=<UDID>`.
- The [bundle check](../scripts/check_ios_bundle.py) runs for device Debug, device Release and Simulator. It verifies the linked frameworks and DAT opt-out. The mock framework and synthetic video belong only in the simulator app. The installer also checks the signed device app.
- `scripts/verify.sh --codex` also uses the actual local Codex account with synthetic projects and frames. It checks loopback and pinned LAN TLS and needs an unambiguous private Wi-Fi interface. It also drives the real UI through one reviewed file and verifies the Mac Live gateway with a simulated provider. Port 8791 needs to be free. It never starts a paid Live call. Local logs stay under `.build/checks`.
- With Tailscale connected, run the [private address checks](../server/README.md#verify-the-macs-private-address) separately. These exercise the local Tailscale interface. Test cellular from the physical phone.
- After a manual launch, run `python3 scripts/test-iphone.py --check-running` for a read-only check. It compares the installed bundle and version with the local Bluetooth build, then checks for a single running process at the installed executable path. It cannot tell whether the app is in the foreground. It does not build, install, launch or start a test. If iOS denied launch, check for [a verification prompt on the phone](glasses.md#install-from-the-mac). The test runner reports a failed restoration separately from a failed relaunch and preserves any earlier failure.
- With the signed Bluetooth app installed, `python3 scripts/test-iphone.py` checks a real iPhone against an isolated Demo over Tailscale. Finish any current activity on the phone first. The test relaunches the app, sends a generated image to real Codex and interrupts two HTTPS responses on the separate test service. Two deliberately inconsistent replies must leave the original task pending. The phone checks for one verified result. The Mac checks for one submission and three denied reads with zero writes after revocation. The test also runs isolated checks and restores the signed app. The on-device scan reports only file counts for caches, preferences and temporary files after checking for the generated request, image and credential. The test passes its one-use invitation through a temporary Xcode test plan. No invitation file is copied into the iPhone app cache. These checks include verified task and file recovery, Mac access and project changes, Live recovery and repeated proposal consent, lens previews and silent playback, pairing and revocation, [field report comparisons](glasses.md#a-repeatable-field-trial), simulated network changes, delayed statistics, changes to a reviewed image or project, delayed answer labels, audio interruptions, camera permission loss, file approvals, cancelled lookups and three video start and stop cycles between local WebRTC peers. No camera, microphone or paid Live call is used.
- Run `python3 scripts/test-iphone.py --outage` to test an unavailable Mac service. The test listener goes offline for 22 seconds. The phone detects the loss and checks the same task ID after reconnecting. The routine leaves the normal listener and network settings alone.
- Run `python3 scripts/test-iphone.py --review-outage` for the interrupted review test. After two matching review polls, the test listener closes for 22 seconds. The iPhone ignores old decisions, fetches the same proposal and declines it. The test listener rejects every save.
- Run `python3 scripts/test-iphone.py --approval` separately to exercise the approval path. This mode simulates a reviewer's decision in a disposable Demo folder, drops four responses, verifies exactly one new Markdown file and removes the test project. It never approves an existing request.
- Run `python3 scripts/test-iphone.py --restart` for the forced restart check. Finish current activity and save any reports first. Xcode temporarily replaces the app with a signed test host under the same bundle ID. The host displays a generated draft with its buttons disabled. The harness terminates the process, retrieves and declines the proposal, terminates again, checks for residual test data and reinstalls the normal app. A separate test pairing and preferences keep the existing Mac session intact. If interrupted, reconnect the same unlocked phone and rerun from the same checkout. Keep the local `.build` directory until the test confirms cleanup.
- Use `python3 scripts/test-iphone.py --retention` on a previously paired test phone to compare local diagnostics across two launches. Save any in-memory reports first. The phone checks files before configuring Meta’s SDK and around a synthetic report clear. The SDK can update its own files. Only aggregate results leave the check. No Codex task or Live call starts.
- The iPhone tests use USB by default. Add `--wireless` to allow an existing Xcode wireless pairing. Keep exactly one paired iPhone connected and unlocked. This changes how Xcode installs and runs the tests. App traffic still uses Tailscale. Live credential setup stays on USB.
- For physical acceptance, use **Settings → Field tests** and the [device checklist](glasses.md#a-repeatable-field-trial). Camera, dictation, calls and lens output stop on backgrounding. A Mac task already submitted may continue. The app looks up its original ID and never resends it automatically. After a background or relaunch, recovered results stay on the phone. Clear result also removes a current task card from the lens.
