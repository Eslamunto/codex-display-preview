# Release notes

## v0.1.0 Developer Preview

Codex Display is an independent experiment for reading Codex conversations from a Mac on Meta Ray-Ban Display. This preview ships as source. Start with the [browser samples](README.md#try-it-without-glasses) to see how an answer fits on a small screen.

### Included

- A keyboard-accessible browser walkthrough with two sample conversations. It runs locally with Node.js 24.12 or newer and needs no account or glasses.
- A Mac connection for read-only questions in a temporary Demo project. A separate hosted shortcut can browse saved threads or enable reviewed replies for one selected project.
- An iPhone companion with an offline text reader, a mock glasses camera in the simulator, a review step for file saves and optional Live voice.
- A [31-second walkthrough](docs/demo.mp4), [five starter tasks](docs/first-issues.md), [roadmap](ROADMAP.md) and automated checks for the browser, broker and bridge.

### What to expect

| Area | Preview limits |
| --- | --- |
| Browser | The samples are built in. Real questions require linking a signed-in Mac. Some accented letters and multi-character emoji can split at page boundaries. |
| Glasses | A wearer confirmed the Demo marker and reopening saved conversations on earlier builds. Reviewed text sending and voice reply delivery still need end-to-end confirmation on the glasses. |
| Hosting | Use your own HTTPS configuration. The shortcut and Mac relay must match. Seven-day access is only available when the Mac lists **TT**. Anyone wearing a remembered display can access the approved project. |
| iPhone | Build from source with Xcode and your own signing settings. There is no prebuilt app. Physical usability, battery life and connectivity under interruptions need more testing. |
| Live | Paid API access is separate. Video with the paid provider remains unverified. A local test once received buffered video frames after detaching the source. Repeated runs passed, and the cause remains open. |

### Before connecting real data

Start with a disposable project. A confirmed reply changes saved history. If you lose the connection after sending, check the original Mac conversation before trying again. See [security and privacy](SECURITY.md) and the [third-party notices](THIRD_PARTY_NOTICES.md). Original project code is available under the [MIT license](LICENSE).
