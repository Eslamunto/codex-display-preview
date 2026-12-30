# Security and privacy

This is experimental software. Test with synthetic material and a disposable project. Use the latest source on the default branch. There is no supported production release yet.

## Report a concern privately

On GitHub, open **Security → Report a vulnerability** if available. Include the affected revision, component, expected behavior and a minimal reproduction with made-up data. If private reporting is unavailable, ask a maintainer for a private contact channel without describing the flaw publicly. Keep the details private until a fix can be reviewed.

Never attach tokens, keys, QR images, pairing digits, raw logs, project paths, saved conversation text, device identifiers, app containers, signing files, personal media or Xcode result bundles. If a credential was shared, revoke it at the source and remove any exposed access immediately.

## Trust boundaries

- The browser walkthrough uses loopback and built-in samples. Local programs and browser extensions can see browser activity. Never forward the preview or native listeners to the internet.
- Real Demo requests send the question and relevant project content to Codex. A [hosted glasses shortcut](docs/standalone.md#trust-and-privacy) depends on the HTTPS host serving the intended JavaScript. Choose a host you trust. A remembered display is usable by anyone wearing it. Revoke it with **R** on the Mac if it is lost.
- Limit [native bridge](server/README.md) access to your phone on your private network. Verify the fingerprint. Use separate, least-privileged access for reading and replying. After an uncertain send or save, check the Mac before acting again.
- Share only material you have permission to process. The iPhone sends a selected image only on a reviewed request or when you explicitly share video in a Live call. Keep provider secrets on the Mac. Use [USB setup](docs/live.md#pair-the-mac-and-check-live) for Live.
- The app's sanitized reports do not cover SDK caches or diagnostics. Review [glasses setup](docs/glasses.md) and any exported material before sharing.
