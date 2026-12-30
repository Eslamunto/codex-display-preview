# Testing Meta Ray-Ban Display

The iPhone owns the session. The glasses supply decoded video and a second display through Meta Wearables DAT 1.2.0. Speech uses the iPhone audio session and its selected headset route. The glasses camera and microphone are separate paths. Hearing sound from the glasses does not establish that the microphone or camera works.

## Install from the Mac

Install Xcode and XcodeGen, sign in to your Apple account in Xcode and connect the unlocked iPhone over USB. Complete pairing in Xcode. On the phone, follow [Apple’s Developer Mode instructions](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device). Enabling it allows development-signed apps to run and reduces device security. This setting is separate from the glasses’ developer mode in Meta AI.

For a new device build, create the ignored file `ios/Local.xcconfig` with a unique reverse-domain identifier. Replace the example below with your own. To upgrade an existing installation, keep its exact identifier and signing team. Changing either can break access to saved pairings.

```xcconfig
CODEX_DISPLAY_BUNDLE_ID = com.example.codexdisplay
```

The installer, Xcode, USB helpers and Mac bridge share this setting. If upgrading a phone that still uses the earlier URL scheme, leave the legacy setting unchanged until installation succeeds. Afterwards set `CODEX_DISPLAY_LEGACY_CLIENT = NO` in the same file for new bridge sessions. Restarting a native listener requires a fresh pairing.

From the repository root, check the prerequisites without building, provisioning or installing anything.

```sh
scripts/install-iphone.sh --check
```

Once the check passes, run `scripts/install-iphone.sh`. The script prepares any missing dependencies, lets Xcode register the iPhone and manage signing, then installs and opens Codex Display. You choose when to open a camera. The default Bluetooth Classic build uses the Personal Team configuration. For the other transports use `--mode wifi` or `--mode aware` with an eligible signing profile.

When multiple phones or teams are available, use `--device` with the UDID from `xcrun devicectl list devices` or `--team` with the ten-character Apple Team ID. A first-time signer can supply `--team` so Xcode creates a signing certificate during installation. If the identifier is taken, set a unique one in the local file. The `--bundle-id` flag overrides only the current install and leaves USB helpers unchanged. The options apply to a single invocation and leave the project settings unchanged.

If installation succeeds but the first launch is blocked, open Codex Display directly on the phone and read the iOS message. Keep the existing app installed to preserve its data. Run the installer again to refresh an expired development profile.

### If iOS says Unable to Verify App

1. Keep the phone online. Check that Safari can load an ordinary web page. [Apple’s development certificate check](https://developer.apple.com/help/account/provisioning-profiles/provisioning-profile-updates/) may need access to `ppq.apple.com` over HTTPS. A successful check on the Mac cannot establish that the phone can reach it.
2. On the iPhone, open **Settings → General → VPN & Device Management → Developer App**. Select only your own Apple Development profile for Codex Display and tap **Verify App** if available. If verification fails on the current network, try another trusted internet connection. Keep Tailscale on for the Mac connection. Developer Mode is separate from this check.
3. Open Codex Display on the unlocked phone. After a USB install, run `python3 -B scripts/test-iphone.py --check-running` on the Mac to confirm the exact build is running. This check leaves the app untouched. If iOS is still blocking it, keep the app, profile and pairing intact. Resume automated tests after the launch succeeds.

## Browse with the Neural Band

1. Leave the Mac awake and the existing Demo or Live window open. Start [Threads](../Start%20Threads.command) in its own Terminal window. Keep Tailscale connected on both devices. The default folder is Codex Display. [Choose other folders](../server/README.md#read-only-thread-history) on the Mac.
2. On iPhone, connect the glasses and enable **Settings → Show replies in the lens**. Leave the camera and Live off. Finish any pending task and close Settings.
3. Scan the Threads QR with iPhone Camera. If there is no QR, enlarge Terminal and type `pair`. With one trusted iPhone connected over USB, type `usb` to send just the address. You can also open the two speech bubbles beside Settings and enter the full address including its fingerprint.
4. Check the fingerprint ending against the Threads window. Enter that window’s eight digits and tap **Pair Threads**. If the five minutes expired, type `pair` in that window for fresh digits.
5. Leave **Direct Neural Band controls** on and tap **Show threads on glasses**. Keep the phone unlocked with this sheet open. The first card shows a count. Only open the list when you want titles visible. Unnamed threads may show part of the initial prompt.

| Direct input | Expected behavior |
| --- | --- |
| Select or right | Open the list, open a thread, then advance answer pages. At the end return to the list. |
| Down or up | Next or previous thread or page, where available. |
| Left | Go back one level. On the home card, close. |
| Back | Go back if the glasses forward the event. Some systems may end the session. |

The phone mirrors the current card. **Stop browsing** clears the lens and releases input. Start again for a fresh list. If input is unavailable, the app can use native lens buttons. If gestures do nothing, stop browsing, switch off **Direct Neural Band controls** and start again. Use the phone controls if needed. Report which input mode worked and whether the title, time, answer and page transitions were legible. Keep private contents out of reports.

If the Threads window restarts, tap **Disconnect Threads** and pair again. This leaves the Demo and Live connections alone. Type `revoke` in the Threads window to end access from the Mac. Loss of access is detected on the next check or network timeout. Keep the glasses private until the display clears.

## Reply by voice

1. If you have a separate Threads window, keep it open. Open [Start Voice Replies.command](../Start%20Voice%20Replies.command) on the Mac and scan its QR with the **iPhone Camera** app. Check the fingerprint, enter the eight digits from that window and tap **Pair Voice Replies**. Type `pair` in the Voice Replies window if the code expires. The two speech bubbles also open **Mac threads**, where you can switch between **Browse only** and **Voice Replies**.
2. Select the glasses as your Bluetooth audio device and disconnect other headsets for the first test. The app checks for Bluetooth hands-free input and output. It cannot verify which headset you wear. Tap **Enable dictation** if shown and grant microphone and speech recognition access. Use a language installed for on-device recognition.
3. Keep the iPhone unlocked with Codex Display in front. With **Direct Neural Band controls** enabled, tap **Show threads on glasses**. Pick a completed, idle thread you are comfortable updating. Avoid using the same thread on the Mac during this test. Use up or down to page through an answer.
4. If the lens shows **Open on Mac**, the answer is read-only. Codex can keep the conversation open after it finishes answering. Pick another conversation, or close that conversation on the desktop and reopen the answer on the glasses once Codex releases it. Leave both Terminal windows running.
5. On build 36, **Saved answer** shows the previous response. Check the row number and shortened title beneath the heading. If the answer shows **Pinch Reply**, pinch and wait for **Listening**. Speak a short sentence, pause briefly, then pinch **Review**. Recognition may finish on its own. You should see the target and the entire transcript. A long message requires a shorter retry.
6. First swipe **left** to cancel. Confirm that nothing appeared in the Mac conversation. Repeat with a short question such as “Summarize this thread in one sentence.” Check the text and target. Swipe **right** on **Review reply** to send. On build 36, look for **Sending reply**, then **New reply** with the same row and title. With the updated Mac listener, confirmation requires matching saved history. Check for exactly one new turn on the Mac. Reopen the thread for another reply.

**If Pinch Reply is missing**, check the heading on the glasses or its mirror on the phone.

| What you see | How to continue |
| --- | --- |
| **Read only** on the first card | Tap **Stop browsing** on iPhone, choose **Voice Replies** and tap **Show threads on glasses**. Restart browsing this way to refresh the list after a new conversation is created. |
| **Open on Mac** on the answer | The desktop still has this conversation open for writing. Swipe left, choose a different completed thread and open its answer. Leave the thread you want to test closed on the desktop. |
| **New reply** (build 36) or **Latest answer** (build 35) after a successful send | Swipe left and reopen the conversation. Each reply requires a fresh offer. |
| **Reply** on iPhone and **Lens buttons** above the answer | Choose the **Reply** button. The “Pinch Reply” hint is specific to direct Neural Band input. |

Open the answer shortly before replying. The three-minute window starts when you open it. The review screen also has a 45-second limit. Leaving the app or losing the glasses clears an unsent draft. Leaving after confirmation cannot undo a send.

- **Reply expired** — Nothing was sent. Go back to the list, reopen the answer and dictate again.
- **Thread in use** — Codex on the Mac took the conversation after the answer opened. Nothing was sent. Pick a different conversation or wait for the desktop to release it, then reopen the answer.
- **Thread changed** or **Mac unavailable** — An updated Mac listener can confirm it stopped before starting a turn. Wait until the thread is idle, check Codex and reopen the answer.
- **Mac reply failed** or **Reply unverified** — Check the selected thread on the Mac before trying again. Reopen the thread on the Mac if needed. The phone automatically retries interrupted confirmation checks up to three times. It never resends the text. If your question is already there, do not send another copy.

**After a Mac Voice Replies restart.** Open the two speech bubbles → **Voice Replies** → **Disconnect Voice Replies** to remove the old pairing. If the previous window is already closed, the phone may say “Removed on iPhone.” Scan the new Voice Replies QR and pair as in step 1. Leave **Browse only** alone. You can browse and reply using just the Voice Replies window.

Updating only the iPhone preserves its pairing. Leave the Mac window open. Older listeners cannot distinguish all reasons a reply failed. When direct input is off, use the labeled lens buttons. Test lock, interruption and headset removal with an unsent draft. Report only the behavior, without private words or codes.

Speech recognition runs on the iPhone. Only confirmed text is sent to the Mac and saved in Codex history. The [voice listener](../server/README.md#voice-replies-to-saved-threads) supports conversational answers. Use the desktop for file changes and connector actions. No Live session or camera is required.

## First setup

1. Pair the glasses in Meta AI. For [DAT 1.2.0](https://wearables.developer.meta.com/docs/develop/dat/version-dependencies/), use Meta AI for iOS V302 or later and Ray-Ban Display firmware V130 or later. Complete the [developer setup](#if-meta-ai-says-the-app-cant-connect) and install the Device Access Toolkit app on the glasses from Developer Mode in Meta AI. Approve the glasses Wi-Fi prompt if it appears and leave Meta AI open until installation finishes. Recheck after firmware updates.
2. For the Wi-Fi camera builds, check that your signing profile supports Hotspot Configuration and Access Wi-Fi Information. See [Meta’s discussion of Apple signing](https://github.com/meta/meta-wearables-dat-ios/issues/276). Review any enrollment cost before purchasing.
3. Install on the iPhone. Wear the glasses with their arms open and stop other DAT apps. In Codex Display settings choose **Connect with Meta AI**, authorize the connection and return to Codex Display. Allow Bluetooth. The local developer configuration uses an app ID of zero and no distribution token.
4. Select **Test lens** before opening either camera. Look for “Your display is connected.” Select **Clear lens**. Turn on **Show replies in the lens** to receive subsequent cards. A long preview ends with **More on iPhone**. Use **Full answer** on the phone for the entire Codex response. **Expand caption** shows the current Live caption, which retains up to 1,800 characters. Review and approve changes on the phone.
5. Select **Glasses** and **Open camera**. Approve camera access in Meta AI. On a Wi-Fi build, allow Local Network and join the glasses network when asked. If the permission flow took the app to the background, open the camera again. Look for a fresh preview before you share.
6. Tap **Take frame**. Capture stops and the selected frame remains attached to the next request. **Read text offline** is a useful first check without a Mac or API account. Switch to **iPhone** or reset the frame to discard it. For voice setup see [Live voice and video](live.md).

A successful preview is local. **Share live** explicitly sends video during a Live call. Stop the camera before changing wireless networks. This prototype ends capture on backgrounding and requires a fresh start. Do not depend on lock-screen capture or voice launch. The signed Bluetooth build uses streamed frames, the DAT display and iOS Bluetooth audio. The [installed DAT 1.2.0 release notes](https://github.com/meta/meta-wearables-dat-ios/blob/1.2.0/CHANGELOG.md) label Wi-Fi Aware, standalone photo capture, DAT speech, camera audio streaming, motion, inputs and voice invocation as experimental. The app keeps Wi-Fi Aware in a separate transport profile. It uses iOS on-device speech recognition and takes stills from the current stream. Only the opt-in Threads browser uses experimental band input in Bluetooth mode.

**If camera access changes** the app checks permission again when you tap **Take frame** or **Share live**. It checks iPhone permission before forwarding each frame and once a second if the feed is silent. For glasses, the app listens for stream errors and checks Meta camera access about once a second. Detection can take time. Tap **Stop video** to stop sharing directly.

Once the app detects lost access it closes the camera, clears the preview and stops video. A call can continue if the required audio route is still available. Restore permission, tap **Open camera** and check the new preview. Only **Share live** restarts video. If you prefer, select the other camera.

**If the lens is waiting**, keep the video running or choose **Stop camera and show**. Closing the glasses camera stops any shared video and retries the latest card once. A Live call can continue on its private audio route. **Dismiss card** discards the preview and leaves capture alone. Turning off the lens, losing camera access or disconnecting the glasses also discards the waiting card. A newer caption replaces it. If the retry fails, use the phone.

**For long spoken answers**, automatic playback gives a preview of up to 1,200 characters including a cue when more is available. Tap **Read aloud** to hear the full Codex answer from the beginning. **Stop** cancels the remaining speech. Turning on **Require headphones** stops phone playback and withdraws permission for a pending speaker reply. Check for one selected output before playing. AirPlay, HDMI, mixed outputs and missing routes are blocked.

**If a headset disconnects** during dictation, check the text on the phone and tap **Dictate** again when ready. A change of microphone can also stop dictation. If the Mac is still working when the headset changes or audio is interrupted, the answer stays readable on the phone. Check the output in Control Center, then tap **Read aloud**. A reconnect alone leaves playback off. A fresh tap on the selected headset can start playback again even while an earlier disconnect notification is being processed. A question sent privately still requires a headset, even after switching back to the iPhone camera.

**After an interruption** check the attachment before sending. If the glasses disconnect, retake any still from them. An imported photo remains available. Enable lens output before sending the request. Disabling it or losing the glasses connection keeps the pending answer on the phone, even if you reconnect. When the app returns from the background, let it retrieve the pending task. Open **Review file** again and confirm the destination and exact contents before approving.

## Choose when to connect

After setup, **Settings → Reconnect glasses on launch** is on by default. Turn it off before quitting if you want the next normal launch to start without configuring Meta’s SDK. It leaves the current session and pairing alone. Returning from the background continues the same app process.

Tap **Glasses** or **Settings → Connect glasses** to connect again. **Glasses check** and completing a Meta AI setup callback also use the SDK. Connecting leaves the camera off. Until the glasses are connected, read replies on the phone. Bluetooth audio routing is controlled separately by iOS.

The switch does not erase files or change Meta’s retention policy. Use the [on-device check](iphone.md#development) to compare local caches across two launches.

## If Meta AI says the app can’t connect

The local build uses Meta app ID zero. It requires Developer Mode in Meta AI, separate from iPhone Developer Mode. A working Apple signature and a login to the Meta portal do not establish eligibility.

1. In the [Wearables Developer Center](https://wearables.developer.meta.com/devcenter/), open **Team → Verification**. For personal development, select **Individual verification → Verify my identity**. Complete the country, original photo ID and live selfie steps privately with Meta’s verification partner Persona. Use your exact legal name and return to the portal to check the result. [Meta’s individual verification guide](https://wearables.developer.meta.com/docs/develop/verification/identity/) covers name mismatches and retries. For an existing verified team, follow its designated account process.
2. After individual verification, go to **Team → Members → Connect** on your row. Use the email of the personal account signed into Meta AI on the phone. Choose **Get link**, open the link while signed into that account and accept. [Meta’s verification guide](https://wearables.developer.meta.com/docs/develop/verification/) explains both paths.
3. In Meta AI, open **Settings → App Info**, tap **App version** five times and enable **Developer Mode**. Install the [display toolkit](https://wearables.developer.meta.com/docs/develop/dat/display-overview/) on the glasses.
4. Retry **Connect with Meta AI**. [Meta permits one third-party developer app at a time](https://wearables.developer.meta.com/docs/develop/dat/permissions-requests/). Successful registration can replace an earlier developer app registration.

## Check the physical glasses

Open **Settings → Testing → Run glasses check** in the development build, or launch the debug app from Xcode with `--check-glasses`. Wear the glasses and approve any Bluetooth and Meta AI prompts. The output indicator reads the current iOS audio route. A Ray-Ban label comes from the Bluetooth output name and cannot establish that a microphone or a speaker works. The basic check leaves the microphone and Live off. The optional combined check below requests its own consent.

1. Verify that **Meta AI registration** and **Compatible glasses connected** both have checkmarks. Bluetooth audio by itself is insufficient.
2. Expand **Permissions** to see the current iPhone camera, iOS microphone, speech recognition and Meta camera grants. This check requests no access. Tap **Send test card** to try the display. A checkmark records that the SDK accepted the card. Select **I see the test card** only after you personally see “Your display is connected.” Use **Send test card again** to repeat it.
3. Point the glasses at a [test card](test-cards.html). Tap **Test glasses camera**. If Meta AI opens for permission, return and tap the test again. The app discards the first decoded frame and stops the camera. A checkmark confirms delivery. Use the normal camera and **Read text offline** to assess legibility separately.
4. To test all four functions together, select the glasses as the iPhone audio output. Aim at the card, tap **Test together → Start test** and allow microphone access. Wait for the “Sound check” lens card. Say a few words when the iPhone prompts you. The app checks for sound on the Bluetooth microphone for up to six seconds, then plays a short cue. It discards buffers without transcription or storage and keeps Live off. **Stop test** ends the check early.
5. Confirm **I saw the card and heard the cue** only if both happened on the glasses. This button requires a fresh video frame while the lens, Bluetooth microphone and spoken cue were active. A sound level alone cannot tell who spoke. If a route fails, reselect the glasses and retry. For an unavailable lens, capture one frame and release the camera before trying the lens separately.
6. Tap **Done**. The results are transient. With the debug launch argument, the app emits fixed test events to the attached developer console. Record only the test events. Keep system logs and identifiers private.

## Compare transport options

| Build | What to test |
| --- | --- |
| Wi-Fi camera | Use Config/Info.plist and Config/Camera.entitlements. DAT uses Bluetooth LE for control and a glasses-hosted Wi-Fi network for the camera. Internet access may continue over cellular. A LAN-only Mac can become unreachable. |
| Capture then reconnect | Use the same build. Take a single frame and let Wi-Fi return. Check that the glasses stayed connected, the frame is still selected and the Mac responds. Submit manually. Nothing should replay on reconnection. |
| Wi-Fi Aware | Use Config/Aware.plist and Config/Aware.entitlements on a compatible iPhone with iOS 26.5 or later and a matching profile. First pairing requires the code shown by the app. Declining pairing can fall back to the glasses hotspot. This experimental path needs independent testing. |
| Bluetooth Classic (default) | Config/Bluetooth.plist and Config/Bluetooth.entitlements support local development when Wi-Fi signing is unavailable. Check resolution and throughput separately. This path requires compatible firmware and is unsuitable as evidence that Wi-Fi capture works. |

The configuration files are relative to the iOS project. Keep the matching Info.plist and entitlements together. [Meta’s camera sample](https://github.com/meta/meta-wearables-dat-ios/tree/main/samples/CameraAccess), [display sample](https://github.com/meta/meta-wearables-dat-ios/tree/main/samples/DisplayAccess) and [release notes](https://github.com/meta/meta-wearables-dat-ios/blob/1.2.0/CHANGELOG.md) provide reference behavior.

## Check a long reply on the glasses

Use **Ask only** with Demo, the camera off and Live ended. Choose the glasses in Control Center. Turn on **Require headphones**, **Show replies in the lens** and **Read Codex answers aloud**. Use synthetic text for both requests.

1. Dictate “Reply with just CAMP 64.” Check the text, review and send. Look for **Listening**, **Thinking** and the short answer. Note whether you can read the whole answer in the lens and hear it only through the glasses.
2. Type “Start with CAMP 64. Write a 300-word camping checklist in plain English. Finish with the words FINAL LANTERN.” Review and send. Check the first words, last visible word and **More on iPhone**. Use **Full answer** to check what Codex actually returned. If the answer exceeds 1,200 characters, listen for the automatic cue. Tap **Read aloud** and compare the final words with the phone.
3. During a second manual playback, disconnect the headset. Check that speech stops and the phone stays silent. Reconnect and check that playback waits for a new tap. Confirm the selected headset in Control Center, tap **Read aloud** and check that the earlier interruption does not cancel this attempt. Restore your preferred settings afterward.

Record only the build, firmware, readability, timing, output route and whether each check passed. A display acknowledgement or a silent automated test cannot verify what you saw or heard.

## A repeatable field trial

Open [Camera test cards](test-cards.html) from the local checkout in the Mac browser. Press **1** for **PINE 27** (Sunday, water bottle, map, rain jacket) or **2** for **CAMP 64** (Friday, tea, lantern, sleeping bag). **Print both** gives two separate targets for testing with the Mac asleep. The page runs locally without an account or network connection.

Point the iPhone at the first card, take a frame and use **Read text offline**. Switch to the glasses and confirm the old frame clears. Show the second card, capture it and repeat. Reverse the order. Ask “What code, day and three items are on the current card?” in a separate test with Codex or Live. Check the selected frame and the answer separately, as the model can remember earlier turns.

1. Open **Settings → Field tests**. Choose a scenario, enter the optional firmware version from Meta AI (for example, V130 or 130.2) and toggle **Check connectivity** only if desired. A trial started with a camera already open has no before-capture measurement. A trial started during a call lacks complete usage. Start before both for a complete comparison. The labels record intended conditions. They do not change the device’s transport, enable video or start a paid call.
2. For a two-minute comparison, turn on **Two-minute timer**, then select **Start trial** and return to the main screen. Wait for the network label before opening the camera or starting Live. Check the project spending limits before any paid call. The countdown ends measurement only. Camera sharing and Live charges can continue until you stop them.
3. Open camera and test a spoken question, an interrupted answer and one follow-up. Check listening, working, reply and failure messages in the lens. If simultaneous lens and camera output fails, take a frame or close the camera and retry the lens. Confirm a dropped headset stops private speech.
4. Delegate a chosen frame to a disposable Mac project, cancel one request and review another. Confirm the selected destination before approving. Compare denial, a sleeping Mac, Wi-Fi to cellular handoff, weak signal, a Bluetooth drop, locking, force-quit and launch after permissions are revoked. Check that capture and writes stay off after reconnecting. Use only synthetic material.
5. Stop sharing, close the camera and end the call **before the timer expires**. Afterward, use **Field tests → Last trial** to rate the result before starting another run. Without the timer, choose an outcome and tap **Finish trial**. Manual measurement stops after 20 minutes. Repeat on both cameras and networks. With the Mac asleep, record offline behavior. Starting Live requires the Mac-hosted broker to be available.
6. Open a trial for the timeline. Compare first-frame time, reply and task times, battery, failures and bytes. Export before force-quit only if you want to retain results. The app stores at most 12 completed reports in memory, with at most 500 recent events each.

**Timing a readable preview.** In a separate camera-only trial, tap **Take frame** as soon as you can read the code and all three items. Check the selected image against the card and use **Read text offline** as a separate check. In the timeline subtract the **Opening** time for that camera from **Frame selected**. Record this interval as time to a confirmed readable still, including your reaction and the permission recheck. Also keep the earlier **first frame** measurement. It measures delivery and cannot establish readability. Record an unreadable frame or a rejected tap as a failed attempt and use a fresh trial for a retry.

**For matched comparisons**, run the same question and target separately from the failure exercises. Start a fresh trial for each attempt. Open one camera once and wait for the first frame. The timer records actual elapsed whole seconds. Finishing early or returning after a delay can put a timed run outside the 120 s target, which excludes it from comparisons. Only choose **Clear** if that describes the result.

| Mode | What the comparison needs |
| --- | --- |
| Snapshots | Take one new frame from that camera. Review and send one read-only task with the image and wait for its result. Leave Live off. |
| Voice + stills | Wait for Live to connect before tapping **Take frame**. Keep the call active through the permission check and submission to Codex. Wait for the task result and a Live reply. Keep video off. |
| Live video | Start one Live call, share the camera and ask a question after the first frame reaches the local WebRTC sender. Wait for the reply before ending the call. Skip the separate Codex task and still. |

The summary shows medians for two or more eligible runs. Use at least three for the field decision. The app matches mode, camera, stable Wi-Fi or cellular route, whole seconds, planned transport, firmware entry and the sleep, weak signal and connectivity settings. It cannot verify lighting, questions or declared conditions. A disconnect, failed attempt, interrupted call, mixed capture, unconfirmed source or incomplete measurement stays visible outside the medians. Live comparisons need a final usage receipt and at least one RTP sample. Late samples update only the original report. Each timing has its own sample count. Missing playback is excluded. Individual reports show battery, usage and media for comparison.

**Before sharing** review every completed trial. **Share completed trials** sends a text copy of all listed trials and their comparison. The app keeps up to 12 completed trials in memory. Clear them in Field tests or exit the app to remove them. **Clear reports** leaves shared copies and Meta SDK files untouched. A two-launch check found a complete value matching the paired device in a local diagnostic file, outside recognized device fields. Its meaning and retention period remain unknown. Reports exclude these files. Keep raw logs and app containers out of support requests.

**How to read the data.** The optional probes check [Apple’s test page](https://www.apple.com/library/test/success.html) and the paired Mac’s unauthenticated health endpoint. A positive result requires HTTP 200 at the requested URL with the expected success text or a positive JSON health response. They run at trial start, at 20-second intervals and around camera or network changes. After a delay, one current check covers the missed interval. The app cannot recover past network conditions. Changing the paired Mac or starting camera work before the first network observation excludes a run from matched comparisons. They measure endpoint reachability from the phone. The reported route is the iOS default path and does not identify the exact path taken by each request. API reachability and authorization require an actual successful call. A probe that started before switching may finish during the switch. Use the timeline’s start and finish times. Each sample labels the camera phase and route when requested. A change while waiting to send or during the check is marked even if the original route returns. Treat those samples as transitions. The guided camera check and the main viewfinder both report capture events. The app labels interrupted, duplicate and skipped checks and caps overlap at six pairs of probes.

Task and playback timings belong to the trial where the task was submitted. A result or review decision arriving after that trial ends is excluded from the next report. Live timing runs from the first input transcript to the first reply transcript. A question counts toward a video comparison only if a frame reached the local sender in the current sharing period before the first input transcript. The reply can arrive after sharing stops. Other questions stay in the timeline. Spoken reply timing starts at task submission and ends at the iOS speech synthesizer’s playback-start callback. It cannot measure the extra time before the wearer hears sound over Bluetooth. Prepared image bytes count queued JPEGs, including an unsuccessful submission. RTP bytes count sampled incoming and outgoing call payload. An unavailable counter differs from a measured zero. Neither figure measures network overhead or glasses-to-phone traffic. Phone and glasses percentages come from iOS and DAT at the start and end of each trial. Unplug the iPhone for battery measurements. A reported charging, full or unknown power state invalidates the phone comparison. Keep the same glasses connected. A missing reading, a switch or a disconnect leaves the glasses comparison unavailable. No device identifier goes into the report.

Estimated Live charges use the confirmed session duration and measured shared video time at [published rates](https://developers.openai.com/api/docs/models/gpt-live-1.2), excluding delegated backend fees. Confirm billing against the project dashboard. A receipt may take up to five seconds after stopping. Wait for the pending label to clear before exporting. If the trial ends during a call, its report stays partial. If any call in a trial lacks a receipt, the total cost stays unknown. Short runs are inadequate to establish long-term battery impact.

## Chrome and MockDevice MCP

### Run the preview

1. Install the [Meta Ray-Ban Display Simulator](https://chromewebstore.google.com/detail/meta-ray-ban-display-simu/jpjlmmodokemlepklkdbimceggpbjcll) in Chrome. It requests debugger and all-site access. A dedicated browser profile can isolate that access. Use the [Mac prerequisites](iphone.md#try-it-now-on-the-mac) and sign into the Codex CLI.
2. Double-click [Start Glasses Simulator.command](../Start%20Glasses%20Simulator.command). Keep Terminal open. The first run creates a dedicated iOS Simulator named **Display Preview**. Select that name in Device Hub to see the companion app.
3. Chrome opens [the local DAT preview](http://127.0.0.1:9000/). If the setup page appears, toggle the extension on that tab. Use the arrow keys to focus a button and Return to choose it. Open **Mac threads**, choose **Next**, then **Open**. The second synthetic answer contains **Aurora 42**. Select **Back** twice to return home.
4. To restart after clearing the lens, open **Settings → Meta Ray-Ban Display → Preview sample threads** in Display Preview. **Preview with mock Neural Band** switches to direct simulated band events. Use MCP input tools in that mode. Return to the sample threads button for Chrome navigation.
5. Control-C in the launcher terminates the preview app and releases both local ports. Close the tab. If the simulator shuts down, stop and reopen the launcher. If port 9000 is occupied, check the other process first.

Only the dedicated Debug simulator bundle starts the DAT test server. Local processes can read the lens and drive the mock while it runs. Use synthetic data. The built-in examples use the real thread renderer with two in-memory rows. They never query Mac history. The separate Demo bridge listens on loopback port 18789. The original Display Demo uses 18788. Camera capture and model submissions remain manual. A submitted task uses the signed-in Codex account.

### Connect Codex

From this trusted checkout run `python3 scripts/setup-mockdevice.py` once. It checks the pinned [Meta MCP files](https://github.com/meta/meta-wearables-dat-ios/tree/0b53e63aa8f2d45127d1887e8a425dd5236e3bf5/plugins/mwdat-ios/mcp/mockdevice) against SHA-256 digests and installs them under ignored `.private/`. The local `.codex/config.toml` registers the stdio server for this project. Check `codex mcp get mockdevice` and open a fresh Codex thread here.

With the preview running, ask Codex to connect using `mock_connect` with bundle ID `app.codexdisplay.preview` and the Display Preview simulator UDID printed in Terminal. Read `mock_device_state` and `mock_display_content`. Use the current button identifier with `mock_display_click` and read the result again. In direct band mode, send `mock_input_select`, `mock_input_nav` or `mock_input_back` with source `neuralBand`. Navigation also needs a direction such as `down`. Never reuse identifiers after a redraw.

With the interactive preview stopped, run `"./Start Glasses Simulator.command" --verify`. The two launches test simulated band events and native buttons via the configured MCP, validate the DAT page and remove the temporary pairing files. The automated check does not open Chrome. Use the manual steps above to check Chrome rendering. No paid Live request or physical glasses are needed.

## Simulator evidence and limits

Device builds omit the mock framework and the test video. Launch with the Xcode scheme argument `--mock-glasses` or choose **Simulate Ray-Ban Display** in Simulator settings. The simulator-only DAT path pairs Meta’s MockDeviceKit display model and streams the bundled, synthetic 720 × 1280 HEVC test card. The lens preview comes from DAT. Use normal Simulator ad hoc signing. In an isolated host, disabling signing prevented DAT initialization.

Run `DisplayTests/GlassesTests` in the CodexDisplay scheme on an iPhone Simulator. The app-hosted tests exercise camera delivery alongside display startup, capture stop, restart, denied permission, simulated power loss and reconnect without automatic capture. The Studio test takes a real frame from the simulated stream and runs Apple Vision locally. It checks for “Sunday”, “water”, “map” and “jacket”, then switches camera sources, takes a fresh frame and checks that late frames cannot reappear after backgrounding. The reporting tests check filtering and deletion of diagnostic events.

The simulator cannot verify physical pairing, visual legibility in a real lens, signing on the iPhone, audio routing, radio behavior, measured API spend or physical battery drain. Report those separately.
