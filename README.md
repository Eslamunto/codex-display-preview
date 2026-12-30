# Codex Display

[![Codex Display v0.1.0 Developer Preview. The browser shows two sample threads with Pack for Sunday selected.](docs/display-preview.png)](docs/demo.mp4)

**[Watch the browser demo](docs/demo.mp4)** · [Transcript](docs/demo.md) · [Release notes](CHANGELOG.md) · [Roadmap](ROADMAP.md) · [Five starter issues](docs/first-issues.md)

Pick up a Codex conversation from your Mac and read the last answer in the lens of **Meta Ray-Ban Display**. Browse with the Neural Band, check the question that led to an answer, or try the same reading pattern in a browser.

**v0.1.0 Developer Preview** is an independent, experimental source release. It has no affiliation with OpenAI, Meta or Ray-Ban.

## Try it without glasses

Download and extract the source ZIP or clone the repository. Open a terminal in the folder containing this README. With **Node.js 24.12 or newer**, run

```sh
node display/launch.mjs --no-open
```

1. Open [the local preview](http://127.0.0.1:18790/). Leave the terminal open.
2. Press **↓** then **Enter** to open **Pack for Sunday**. Press **Enter** for **Next** and again for **Done**. You return to the same thread.
3. Press **↓** then **Enter** to open **Demo project**. Look for **Aurora 42**. Press **Esc** to go back.
4. Stop the launcher with **Ctrl+C** in the terminal.

Both samples use built-in text. You need no package install, extension, account, API key, camera or microphone. Leave **Link Mac** alone for this walkthrough. On macOS, **Start Standalone.command** also opens the local preview. **Start Display Demo.command** and **Start Display Relay.command** open public tunnels for glasses.

## Make a first contribution

Development happens here. Open **Issues** and filter by **good first issue** to find available work. Start a branch from `main` and follow the [contribution guide](CONTRIBUTING.md). For a specific version, choose a source archive under **Releases**.

Try breaking a page with an emoji, test where focus goes after Back, or show how the phone header behaves at larger text sizes. [Pick one of five starter issues](CONTRIBUTING.md#pick-a-first-task). Each includes a way to reproduce the behavior and a definition of done. Four need only Node.js and a browser.

## What works today

| Path | What you can try | Evidence and limits |
| --- | --- | --- |
| [Standalone web app](docs/standalone.md) | Read saved conversations from one approved Mac project through a hosted shortcut. Choose browse-only access or allow reviewed text replies separately. | A wearer reopened conversations on the glasses without entering a second code. A disposable thread passed a confirmed reply test in software. Text entry and sending on the glasses still need testing. |
| [iPhone companion](docs/iphone.md) | Select one camera frame, read text on the phone, ask Codex about it or review a proposed Markdown file before saving. | A wearer confirmed a glasses camera capture and an answer on the lens and speakers. The simulator uses a synthetic packing list. |
| [Neural Band](docs/glasses.md#browse-with-the-neural-band) | Navigate saved answers and go back using the iPhone app. | A wearer verified navigation and selection. Voice replies to a saved thread still need end-to-end confirmation on hardware. |
| [Optional Live](docs/live.md) | Start a foreground voice call and explicitly share video. | Voice and interruption have been tried on hardware. Video with the paid provider remains unverified. Live uses separately billed API access. |

Hardware observations come from earlier development builds. The video shows the browser using synthetic data. Lens legibility and battery life need separate checks on the glasses.

<p>
  <img src="docs/phone.png" width="225" alt="Codex Display on the iOS Simulator before pairing, with the camera off">
  <img src="docs/preview.png" width="225" alt="A simulated glasses frame showing the Sunday packing list, ready for local text recognition">
</p>

*The iPhone companion in iOS Simulator, before pairing and after selecting a frame from mock glasses.*

## Connect only what you need

- **One project question.** [Link the local Demo](docs/standalone.md#try-it-on-the-mac) to a signed-in Codex CLI. Ask for the marker in `Welcome.md`. Only Send starts the turn.
- **Saved conversations.** Start with [browse-only access](docs/standalone.md#choose-access-on-the-mac). This requires your own HTTPS setup and an awake Mac. Review the [hosting trust model](docs/standalone.md#trust-and-privacy) first. Never expose the loopback preview through a tunnel.
- **Native app.** Follow the [Mac simulator walkthrough](docs/iphone.md#try-it-now-on-the-mac) or [configure your own iPhone signing identity](docs/glasses.md#install-from-the-mac). The phone uses a separate [Mac bridge](server/README.md) over Tailscale.

A confirmed reply changes saved history. If delivery is uncertain, inspect the original thread on the Mac before trying anything else. Keep private content out of screenshots and issues. See [security and reporting](SECURITY.md).

## Development

Run the standalone tests without hardware, accounts or an install.

```sh
node --test display/test.mjs display/*.test.mjs
```

The [web client](display/public/) renders the cards. The [Mac bridge](server/src/) handles project access, Codex requests and approvals. The [iPhone app](ios/Display/) handles capture, offline text recognition and the native glasses session. The [Live broker](live/) is optional.

[Run the checks for your change](CONTRIBUTING.md#run-relevant-checks) before sending a pull request. For native changes, use the [full verification guide](docs/iphone.md#development).

## License

Original project code is available under the [MIT License](LICENSE). Review the [third-party notices](THIRD_PARTY_NOTICES.md) before building the native app or distributing any binaries.
