# First contributions to Codex Display

Pick one task for a pull request. All five use synthetic data and work without glasses, a Codex account or a paid call. Run commands from the repository root. The first four use Node.js 24.12 or newer. The last one uses Xcode and an iPhone simulator.

## Keep accents and emoji together across page breaks

The reader can put a combining accent on a page by itself. Reproduce both a split accent and a split family emoji in Node.js.

```sh
node --input-type=module <<'JS'
import {paginate} from './display/public/model.js'
console.log(paginate('a'.repeat(107) + 'e\u0301'))
console.log(paginate('b'.repeat(106) + '👨‍👩‍👧‍👦'))
JS
```

Change `paginate` in `display/public/model.js` to break between complete characters as a reader perceives them (grapheme clusters). Add both examples to `display/test.mjs`.

- [ ] Each accent stays with its letter and the whole family appears on one page.
- [ ] Joining the pages with no separator restores each input exactly. No page is empty.
- [ ] Existing checks for wide characters and long identifiers still pass with `node --test display/test.mjs`.

## Test keyboard focus after going Back from a sample

Run `node display/launch.mjs --no-open` and open the printed address. Press **↓** twice, then **Enter** to open **Demo project**. Press **Enter** for **Next**, then **Esc** to go back. Pressing **Enter** again should reopen **Demo project**. A regression here could put someone on **Ask Codex** instead.

Add a regression test in `display/navigation.test.mjs`. See the fake browser controls in `display/reconnect.test.mjs` and the history handling in `display/public/app.js`.

- [ ] Exercise navigation to page two and a Back event. Assert that the second sample regains focus.
- [ ] The test fails if the app always focuses **Ask Codex** on return.
- [ ] Run `node --test display/navigation.test.mjs` without pairing, network requests or new dependencies.

## Document how to review a question without linking a Mac

The first-run instructions jump from reading samples to pairing. Add a short optional exercise in `docs/standalone.md` under **Try it on the Mac** so a reader can explore the review screen first.

Run `node display/launch.mjs --no-open` and open the printed address in a fresh tab. Choose **Ask Codex**, then **What is the marker in Welcome.md?**. Inspect **Review question** and choose **Edit**. Leave the Mac unlinked throughout.

- [ ] Show how to get back to the editable question with its text intact.
- [ ] Explain why the review offers **Link Mac** and when **Send** becomes available. Make clear that reviewing the sample starts no Codex turn.
- [ ] Follow your instructions from a fresh tab and report the browser and result in the pull request. Stop the launcher with **Ctrl+C**.

## Test the 30-question limit with a simulated agent

The local Demo allows 30 distinct requests in a session. Cover the last accepted question and the first refused one in `display/test.mjs`. Use the existing `fixture(t)` and its fake agent. The limit lives in `ask` in `display/server.mjs`.

Start with `node --test display/test.mjs`. In the new test, pair once, submit a synthetic question with a fresh `crypto.randomUUID()` each time and resolve each fake turn before starting the next one.

- [ ] All 30 distinct requests complete. Repeating the final ID with the same text returns its receipt.
- [ ] The next distinct request gets HTTP 429. The fake agent has still run exactly 30 times.
- [ ] The same test command passes without calling a real model, changing the limit or introducing timed sleeps.

## Check the iPhone header at larger text sizes

The title, pairing status and two controls share one row in `ios/Display/UI/HomeView.swift`. Check how the row behaves when someone increases the system text size.

Follow the simulator prerequisites in `docs/iphone.md`, run `scripts/bootstrap.sh` and open `ios/CodexDisplay.xcodeproj`. Run the **CodexDisplay** scheme on a small iPhone simulator. Leave the app unpaired and the camera off. Compare the default text size with an accessibility size under **Settings → Accessibility → Display & Text Size → Larger Text** in the simulator.

- [ ] Check the title, **Pair Mac**, **Mac threads** and **Settings** for clipping or overlap. Confirm both icon buttons open the intended sheets.
- [ ] Record the simulator model, text sizes and observed results in a repeatable check in `docs/iphone.md`. Report any clipping with synthetic content only.
- [ ] Restore the simulator text size. Keep layout changes for a separate pull request so others can reproduce the baseline.

---

See [how to submit a pull request](../CONTRIBUTING.md#open-a-pull-request). For privacy or security concerns use [private reporting](../SECURITY.md).
