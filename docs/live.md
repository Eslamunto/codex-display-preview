# Live voice and video

Codex Display supports a foreground, user-started WebRTC call. The phone sends speech directly to OpenAI. Video starts off. When enabled, the app forwards frames from the selected camera, at most ten per second. Turning video off removes the outbound video track and tells the model that the previous view is historical. An earlier frame can finish decoding after you stop sharing. Earlier images can also remain in the conversation. End the session for a fresh conversation.

Each **Share live** tap starts a new interval after the permission check. The app discards frames already queued at that point. For the iPhone it checks the [camera capture time](https://developer.apple.com/documentation/avfoundation/avcapturesession/synchronizationclock) and stops video if it cannot verify the timing. For glasses it checks when the Meta SDK first delivered each frame to the app. Earlier buffering inside the glasses or SDK remains unmeasured. Point the camera at a safe scene before you open it. Use a reviewed still when only one image should leave the phone.

**End call** stops the microphone, playback and outgoing video immediately. The app can wait up to five seconds for a final usage receipt before allowing another call. If the connection has already closed, it processes receipts already in the queue. **Final usage unavailable** means the app could not confirm the duration. Check the provider’s usage records before treating an interrupted call as free.

## Mac-hosted configuration

The selected deployment is the Mac only. No cloud route is active. When roaming, use [Start Live with Tailscale.command](../Start%20Live%20with%20Tailscale.command) and the [private Tailscale endpoint](../server/README.md#away-from-home). Pair using the same pinned address at home and over cellular. A sleeping Mac cannot accept a new call or project task. A call already connected may continue directly between iPhone and OpenAI.

Use a project with access to [GPT-Live-1.2](https://developers.openai.com/api/docs/models/gpt-live-1.2). Live calls use billable API access. A Codex subscription alone does not configure the broker. Use the paired Mac for local testing. To start calls while the Mac sleeps, choose a separate always-on Node host or the [optional Cloudflare Worker](../live/worker/README.md). The Worker requires the owner's hosting, account and hostname choices. It has its own setup and offline tests.

## Pair the Mac and check Live

For this installation, connect the iPhone and Mac to Tailscale. After the project key is securely configured on the Mac, open [Start Live with Tailscale.command](../Start%20Live%20with%20Tailscale.command) or run this from the repository root in a private Terminal.

```sh
./Start\ Live\ with\ Tailscale.command
```

The regular Mac launchers support project tasks only. If the phone says Live is off, type **quit** in the original Terminal, open the matching Live launcher and pair again. Check the new fingerprint and update the saved Live connection for that Mac.

The Live launcher starts the broker on Mac loopback and opens the bridge immediately. Keep the Terminal window open.

1. Scan the QR with iPhone Camera or type `usb` in Terminal with your unlocked iPhone connected by cable. Verify the fingerprint and enter the separate eight-digit pairing code. If it expires before pairing, type `pair` in that Terminal.
2. With one trusted and unlocked iPhone plugged into the Mac, finish any active call or pending task. Open [Set up Live via USB.command](../Set%20up%20Live%20via%20USB.command). Keep the app in the foreground. Wait for the Mac to report that the phone saved the connection. The phone must be paired to this exact Tailscale gateway on port 8787 using the identifier configured in `ios/Local.xcconfig`. This works without Universal Clipboard.
3. Open **Settings → Live voice and video** on the phone. Look for **Via paired Mac**. Choose **Check device token without starting a call** to verify the saved token again. Only the broker receives this authenticated check. It does not request microphone access, transmit media, reserve a call or contact OpenAI. A successful check verifies the device credential. Provider access, available credit and audio still need a real call.

**How the cable transfer works.** The helper uses Xcode to deliver a one-use request and the Mac’s address and certificate fingerprint to the app’s private cache. The iPhone checks the existing pairing before creating a temporary key. The Mac encrypts the separate device token with that public key. The iPhone decrypts it in memory, verifies both its Mac session and broker authorization, and reads back the saved Keychain entry before sending a success receipt. The helper never copies the OpenAI API key to the phone. The link that opens the app carries only a request identifier. No token is passed in a URL, clipboard or command argument.

**Restoring the connection.** From build 27 the iPhone saves the route with the device token in Keychain. Older pinned connections still require the same Mac address and fingerprint. Older unpinned connections use the previous route preference. If that preference is missing, check the route in Settings and save the correct connection again. A successful device check clears an earlier token rejection. Quota and provider warnings still need separate attention.

**If setup stops**, check the phone is unlocked and still on Tailscale. Verify the Mac connection and retry the USB helper. A timeout can mean the Mac missed the receipt, so check the saved connection first. If you have an independent Live connection, remove it only if you intend to replace it. The app also supports manual device token entry. The optional `copy` command places the token on the Mac clipboard and is unnecessary for USB setup.

An earlier launcher may have asked whether to copy before showing the QR. Build 3 supports its pinned gateway. The phone checks that the authenticated control request reaches the offer parser and that a second, synthetic credential is rejected. Neither request contains a WebRTC offer. To use the new Terminal commands on a subsequent run, launch the current version and pair again. Use **Forget locally** only if the previous Mac session has ended.

On upgrades the launcher keeps the existing Live directory, device token and usage counter. For new installations the launcher uses the configured device token or generates one in the owner-only file `~/.codex-display/live/device.token` on first use. If the Mac bridge restarts, pair again and update the Live connection. To rotate a generated device token, stop the launcher, remove its private token file, relaunch and replace the saved Live connection on the iPhone. Keep the daily counter intact. For a supplied device token, rotate that credential in the server environment instead.

The launcher passes a restricted environment to the project bridge. The phone receives no provider secret. **quit** stops both processes and prevents new calls through that gateway. End existing calls on the phone as well.

## If a call fails

| What the phone reports | Next check |
| --- | --- |
| Live off or Mac service unavailable | Check that the Mac is awake, Tailscale is connected and the Live launcher is still running. If the bridge restarted, use the new pairing. |
| Device token rejected | Verify the pairing, then repeat USB setup. Avoid sending another call until the device check succeeds. |
| Daily counter unavailable | Check the Mac account’s write access to the Live state directory. Keep the existing daily count. |
| Start limit | Wait at least five seconds between attempts. Check the daily start count before trying again. |
| OpenAI limit or access | Check the API project’s model access, usage, billing and [spend controls](#before-a-paid-trial). A successful device check only covers the connection to your Live service. |

Build 4 clears the device check result when starting a call, changing the credential or leaving the app. A successful retry clears the previous Live warning. It does not dismiss an unrelated warning.

## Start the Node service separately

Run one instance of `live/broker.mjs` under Node.js 22 or newer. It has no package dependencies.

Use your server's secret store, or a private, owner-readable `.env.local` in the repo root. Keep that file out of source control, screenshots and device logs. Supply the following environment variables.

| Variable | Purpose |
| --- | --- |
| `OPENAI_API_KEY` | Project API credential. Keep it on the authorization host. |
| `LIVE_DEVICE_TOKEN` | A separate random bearer token, preferably 32 random bytes encoded as hex. Enter this value on the phone. Replace it on the server and restart to revoke a device's ability to start more calls. |
| `LIVE_DAILY_STARTS` | Optional. Default 12 attempts per UTC day. Allowed range 1–100. |
| `LIVE_PORT` | Optional. Default 8791. Keep that default with the Mac proxy. |
| `LIVE_STATE_DIR` | Optional. A private, persistent directory for the accepted offer count, UTC date and next permitted start time. Defaults to `~/.codex-display/live`. Only one process may use this directory. |

From the repo root, run the following in a private terminal.

```sh
node --env-file=.env.local live/broker.mjs
```

Alternatively, inject environment variables through the service manager and run `node live/broker.mjs`. Keep credentials out of process arguments. In another terminal, `curl --fail http://127.0.0.1:8791/health` should return `{"status":"ok"}`. That checks the running service only. No OpenAI request is sent until a valid authenticated offer arrives.

## Available layouts

- **On the Mac** — Run the Mac server with `--live-proxy`. Its pinned HTTPS endpoint proxies `/live/v1/session` to the local broker. Use the paired Mac option in the app. The Live token is independent of the Mac's task credential. A sleeping Mac cannot start a new call in this configuration.
- **Independent Node host** — Place `broker.mjs` and `session.mjs` together on a separate trusted always-on machine with a private environment. Keep the broker on loopback behind private HTTPS. For example, on a dedicated Tailscale host with HTTPS enabled, run `tailscale serve localhost:8791` and restrict tailnet access to your iPhone. Keep both processes running. Use the resulting HTTPS origin as the standalone Live server on the phone. The app appends `/v1/session`. Verify that you can start a fresh call on cellular with the Mac asleep before relying on this arrangement. See [Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve).
- **Simulator** — A local test can use `http://127.0.0.1:8791`. The physical app requires HTTPS. Do not expose the raw HTTP port or Codex App Server to the internet.

A reverse proxy must preserve Authorization, Content-Type, Content-Length and the body. Disable request and response body logging. The broker accepts native JSON requests of at most 64 KiB, checks the bearer token, validates the WebRTC offer and allows one attempt every five seconds. An accepted offer consumes a daily slot even if OpenAI rejects it. The Mac saves the next permitted start time with the count so the five-second wait survives a restart and UTC midnight. Existing counters keep their count and gain the deadline on the next accepted offer. A repeated SDP offer is rejected during the same process and UTC day.

## Data and cost controls

The [WebRTC exchange](https://developers.openai.com/api/docs/guides/voice-webrtc?api=live) uses `POST /v1/live/sessions` with a fixed model, client delegation and `store: false`. The broker returns only the SDP answer tied to that peer's offer. It does not relay voice or video. Signaling can contain network addresses. For rate limiting, the Node service saves the UTC date, count and cooldown deadline. Offer digests stay in memory. The Worker retains replay digests for 24 hours. Disabling optional Live storage does not override the provider's applicable data policies.

The phone starts audio after receiving `session.started`. [Mute](https://developers.openai.com/api/docs/guides/live-conversations) immediately silences the outbound WebRTC track and asks Live to mute input. Resuming requires the matching acknowledgment. The audio unit can remain active for playback, so iOS may still show microphone use. End the call to release audio. Check the selected output before sharing sensitive information.

**If Live stops responding** during setup, tap **End call**. After the WebRTC answer arrives, the phone waits up to 15 seconds for the session to start. While it waits, Live audio stays off and early captions and task proposals are ignored. A failed or disconnected transport, a closed data channel or a recognized session error or closure stops the call. A malformed usage value cannot keep media running. To retry, check connectivity and tap **Start live voice → Start voice** again. The new call starts with video off.

**If the glasses disconnect** during microphone approval, call setup or a private conversation, the app cancels the attempt when it detects the loss. A replacement microphone also stops an active private call. On the iPhone, check the selected output, reconnect your headset and start a new call explicitly. Reconnecting alone does not restart audio or video.

For a Bluetooth hands-free call, both the headset output and microphone must be ready. The app waits up to 1.5 seconds for the switch with WebRTC audio disabled. A wired headset can still use the phone microphone. A call started on the phone can adopt a first headset. After that, losing the headset ends the call.

The iPhone keeps a short window of captions in memory. A [delegation request](https://developers.openai.com/api/docs/guides/live-delegation?delegation-mode=client) offers a transcript for phone review. Verify the wording, selected frame, project and action. Images or speech alone cannot authorize a file change. A result returned to the call may be spoken aloud. Review sensitive content before sharing. Each Live proposal needs a fresh review, even if the question repeats. **Read the result in this Live call** applies only to the current review. Removing the image clears that choice.

The app requests closure after five minutes, when the user exits, or when the app backgrounds. Muting does not end billing. A compromised device token could make calls outside the app's timer. When you end a call, microphone, playback and video sharing stop immediately. The app waits up to five seconds for final usage before showing Start again. A confirmed close reports cumulative seconds. If the receipt is missing or unreadable, the phone shows **Final usage unavailable**. Compare measured data with the provider's usage dashboard. RTP payload bytes exclude signaling, transport overhead and the glasses-to-phone link.

## Before a paid trial

1. Open the [API Platform](https://platform.openai.com/settings/organization) and select the project that owns the Mac broker’s key. Under **Limits → Spend**, check the monthly amount, alert threshold and **Enforce a hard limit** setting. Check for a separate limit on the key. An alert alone permits further spending. Even with enforcement, [OpenAI documents a short delay](https://developers.openai.com/api/docs/guides/spend-limits) during which additional charges can accrue.
2. Check [project usage](https://platform.openai.com/usage) before and after the trial. Compare the call time and confirmed seconds with the phone’s receipt. A missing receipt leaves cost unknown. The five-minute timer and daily start count cannot guarantee a dollar limit.
3. If the phone reports an OpenAI limit, check usage and limits before retrying. The broker maps provider HTTP 429 responses to `live_limit`, so the phone cannot identify which limit applied. A Mac start limit (`start_limit`) means the broker blocked the offer locally. A successful device check confirms the token even when either limit applies. A successful USB retry can clear a setup error. It does not resolve warnings about provider access or start limits.

## Offline verification

To test the [Mac gateway with a simulated provider](../server/README.md#live-gateway-while-the-mac-launcher-is-running), use the isolated simulator command. The running Mac launcher and paired phone can stay connected.

Run the broker tests from the repository root. Upstream responses are synthetic.

```sh
node --test live/broker.test.mjs live/local.test.mjs live/usb.test.mjs
```

After running `scripts/bootstrap.sh`, exercise native WebRTC against a second local peer. Substitute an installed simulator if needed.

```sh
cd live
xcodegen generate
xcodebuild -project LivePeer.xcodeproj -scheme LivePeerTests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5' \
  -parallel-testing-enabled NO test
```

The native tests use synthetic pixels and disabled audio hardware. They verify local SDP negotiation, video attachment, detachment and reattachment, RTP byte counts, data-channel messages, overlapping captions, review before delegation, rejection, retry, route loss and close confirmation. They cannot prove account eligibility, voice quality or a physical Bluetooth route.

## Physical acceptance

1. Start with a known headset route. Ask a question, interrupt the answer and ask a follow-up. Confirm playback stays private. Disconnect the headset and verify that the call stops.
2. Show a harmless printed card to the iPhone, then a different one to the glasses. Share video explicitly. Ask about the current card, switch sources and ask again. Turn sharing off and continue by voice.
3. Ask Codex to draft a task list. Review the proposed request before submitting. Verify the assistant remains conversational during the task and speaks only a verified result.
4. Repeat over cellular with Tailscale connected and the Mac awake. Then put the Mac to sleep and check that a new call and a new project task are unavailable. Check interruption, backgrounding, cancellation and loss of network.
5. Compare equal-length sessions and note measured time to first spoken reply, payload bytes, battery change and provider usage. Keep raw recordings, credentials and identifying details out of the evidence.
