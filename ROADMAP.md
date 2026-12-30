# Codex Display roadmap

The first question for this project is simple. Can you glance at a conversation, find the detail you needed and return to what you were doing? The [Developer Preview](CHANGELOG.md) gives us a way to test that interaction in a browser before asking anyone to set up glasses.

## Available to try

- **In a browser** · Open two built-in threads, read a paged answer and review a question with the Mac unlinked. [Start with the samples](README.md#try-it-without-glasses).
- **With a Mac** · Use a temporary Demo project for a read-only question. A separate HTTPS shortcut can browse saved threads from one approved folder. Reply access is optional.
- **With an iPhone** · Try a synthetic camera frame in the simulator. The companion also supports local text recognition, a reviewed file proposal and optional Live voice.

## Next up

| Goal | What would show progress | Start here |
| --- | --- | --- |
| Make every page readable | Accented letters and family emoji stay intact. Back returns to the thread you chose. | [Page boundaries](docs/first-issues.md#keep-accents-and-emoji-together-across-page-breaks) and [keyboard focus](docs/first-issues.md#test-keyboard-focus-after-going-back-from-a-sample) |
| Make review easy to try | A first-time user can inspect and edit the sample question without pairing or sending it. | [First-run guide](docs/first-issues.md#document-how-to-review-a-question-without-linking-a-mac) |
| Show exactly what a session allows | A synthetic test checks the last accepted request, receipt lookup and the first refusal. | [Session limits](docs/first-issues.md#test-the-30-question-limit-with-a-simulated-agent) |
| Support larger text | Record what fits on a small iPhone simulator and which controls need more room. | [Dynamic Type](docs/first-issues.md#check-the-iphone-header-at-larger-text-sizes) |

## On the glasses

These checks need a wearer. Use a disposable project and synthetic text. Keep private conversations, codes and raw logs out of reports.

- **Readability.** Compare a one-line answer with a longer reply. Note when the title, question or page number stops being useful.
- **Text and voice replies.** Check them separately. Cancel a draft, then review and send a new one once. Confirm a single new turn in the intended Mac thread. If delivery is uncertain, inspect the original thread before taking another action.
- **Loss of access.** Check what remains visible when the app is hidden, the Mac falls asleep or remembered access expires.

## Later experiments

Explore reply length, battery use and recovery on unreliable connections once the basic interactions are repeatable. Keep video sharing opt-in and evaluate paid Live separately. These are proposed experiments with no scheduled release date.

Have a different priority? [Propose one interaction](CONTRIBUTING.md#pick-a-first-task) and describe how another person could test it. A failing example is a useful contribution on its own.
