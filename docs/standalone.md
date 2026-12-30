# Codex Display for Meta Ray-Ban Display

[Start Standalone.command](../Start%20Standalone.command) runs the web app in Chrome on the Mac. It works without the iPhone app, Xcode, MockDevice or a connected pair of glasses. The [native preview](glasses.md#chrome-and-mockdevice-mcp) still exercises the iPhone implementation separately.

**For offline samples, choose Start Standalone.** Leave the Mac unlinked. Both **Start Display Demo** and **Start Display Relay** open public HTTPS tunnels for glasses. Review [what the host can see](#trust-and-privacy) before opening either launcher.

## Try it on the Mac

1. Use Node.js 24.12 or newer. A regular browser works for samples. Chrome with Meta’s Display Simulator extension adds a simulated lens. Use a trusted Chrome profile. An extension with page or debugger access may see what you type. The real question path also needs a signed-in Codex CLI.
2. Run `node display/launch.mjs --no-open` from the project root and open the printed address. On a Mac you can also double-click **Start Standalone.command** to open Chrome. Keep that Terminal open. The launcher serves [the local page](http://127.0.0.1:18790/) on this Mac only. If the port is busy, check for an existing launcher before entering a code.
3. If installed, toggle **Meta Ray-Ban Display Simulator** on that tab. Move with the arrow keys and select with Return. Open **Pack for Sunday**, choose **Next**, then **Done**. Browser Back returns to the previous screen. Both sample threads are built in and work without signing in.
4. For a real request, choose **Link Mac**. In the standalone Terminal type **P** and press Return. Type the eight digits directly on the Link Mac screen and choose **Link Mac**. Decline any browser password save prompt. The code expires in five minutes or after five failed attempts. A new code ends the previous session.
5. Select **Ask Codex**. Choose a quick question or type up to 120 characters and choose **Review question**. Use **Edit** to change it. Only **Send** starts a turn with the Mac’s signed-in Codex account. The question and relevant Demo content go to Codex. Normal account limits apply. The expected marker in Welcome.md is **Aurora 42**.
6. Choose **Done** to see the latest answer and ask a follow-up. **Check status** looks up the original request after a connection failure. **Cancel request** stops local work where possible. A submitted question may already have reached Codex.
7. Select **Demo → Disconnect** to clear the session. Hiding the page clears its state and requests disconnection. Use **R** then Return in Terminal to revoke access even if the browser loses contact. **Control-C** stops this launcher. Neither operation changes the phone pairings.

## What is protected

The [local server](../display/server.mjs) binds IPv4 loopback. It serves a fixed list of assets, checks Host and the exact same origin on JSON requests, disallows framing and uses no cookies, cross-origin access or persistent browser session storage. The one-use code yields one in-memory bearer token for at most 15 minutes and 30 distinct requests. The browser checks the session every ten seconds while linked. Revocation cancels the active turn and removes the temporary project. A hidden or closed browser may miss a disconnect request. Server expiry still applies.

Each session gets a fresh copy of the synthetic Demo Welcome.md. The [existing agent](../server/src/codex.ts) runs an ephemeral conversation with file listing and reading scoped to that copy. The endpoint exposes no saved threads, project selection, writes, shell, camera, microphone, Live or arbitrary proxy. It retains the latest receipt in memory, rejects reused IDs with changed text, permits one active request and stops waiting after two minutes. Use synthetic questions. Local processes and browser extensions are part of the trust boundary. The local page uses loopback HTTP. Never forward this port or put this development server behind a public tunnel.

## From simulator to the glasses app grid

Open [Start Display Relay.command](../Start%20Display%20Relay.command) on your Mac. It uses Node.js 24.12 or later, your signed-in Codex CLI and the configured ngrok v3 agent. Keep the Mac awake, online and using this Terminal window. Check the address the launcher prints on every restart. If the address is busy, check for an existing launcher. Never forward the simulator or iPhone ports.

Follow [Meta’s shortcut instructions](https://www.meta.com/help/ai-glasses/1472020155098207/) for an eligible adult account and glasses firmware v131 or later. On the paired phone open **Meta AI → Menu → Device settings → Apps → Manage → Add a shortcut**. Enter the exact HTTPS address printed by Display Relay. Use the stable site when configured. Launch it from the glasses app grid. If already installed, reload the shortcut. Check that Link Mac mentions B, T and P. On a direct ngrok installation the [free ngrok warning](https://ngrok.com/docs/pricing-limits/free-plan-limits) may show the public IP. Continue only on the expected hostname. Stop on certificate errors or unexpected redirects.

### Stable glasses shortcut

If you configure your own Vercel site, its address stays the same across Mac restarts. The app shell and samples are public. The Mac must be awake with **Start Display Relay.command** running for linking, saved history or replies. Run the launcher again after a restart. Use the same shortcut. Do not enter a code in the separate Display Demo window.

Keep the hosted app and Mac relay on the same revision. Only the [public release](../display/assets.mjs) and two [external rewrites](https://vercel.com/docs/routing/rewrites) are deployed. The Mac checks the assigned ngrok address and the exact browser origin separately. Only **/offer** and **/exchange** are forwarded. The Mac compares the site with its packaged assets using a mobile browser request before opening saved access. If a file changed or a warning appeared, pairing stays locked.

To set up hosting, create the ignored file `.private/display.json` under the project root. Create the directory first if needed. Replace both examples with your own production Vercel domain and assigned ngrok domain. Omit paths and trailing slashes. Keep both addresses out of version control.

```json
{
  "site": "https://your-project.vercel.app",
  "upstream": "https://your-tunnel.ngrok-free.dev"
}
```

Run `node display/site.mjs` from the project root. It prints a temporary directory and uploads nothing. Inspect its contents, then link only that folder to your Vercel project and deploy it to production. Never deploy the checkout or import the private repository. Restart the standalone relay after a release. Verify the public files and locked routes before pairing. If a release fails, restore the previous matching Vercel deployment and Mac build.

### If an ngrok warning appears

If you configured a [stable shortcut](#stable-glasses-shortcut), close that page. On the phone, go to **Meta AI → Menu → Device settings → Apps → Manage**. Compare the addresses with the one printed in **Display Relay**. Use the production shortcut ending in **vercel.app**. If Meta AI says it already exists, open that entry on the glasses. If it is missing, choose **Add a shortcut** and enter the exact production URL. Remove only the obsolete direct ngrok shortcut once you can distinguish it. Keep the ngrok process running on the Mac for the two encrypted routes.

The two shortcuts can share a title or icon. Check the URL before pairing. Continuing past the [free warning](https://ngrok.com/docs/pricing-limits/free-plan-limits) only suppresses it temporarily. If you use direct ngrok and the page stays blank, [check the shortcut](#if-the-glasses-show-a-white-screen).

### If the glasses show a white screen

Leave pairing locked. Reload from the glasses app menu. The home screen should show **Link Mac** and sample threads before any approval. Open the exact launcher address in a fresh private browser window. A first visit may return an ngrok warning with HTTP 200 even when the Mac’s file check passes. Accepting it on the Mac only sets a cookie in that browser.

If the lens stays blank, compare with a separate sample-only shortcut that opens directly over HTTPS. A visible loading message means the page arrived. Check for missing scripts and styles if the sample list never appears. A working sample list confirms rendering on that address only. Keep saved access off until the intended relay loads and a Demo link works on the glasses.

### Run the temporary encrypted Demo

Open [Start Display Demo.command](../Start%20Display%20Demo.command) with Node.js 24.12 or later, the signed-in Codex CLI and `cloudflared` installed. This starts a separate [Cloudflare Quick Tunnel](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/) for testing. Cloudflare terminates HTTPS and can see connection metadata. Use synthetic questions only. The launcher has no saved conversation mode.

1. Add the printed HTTPS address as **Display Demo** in Meta AI. It changes every launch. Leave your existing shortcut in place.
2. In the **Display Demo** window type **P** and press Return. Wait for verification. If the new hostname is still propagating, wait a minute and try **P** again.
3. On the glasses choose **Link Mac → Show code**. Within three minutes, enter the eight digits from your own display in **Display Demo** on the Mac and press Return. Input stays hidden. Never share the code in chat.
4. Select **Ask Codex**, choose the question about the marker in Welcome.md, review and send once. Look for **Aurora 42**.
5. Select **Demo → Disconnect** or type **R** and press Return on the Mac. A grant lasts up to 15 minutes. Control-C closes this test window’s tunnel. It also shuts down after one hour. Remove the temporary shortcut after testing.

### Remember this display for seven days

Use **TT** only when the Mac lists it. It requires a [stable shortcut](#stable-glasses-shortcut) with matching Vercel and ngrok configuration. Direct ngrok supports **P**, **B** and **T** for temporary sessions.

1. Select your saved shortcut on the glasses. Reload the shortcut if it still shows the old instructions.
2. In the hosted **Display Relay** Terminal, type **TT** and press Return. Check the project and reply permission. Only choose this on glasses you control. Anyone wearing them can reopen that project until you revoke access or the seven days end.
3. Select **Link Mac → Show code**. Enter the eight digits from your own lens in Display Relay and press Return. Look for **Remembered for 7 days** above the thread list. If protected key storage is unavailable, use the temporary session and pair again next time.
4. Choose **Disconnect**. When you return, choose the large **Open threads** button on the main screen. **Manage** is for changing the pairing. If the Mac is offline, reconnect it and retry **Open threads**. The Mac checks the deployed files, the selected directory and the device proof before granting a new session. Each session lasts up to ten minutes. Closing the view clears private text. Every reply still needs Review and Send.
5. To remove access, type **R** and press Return in Display Relay. Do this immediately if your glasses go missing. **Manage → Forget this Mac** removes the local browser key only. Opening a new mode replaces the old permission. Closing the relay stops connections while retaining the grant until its original deadline. Restarting does not extend it.

The [device key](../display/public/channel.js) is a non-exportable [Web Crypto key](https://www.w3.org/TR/webcrypto/#concepts) in IndexedDB. The browser must be able to store and reload it. Browser resets or eviction may require another code. No session token, message or draft is saved there. The [Mac record](../display/trust.mjs) contains a shared secret, the approved project identity, mode, site and approval time in an owner-only file outside the repository. Protect your Mac account and backups. A new random challenge, both peers’ fresh public keys and separate authentication proofs bind the new channel to the original pairing. The key identifies the browser profile. It cannot identify the wearer. A compromised web origin could still use the key from that browser.

### Choose access on the Mac

Type a command in the **Display Relay** Terminal and press Return. The launcher hides input, including pairing digits. Each new command below cancels any earlier grant. The public page starts locked and exposes only the client and sample content.

| Command | Access for one device | Duration |
| --- | --- | --- |
| **P** | Temporary Demo, independent of saved threads | 15 minutes |
| **B** | Browse recent Codex Display conversations | 10 minutes |
| **T** | Browse and send reviewed text replies in Codex Display | 10 minutes |
| **TT** (stable shortcut only) | Remember browsing and reviewed replies on this display | 7 days, up to 10 minutes per session |
| **B**, **T** or **TT** followed by a space and a full folder path | Same permission for one different Codex project | Same as the selected mode |
| **R** | Revoke and forget the display, including any pending approval | Until a new link |

For another project, type its exact absolute directory without shell quotes. Spaces are accepted. Private pairing first checks the published client. Wait until the launcher shows the selected directory and permission. Verify both before proceeding. On your own display select **Link Mac → Show code**. Check the mode. Type those eight digits without spaces into Display Relay on the Mac and press Return. Never enter a number supplied by someone else. Approval expires after three minutes or three incorrect attempts. If the wrong mode or folder appears, press **R** and Return.

### Read and reply

- **Browse.** The list shows up to 50 recent eligible conversations for the exact project, three per page. Select a title to open it. **Next / Prev** page through longer text. **Question / Answer** switches sides of a turn. **Older / Newer** moves through completed exchanges from the last ten turns. Titles can be abbreviated. Check the time and read the question to identify the right conversation. Messages are plain text excerpts of up to 1,600 characters per question and 4,000 per answer. Tool calls, attachments, commentary, archived threads and subagents are excluded.
- **Reply.** With **T**, return to the newest completed turn and select **Reply**. Activate the text field and enter up to 240 characters. Choose **Review** and check the destination, time and all pages of the reply. Line breaks become spaces. The final focus is **Edit**. **Send** is the only action that appends a turn and uses your signed-in Codex account. Back from review discards the approval and returns to editing. Cancel returns to the thread. The resumed session uses context only, with file actions, network tools and integrations disabled.
- **Read only.** When Codex still has a writer open on the Mac, the latest answer remains readable. Wait for the writer to release the conversation and refresh. A changed or busy conversation or a review older than three minutes requires reopening. Never remove a lock file. The native phone pairing cannot enable standalone replies.
- **Check delivery.** A repeated confirmation can only retrieve its existing receipt. **Check status** checks the same request. If delivery is uncertain, inspect the selected conversation on your Mac before any new reply. Disconnecting cannot undo a submitted turn. A session permits 90 history reads and 10 confirmations.
- **Finish.** Choose **Threads → Disconnect**. Hiding the page or two minutes without interaction clears the private view and attempts disconnection. The Mac independently enforces session expiry. **R** then Return revokes even if the browser loses contact. **Control-C** in Display Relay stops Mac access. The hosted app shell stays online. Leave Threads, Voice Replies and Tailscale running.

### Trust and privacy

The [outbound launcher](../display/tunnel.mjs) runs a separate ngrok agent without inspection or its local admin interface. The [gateway](../display/relay.mjs) binds a fresh loopback port. It checks the exact host and origin, limits inputs and serves a fixed launch snapshot with a restrictive content policy. The Mac verifies all public client files against that snapshot before private pairing. The entry script and stylesheet also have browser integrity checks.

The [encrypted channel](../display/public/channel.js) uses fresh P-256 ECDH keys, HKDF-SHA-256, separate AES-256-GCM keys for requests and replies, and message counters. Confirmation digits are derived on each side. [Saved sessions](../display/saved.mjs) use temporary handles. The browser cannot supply file paths, project IDs, raw Codex calls or thread IDs to choose the scope. Neither text nor credentials belong in browser history or persistent app storage. Replies are deliberately saved in the selected Mac conversation.

**Trust the endpoint only on a device you control.** In hosted mode Vercel serves the web client and terminates HTTPS. Both providers can see connection metadata. [ngrok terminates HTTPS](https://ngrok.com/docs/universal-gateway/tls-termination) and can see metadata. Application encryption protects message contents in transit when the intended code runs. The Mac’s public-file comparison cannot prove what a particular browser received. A malicious host could substitute the page and privileged extensions can read displayed content. The protocol has not had an independent audit. Use only projects appropriate for this trust model. Conversations can contain sensitive text. Keep higher-sensitivity work on the pinned native path. No microphone or camera permission is requested.

### Verify the relay

Run `node --test display/test.mjs display/*.test.mjs` offline. Reserve port 18787. Run `node display/verify-saved.mjs` for a local encrypted check with a disposable project and two real Codex turns. It creates a test thread, verifies one confirmed reply and archives that thread. For the full public round trip, stop only your own Display Relay and add `--hosted` for the stable site or `--https` for direct ngrok. Add `--remember` to the saved check to enroll a temporary test key, reconnect without a code, verify the saved turn and confirm that revocation prevents a new session. Use `node display/verify-relay.mjs` for the synthetic Demo check. Add `--codex` to that check for one real Demo turn. Restart Display Relay afterward.

## Repeat the loopback checks

From the repository root, run `node --test display/test.mjs` for offline tests. Run `node display/verify-mac.mjs` separately for **one real Codex request** using an isolated loopback listener on port 18787. It creates and revokes its own session. Leave that port free of other integration tests. In Chrome, use **QA Test** on Home after returning from a thread and again on **Review question**. Record the browser and CLI results separately.
