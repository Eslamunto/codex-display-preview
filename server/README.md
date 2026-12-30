# Mac bridge

The iPhone sends one confirmed task, its selected project and optionally one JPEG or PNG to this service. It runs Codex through local standard input and output. The only supported file write creates a new Markdown file after the phone approves the exact text. There is no shell, raw Codex RPC, general proxy or external connector endpoint.

## Read-only thread history

[Start Threads.command](../Start%20Threads.command) starts a separate listener on Tailscale TCP 8788. Restrict the port to the intended iPhone. Existing project and Live credentials do not authorize it. Leave the original launcher running. To choose folders, run this from the repository root, replacing the example paths with up to twelve distinct, non-nested project directories.

```sh
./Start\ Threads.command "/path/to/first-project" "/path/to/second-project"
```

The [phone instructions](../docs/glasses.md#browse-with-the-neural-band) cover the dedicated QR and code. The phone stores a separate Keychain item. Restarting the listener changes its certificate and ends the pairing. The listener accepts pairing and revocation at `/v1/threads/pair`. Authenticated GETs read `/v1/threads/check`, `/v1/threads` and `/v1/threads/<uuid>`. No task, review or model execution is available through this connection.

The Mac uses [Codex App Server](https://developers.openai.com/codex/app-server/) to list up to 50 recent indexed, unarchived conversations for the exact selected working directories. Worktrees have separate paths. The list is a snapshot of saved history, independent of which desktop tabs are open. Opening an item rechecks the list, then reads up to three recent turns. Only the latest completed answer found there goes to the phone, with whitespace collapsed and length capped at 4,000 UTF-16 units. Titles and answers can contain private information. No transcript is saved by the browser. Use the Mac for full history, code formatting or anything requiring action.

Run `node test/threads-tailnet.mjs` from this directory for an opt-in check using port 18787, a temporary empty project, the local Codex index, Apple Vision QR decoding and a disposable pairing. It performs no model turn and does not use the paired phone.

## Voice replies to saved threads

[Start Voice Replies.command](../Start%20Voice%20Replies.command) launches the opt-in `--threads-only --voice-replies` service on Tailscale TCP 8789. Limit access to the intended iPhone. Use the same folder arguments as the read-only launcher. Keep both windows open to retain both pairings. The voice credential permits adding text to eligible conversations. Its separate pairing and revocation endpoint is `/v1/replies/pair`. Keep this credential private. The server trusts the paired app to perform transcript review.

A GET for a saved answer includes a three-minute, single-use ticket only when the latest turn has completed with an answer and no other writer was detected. On macOS, the voice listener checks for an open handle on the selected thread’s writer lock with `lsof`. The file alone can outlast the writer. The bridge never acquires, deletes or changes the lock. An open handle yields `writerActive: true` and the saved answer without a ticket. Browse only skips the check.

The check is advisory. If the lock layout changes or the probe fails, Codex still decides whether a resume is allowed. A matching active-writer refusal during resume yields `not_sent` with `reason: changed` and `writerActive: true`. Earlier phones interpret this as a changed thread. Other errors do not set the flag.

Opening a different answer or fetching the list replaces or clears the offer. POST `{ticket,text}` to `/v1/threads/<id>/replies` once. Look up the result using GET `/v1/threads/<id>/replies/<ticket>`. The listener holds one receipt in memory for up to five minutes after completion or until the next send. Revocation clears it and interrupts local work. A confirmed turn may already be saved.

The listener waits for the `turn/start` response and checks the streamed turn ID. Before reporting `completed`, a separate Codex session checks that the new turn immediately follows the reviewed turn in the selected conversation. Both must be complete. The saved turn must contain exactly the reviewed text and the same final answer. The listener briefly retries history reads if the new turn has yet to appear. An unconfirmed result after submission leaves delivery uncertain.

A conflict (HTTP 409) can mean an earlier send already consumed the ticket. Read the receipt with the same thread ID and ticket. Never repeat the POST automatically. Updated listeners return `not_sent` only for a confirmed rejection before dispatch. The reasons are `expired` (unused ticket), `changed` (thread or project no longer eligible) and `unavailable` (setup failed). The latest unused expired ticket stays verifiable for up to five minutes after expiry without replacing an accepted receipt. A `failed` receipt or a missing confirmation can still mean the turn was saved. Check Mac history first.

A running listener keeps its original behavior until restarted. Updating the phone alone keeps the current pairing and adds receipt recovery. Restarting the Voice Replies listener changes its pin and requires a fresh Voice Replies pairing.

Before resuming a saved conversation, the Mac checks project membership and the latest turn. It reads the selected project's effective settings to disable both user and project MCP servers for the voice session. Desktop tools such as MockDevice stay available to the desktop. After resume the bridge verifies the thread ID, directory, idle state, read-only profile and disabled connectors. It refuses the reply if an integration is still starting, has failed or exposes tools. It checks the latest turn again before sending. Voice mode provides no project tools or shell and rejects dynamic tool calls. It uses the bridge's default supported model. The confirmed text and answer persist in Codex history and count toward ordinary Codex usage. Avoid simultaneous edits in another client. The last check and the new turn are separate operations. A desktop tab may need reopening to see the change.

Run `node test/threads-tailnet.mjs --voice-replies` on macOS for the opt-in routing check. It reads a completed answer while its writer is open and obtains a ticket only after release and a fresh open. A second synthetic conversation then becomes the newest. The test checks the QR and pinned connection, rejects replay, verifies exactly one reply and retained context on the reviewed conversation, verifies the second conversation stayed untouched and archives both. It uses three regular Codex turns in a temporary folder on the isolated port. No Live call or device is involved.

For the iPhone simulator path, choose an idle simulator and run `npm run test:ios -- --tailnet --voice-replies --simulator <UDID> --port 18787` from this directory. This opt-in check uses two real Codex turns in a temporary Demo. It starts the first turn with desktop-style permissions, then the Swift client reviews a synthetic transcript and sends it through the restricted Voice Replies listener. The test checks the answer and saved history, revokes the temporary pairing and archives the fixture. This does not exercise a physical microphone, Neural Band or lens.

## Start on a Mac

Use Node 24.12 or newer (tested with 26.12), the Codex CLI (tested with 0.164.0), and a signed-in account with an image-capable model. Run these commands from this directory. The bridge has no third-party runtime dependencies.

```sh
codex login status
npm run doctor
npm start -- --lan auto
```

If needed, sign in with `codex login`. The doctor starts an ephemeral session, checks the model inventory and tool restrictions, then exits without a model turn. Append `-- --list-skills` to list host skill names locally. These are excluded from delegated work.

1. On a trusted private Wi-Fi network, keep the server running in a local terminal. If automatic discovery finds multiple interfaces, give the Mac’s assigned private IPv4 address explicitly with `--lan <IP>`. Only an assigned RFC 1918 IPv4 address is accepted.
2. Scan the QR using the iPhone Camera app and open Codex Display. It fills in only the private address and certificate fingerprint. Compare the fingerprint suffix shown in Settings to the Mac before entering the separate code. If the QR is unavailable, enlarge the terminal and type `pair` or paste the entire printed HTTPS address including `#` and the fingerprint. Keep the fingerprint and eight-digit code private. The app verifies the TLS certificate pin, hostname and validity. The certificate is local to this launch and has a 14-day validity window.
3. Enter the eight-digit code once within five minutes. Five wrong attempts disable it. Type `pair` in the Mac terminal to request a fresh code, `revoke` to disconnect the current phone and clear tasks, or `quit` to shut down. After a restart, forget the old pairing locally on the phone and pair with the new address and code.
4. Choose **Demo**. Ask “Read Welcome.md and tell me the marker and the color of this card” with a colored test object in view. Expect **Aurora 42** and the color of the selected frame. Try a draft, inspect the target and body, and choose whether to save it. The approved file appears in the demo directory.

An optional `--port` changes the default 8787. For the iOS Simulator on this Mac, run `npm start` and enter `http://127.0.0.1:8787`. Plain HTTP listens only on loopback. For noninteractive test harnesses, `--pair-file /path/to/new/file` writes a code once with mode 0600, removes it after use or expiry and suppresses it in terminal output. Use a private temporary directory.

## Try the iPhone simulator

With Xcode, an iPhone simulator, XcodeGen, Node and a signed-in Codex CLI, double-click [Try in Simulator.command](../Try%20in%20Simulator.command). It prepares any missing frameworks, opens **Display Demo** with Meta’s simulated Ray-Ban Display glasses and pairs it privately to a dedicated loopback service on port 18788. The app has its own bundle identifier and Keychain. The one-use code passes through a temporary file readable only by your Mac account. The launcher keeps it out of arguments and logs.

Tap **Open camera**, then **Take frame**. Ask “What should I pack? Also read the marker in Welcome.md.” Tap **Review** and check the image before choosing **Send to Codex**. Only sending the request uses your Codex model. The demo folder starts with a fresh copy of Welcome.md. Approved drafts stay under `.private/demo-*` in the folder printed by the launcher. Keep the terminal open until you finish, then press Control-C to revoke this demo pairing and stop the service.

From the repository root, `"./Try in Simulator.command" --verify` runs two private pairing cycles and checks simulated glasses connectivity without opening Simulator's window or sending a model request. It closes the test app and shuts down the simulator if the check booted it.

## Select local projects

```sh
npm start -- --lan auto --project "$HOME/Examples/Whiteboard" --project "$HOME/Examples/Sketches"
```

Use only dedicated folders whose contents may be sent to the selected Codex model. Each folder needs a distinct name and location. The bridge rejects aliases of the same directory and folders nested inside another selected project. Explicit paths replace the demo. Every allowed project is available to the one paired phone. Projects are trusted local data, so keep credentials and private business records elsewhere. Do not modify paths or symlinks under the service while it runs.

* Each project gets a separate ephemeral Codex process and thread. Follow-up turns reuse that thread. The CLI operates in an empty scratch directory using a read-only permission profile with network access disabled for commands. Shell, web search, plugins, hooks, MCP servers, host skills and computer control are disabled. The service checks isolation before starting a model turn and rejects unexpected tool calls.
* The model may list and read selected project source, Markdown and plain text files through two bridge tools. Bounds are eight levels, 5,000 scanned entries, 800 returned files and 128 KiB per file. Hidden paths, symlinks, hardlinks, generated folders, credential-like names and approved output files are excluded. This filter cannot detect every secret inside a permitted file.
* A task may answer or propose a draft. There is no edit, overwrite, command or send action. A one-time review challenge is bound to the task ID, immutable body, project and filename for five minutes. Saving uses exclusive creation, flushes the new file and checks the bytes before returning success. If verification fails, inspect the destination before making another request.
* Results and the Codex thread are held in memory for about 30 minutes after use. A timeout or cancellation ends that project's active Codex process. Revoking or stopping the bridge discards its in-memory sessions. A network interruption does not imply cancellation. Reconnect and poll the original ID before deciding whether to retry. The bridge deduplicates request IDs for the pairing lifetime.
* The Mac process does not log requests, save camera files or write transcripts. The selected frame, request and any project text read enter the Codex model context and are subject to account data controls. Approved files stay on the Mac. The Live service has separate permissions and retention.

## Away from home

Connect the Mac and iPhone to the same [Tailscale network](https://tailscale.com/docs/how-to/quickstart). Use [Tailscale access controls](https://tailscale.com/docs/features/access-control/grants) to restrict TCP port 8787 on the Mac to the intended phone. From `server/`, start the private bridge while you have both devices with you.

```sh
npm start -- --tailnet
```

The bridge runs the [Tailscale CLI](https://tailscale.com/docs/reference/tailscale-cli?tab=macos) with `status --json --peers=false`. It tries the macOS app binary first and looks for `tailscale` on your PATH if the app binary is missing. It requires a running backend and one of [Tailscale’s IPv4 addresses](https://tailscale.com/docs/concepts/tailscale-ip-addresses) in `100.64.0.0/10` assigned to this Mac. It binds only to that address and uses the same local TLS certificate and pairing checks as Wi-Fi mode. It makes no changes to Tailscale, DNS, routing or your account. There is no need to configure Serve, Funnel or port forwarding.

On iOS 17+, all three app profiles declare one [App Transport Security exception](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsexceptiondomains) for `100.64.0.0/10`. This lets the app [evaluate the paired certificate](https://developer.apple.com/documentation/bundleresources/information-property-list/nsexceptionallowsinsecurehttploads) on a shared address. The range also includes addresses outside Tailscale. The app requires HTTPS plus the full SHA-256 fingerprint for these IPv4 addresses, including restored credentials. It still checks the host, port and certificate validity and refuses redirects. No CA is installed on the phone.

Scan the QR or copy the entire pinned address, then enter the code as above. On an Xcode Mac, you can also type `usb` and press Return with one unlocked and trusted iPhone connected by cable. This opens the standard Codex Display app with just the address and fingerprint. Verify the fingerprint ending and enter the eight digits separately on the phone. Use the QR for custom bundle identifiers. If the code expires, type `pair` in the same Terminal. The address stays valid until the bridge stops.

Keep both devices connected to Tailscale, keep the Mac awake and leave the terminal open. Turn off Wi-Fi on the iPhone and try a Demo request on cellular. Check the project marker in the response. When moving between Wi-Fi and cellular, keep `--tailnet` running. Switching from `--lan` or restarting the bridge requires fresh pairing.

Use `--tailnet` or `--lan` separately. Both accept `--port`, `--project`, `--pair-file` and `--live-proxy`. For a different port, restrict access to that port in Tailscale as well. If Tailscale is signed out, disconnected or missing a matching address at startup, the bridge stops. Check both devices and retry. An unavailable Mac cannot execute a task.

For optional Live conversation via this Mac, start the [separate broker](../live/) on 127.0.0.1 port 8791 and add `--live-proxy` to the bridge. Select the app’s through-Mac option and supply the **broker device token**, never the OpenAI key. This enables only `POST /live/v1/session` and uses a separate bearer credential. This path depends on the Mac. Use an independent trusted HTTPS broker for Mac-independent conversation. Revoking a Mac pairing does not revoke a separate Live credential.

## Run checks

```sh
npm ci --ignore-scripts
npm run check
npm run test:live
npm run test:ios
npm run test:ios -- --lan auto
npm run test:ios -- --lan auto --ui
npm run test:ios -- --lan auto --live-gateway
```

The first two commands install development tooling, typecheck, and run offline tests with synthetic data. The next four commands use the signed-in Codex account and consume model usage. The final gateway check runs a local provider fixture and requires port 8791 to be free. They operate on disposable folders. The live Node tests verify image understanding, project reads, thread isolation, HTTP review, one-time approval and cancellation.

The iOS tests also require Xcode, xcodegen, the app frameworks prepared by [bootstrap](../scripts/bootstrap.sh) and a local iPhone 17 simulator. Use `--simulator <UDID>` to change it. They build an isolated app bundle in temporary DerivedData, inject a one-use pairing fixture with restricted permissions, and test the Swift client against a private demo service on port 18787. The LAN variant verifies an incorrect pin is rejected before pairing with the real certificate.

The integration starts with a synthetic red JPEG and a local project marker. It reconnects through the saved Keychain pairing, then asks Codex to transcribe a new image from the Meta DAT simulator. The app must clear the selected frame, activate the simulated lens, and receive all four expected packing-board terms. A follow-up draft uses the same thread without resending media. The harness checks the approved file, rejects a second approval and checks privacy cleanup. It deletes the test bundle and scratch project. Simulator results do not establish physical iPhone, Wi-Fi transition or glasses behavior.

The `--ui` variant prepares a dedicated Keychain session, launches the app with a simulated camera and taps through the same screens as a user. It checks the first answer, confirms no second attachment, then terminates the simulator app while the file review is open. After relaunch it checks that the camera is off and approval requires opening the review again. It compares the destination and proposed contents with the original, approves once and revokes. The Mac checks that exactly one file was saved.

The `--live-gateway` variant uses a generated device token, two actual WebRTC peers, the TLS bridge and the loopback broker. Only the provider and microphone hardware are simulated. It checks for cross-use of credentials, video opt-in and continued captions after sharing ends.

### Verify the Mac’s private address

For a pairing-only check, select a separate iPhone simulator in the iOS simulator list. In `server/`, set `SIMULATOR_UDID` to its identifier and connect Tailscale.

```sh
npm run test:ios -- --tailnet --pair-invite --simulator "$SIMULATOR_UDID" --port 18794
```

The [pairing test](test/pair-invite.ts) uses a disposable listener on the Mac’s Tailscale address. It renders the same address-only QR as the launcher. [Apple Vision](test/read-invite.swift) decodes the terminal blocks locally. The simulator opens that URL, checks the fingerprint suffix, submits a code past its five-minute lifetime and retries by manually entering the full address and a fresh code. A relaunch with another fingerprint must preserve the saved Mac. The listener verifies project access and revocation, rejects task traffic and checks the temporary Demo for changes. It never invokes Codex or a paid Live service.

The two codes belong to separate test sessions behind the same certificate. Only the clock for the first code advances. The temporary fixture is readable only by its owner and is consumed at test startup. The runner deletes its scratch directory, including Xcode activities, at exit. Treat interrupted runs and diagnostic bundles as private. This exercises iOS URL handling. A physical iPhone Camera scan is a separate field check.

#### Integration checks using Codex

Sign in to Tailscale on the Mac. Run each check separately from `server/`. The default test port is 18787, so the regular phone bridge can stay on 8787. Add `--simulator <UDID>` for a separate test simulator if Display Demo is running.

```sh
npm run test:ios -- --tailnet
npm run test:ios -- --tailnet --ui
npm run test:ios -- --tailnet --camera-switch
npm run test:ios -- --tailnet --live-task
npm run test:ios -- --tailnet --connection-loss
npm run test:ios -- --tailnet --outage
npm run test:ios -- --tailnet --review-outage
```

These seven checks use the signed-in Codex account and disposable project data. The first checks the certificate pin and a full project workflow. The second drives the review UI. The other five exercise the same Swift client, bridge and Codex App Server on a [test listener](test/ios-bridge.mjs) with an isolated pairing.

- `--camera-switch` submits three reviewed images with the same question in one conversation. The simulated phone shows the Friday card with “Orchid”, the DAT mock shows the Sunday list, and the phone returns with “Harbor”. Both local OCR and Codex must identify the current card without including the previous items. The bridge verifies three different images, three read-only turns, revocation and an unchanged Demo. The camera assignment here differs from the physical walkthrough because the mock glasses use the bundled Sunday video.
- `--live-task` uses a local WebRTC peer, mock glasses and a temporary broker port. The test selects one frame for a reviewed request. It checks that dialogue continues during the task, then verifies the Codex answer against the card and file marker, lens delivery, one opted-in report to the call and revocation.
- `--connection-loss` interrupts TLS responses on the test listener only. It drops the submission receipt, interrupts the first approval before dispatch, then loses the receipt after a second explicit approval and verified save. The test checks the lens review prompt, reconnects by ID, tolerates an unavailable Mac and compares the one resulting file with the approved text. The installed phone and its pairing are untouched.
- `--outage` acknowledges one read-only request, closes the temporary listener, verifies that TCP connections are refused twice about 22 seconds apart, then restores the original endpoint and certificate. The simulator checks the offline state, disabled actions, automatic recovery and original answer. The [listener](test/outage.ts) rejects replay, approval and cancellation. It checks the Demo contents and credential revocation. The Mac remains awake throughout.
- `--review-outage` opens a draft from a mock glasses frame. On the second matching review poll the separate listener goes offline for 22 seconds. The test requires the app to hide the sheet and keep it closed on recovery. A fresh tap must show the same text and destination. Only one decline of that exact proposal can reach the handler. The test verifies revocation and an unchanged Demo.

#### Live gateway while the Mac launcher is running

Use an idle simulator and a separate test port. Run from `server/` with Tailscale connected.

```sh
xcrun simctl list devices available
npm run test:ios -- --tailnet --isolated-live-gateway --simulator "<UDID>" --port 18793
```

The [test listener](test/ios-bridge.mjs) uses the production Live proxy with a temporary loopback broker and a simulated provider. The launcher keeps ports 8787 and 8791. The test blocks task requests, checks the temporary Demo for changes and requires a failed project read after revocation. No Codex task or paid Live session is needed.

The [iOS test](../ios/Tests/LiveGatewayTests.swift) uses a fresh app bundle, verifies the certificate pin and tests both credential types. It restores Live after a simulated loss of preferences, retries after rejection and switches off mock glasses video before receiving another question and answer over local WebRTC. Audio hardware stays off.

For a separate check of the production gateway command, run `npm run test:ios -- --tailnet --live-gateway` with the simulated provider only when port 8791 is free. Skip it while the regular launcher is running.

The simulator checks the Mac’s Tailscale IP on the same machine. To verify remote connectivity, repeat the Demo marker test from the actual iPhone with Wi-Fi disabled.

## HTTP contract

All requests except health and pairing require `Authorization: Bearer <device token>`. Use JSON and the paired base address. The optional Live route uses its own broker token. Errors return a non-success HTTP status and a JSON `error` field.

| Request | Body or result |
| --- | --- |
| GET /health | Liveness only |
| POST /v1/pair | Exchange `code` for `token` |
| DELETE /v1/pair | Revoke and clear tasks |
| GET /v1/projects | List allowed `id` and `name` pairs |
| POST /v1/tasks | Supply UUID `id`, `projectId`, `text`, `mode` of ask or draft, and optional raw `imageBase64` up to 5 MiB decoded |
| GET /v1/tasks/{id} | Return current state, progress, answer, error or pending approval |
| POST /v1/tasks/{id}/cancel | Supply an empty JSON object |
| POST /v1/tasks/{id}/review | Supply `approvalId` and a `decision` of approve or deny |

The client can poll at one-second intervals while running. Timeout is two minutes. Status values are queued, running, review, completed, cancelled and failed. A review includes its id, destination, content and UTC expiry.
