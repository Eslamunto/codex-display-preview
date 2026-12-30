# Contributing to Codex Display

A useful contribution can be as small as a sample that fails on your screen. Start with [the browser walkthrough](README.md#try-it-without-glasses). Leave the Mac unlinked and use the built-in examples. You can work on the web client without glasses or Xcode.

## Pick a first task

Each [starter task](docs/first-issues.md) includes a way to reproduce the behavior and a checklist for your pull request. Check open issues for someone already working on your pick.

| If you like… | Try this | You need |
| --- | --- | --- |
| Text rendering | [Keep accents and emoji together across page breaks](docs/first-issues.md#keep-accents-and-emoji-together-across-page-breaks) | Node.js |
| Keyboard navigation | [Test focus after going Back from a sample](docs/first-issues.md#test-keyboard-focus-after-going-back-from-a-sample) | Node.js and a browser |
| Writing guides | [Explain how to review a question before linking a Mac](docs/first-issues.md#document-how-to-review-a-question-without-linking-a-mac) | Node.js and a browser |
| Server tests | [Check the 30-question limit with a simulated agent](docs/first-issues.md#test-the-30-question-limit-with-a-simulated-agent) | Node.js |
| Accessibility | [Try the iPhone header at larger text sizes](docs/first-issues.md#check-the-iphone-header-at-larger-text-sizes) | Xcode and an iPhone simulator |

For a larger change, open a proposal explaining the user action, the problem and how you would test it. Keep feedback specific and respectful. Use [private reporting](SECURITY.md) for security concerns.

## Run relevant checks

Run these from the repository root with Node.js 24.12 or newer. The web tests and synthetic broker tests need no package install. The bridge check installs the locked development tooling.

```sh
node --test display/test.mjs display/*.test.mjs
node --test live/broker.test.mjs live/local.test.mjs live/usb.test.mjs
(cd server && npm ci --ignore-scripts --no-fund --no-audit && npm run check)
```

For iOS, read the [third-party terms](THIRD_PARTY_NOTICES.md) first. Install Xcode, an iPhone simulator, XcodeGen and Python 3. Edit `ios/project.yml` for target changes and run `scripts/bootstrap.sh` to regenerate the Xcode project. Run [the native checks](docs/iphone.md#development) with `scripts/verify.sh`. The suite downloads dependencies and uses local peers. No paid Live call is required. See the [optional Worker checks](live/worker/README.md#verify-locally) for that component.

The opt-in Codex, hosted relay and physical phone checks can touch an account, expose a temporary endpoint or replace a running app. They are unnecessary for a first change. Never use someone else's conversation or pairing for a test.

## Before pushing

Your branch and its entire history become visible when pushed to a public repository. Use a public handle and the GitHub noreply address from your email settings. Check both Git identities locally, including any global defaults. Keep personal settings in ignored files and use synthetic examples. Avoid putting private issue references in branch names, commits or pull requests.

Run these checks in a Git clone with Python 3. Use the remote that tracks the project’s main branch, typically `upstream` on a fork or `origin` on a direct clone.

```sh
git fetch origin main
git diff --cached
python3 -B scripts/check_privacy.py --staged
# After committing, review everything that would be shared.
git diff origin/main...HEAD
python3 -B scripts/check_privacy.py --range origin/main..HEAD
```

The [checker](scripts/check_privacy.py) looks for common credentials, email addresses, personal paths, signing data, private files and unreviewed media. It checks every commit in the range, even if a later commit removed a file. Review the changes yourself as well. If the check flags an object, locate its ID locally with `git ls-files --stage` or `git rev-list --objects HEAD`. Keep the output private. Remove sensitive content from all affected unpublished commits. If anything was already exposed, follow [SECURITY.md](SECURITY.md).

For a new screenshot or clip, review every frame and its metadata and confirm the right to publish it. Include the reviewed file and its Git blob ID in the checker’s media list in the same commit. Run `python3 -B scripts/test_check_privacy.py` when changing these rules.

## Open a pull request

1. Fork the repository and make a focused branch from current `main`. Target `main` in your pull request. Include a failing example or a short reproduction for a bug.
2. Preserve explicit confirmation for sharing, sending and saving. Keep browse-only access read-only. A network failure must never trigger a second send.
3. Describe what you tried and what remains untested. Distinguish browser, iOS Simulator, mock glasses, physical devices, local WebRTC and paid service results.
4. Check your diff for secrets and private data. Use only synthetic examples. Keep generated builds, SDKs and personal signing settings out of Git.

Update your branch if the base changes. The privacy check and both Node.js jobs must pass, and review threads must be resolved before merge. CI runs after the push, so check locally first.

Submit only work you have the right to contribute under the [project license](LICENSE). Identify dependencies and their terms in your pull request.
