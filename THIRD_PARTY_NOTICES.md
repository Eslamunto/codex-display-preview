# Third-party notices

The MIT license in this repository covers the project's original work. It does not grant rights to third-party software, services, product names or logos. This source package contains no SDK binaries or prebuilt application.

| Component | How the project uses it | Upstream terms and notices |
| --- | --- | --- |
| Meta Wearables Device Access Toolkit for iOS 1.2.0 | [Bootstrap](scripts/bootstrap.sh) fetches the pinned SDK into an ignored directory. MockDevice and the synthetic clip are simulator-only. | Read the [SDK license](https://github.com/meta/meta-wearables-dat-ios/blob/1.2.0/LICENSE), [Meta Wearables Developer Terms](https://wearables.developer.meta.com/terms), [Acceptable Use Policy](https://wearables.developer.meta.com/acceptable-use-policy) and [notices](https://github.com/meta/meta-wearables-dat-ios/blob/1.2.0/NOTICE) before use. |
| Meta MockDevice MCP | [Optional setup](scripts/setup-mockdevice.py) downloads and verifies specific files outside the tracked tree. | See the [license at the pinned revision](https://github.com/meta/meta-wearables-dat-ios/blob/0b53e63aa8f2d45127d1887e8a425dd5236e3bf5/LICENSE). |
| WebRTC M159 | Bootstrap checks the downloaded [framework](https://github.com/stasel/WebRTC/releases/tag/159.0.0) against a pinned digest. | Keep the [WebRTC license and disclaimer](ios/Display/Live/WebRTC-License.txt). Review the upstream distribution and its additional notices before shipping a binary. |
| Node development tooling | TypeScript, type definitions, Wrangler and Miniflare are installed separately. | The [bridge lockfile](server/package-lock.json) and [optional Worker lockfile](live/worker/package-lock.json) record the resolved packages. Review each installed package's license if bundling it. |

The Codex CLI, Xcode, Chrome extension, Tailscale and optional hosting or tunnel services are obtained separately. You supply your own accounts and decide which services to use. The samples in the browser need only Node and a browser.

The [web symbol](display/public/lens.svg), [native icon source](scripts/icon.swift) and [preview asset generator](scripts/preview-assets.swift) are included. The generator draws the web icon and an eight-second silent simulator card from the Sunday list in the [test cards](docs/test-cards.html). It takes no input footage. To reproduce both in a new folder on macOS with Swift and FFmpeg built with libx265, run `swift scripts/preview-assets.swift .build/generated-assets`. These tools are only needed to regenerate the assets. Their executables are not included.

The [walkthrough](docs/demo.md) and its cover show this project’s browser client with built-in examples. The [phone screenshots](docs/iphone.md) use the iOS Simulator and mock content. No personal conversations, camera footage or audio are included.

Product names identify compatible tools and devices. No vendor endorsement is implied.
