#!/usr/bin/env python3
"""Check Git objects for common disclosure risks. Always review the diff too."""

import argparse
import io
import re
import subprocess
import sys

# Only these exact media blobs have been reviewed. Check new media and metadata
# manually before adding its path and Git object ID here.
MEDIA = {
    "display/public/icon.png": "5dd579f120c4c36aba9ac87f7124c755f1cf357a",
    "docs/demo.mp4": "c4df2ec8621470ecb6203a567126a5f39e46cec0",
    "docs/display-preview.png": "332f07260169a70172778d04c6ce596dd0d04c9a",
    "docs/phone.png": "00c4fe5d438de393dd1acac737fb90641311ea2a",
    "docs/preview.png": "cc687d3edfa3534e5f0014a8447797f5a084735b",
    "ios/Display/Assets.xcassets/AppIcon.appiconset/Icon.png": "f1e5f82e298115fb2db63171854b703a71bb625a",
    "ios/Display/Glasses/SimulatedGlasses.mp4": "144fc0a59edcb1d7e81974d20a7bbf83fa57c863",
}
PRIVATE = re.compile(
    r"(?:^|/)(?:\.(?:private|codex|vercel|aws|ssh|wrangler)|xcuserdata|.*\.xcresult)(?:/|$)"
    r"|(?:^|/)(?:\.env(?:\..*)?|\.envrc|\.dev\.vars.*|\.npmrc|Local\.xcconfig|credentials.*|"
    r"secrets?\..*|\.DS_Store|id_(?:rsa|ed25519))$"
    r"|\.(?:log|ips|crash|har|pem|p8|p12|pfx|cer|key|mobileprovision|provisionprofile|local)$"
    r"|^docs/(?:checkpoint|acceptance|linkedin|release)\.md$", re.I)
MEDIA_SUFFIX = re.compile(r"\.(?:heic|jpe?g|png|webp|gif|tiff?|mp[34]|m4[av]|mov|wav|webm|pdf|zip)$", re.I)
RULES = {
    "personal path": r"/(?:Users|home)/[^/\s]|[A-Z]:[\\/]+Users[\\/]+",
    "email": r"(?<![\w.+-])(?!noreply@github\.com(?![\w-]|\.[\w-]))[\w.+-]+@(?!(?:example\.(?:org|com|net)|(?:users\.)?noreply\.github\.com|codex-display\.invalid)(?![\w-]|\.[\w-]))[\w.-]+\.[a-z]{2,}",
    "internal reference": r"\blinear\.app/|\b(?-i:[A-Z]{2})-\d+\b|\.ts\.net\b",
    "hosted address": (r"(?<![\w.-])(?!(?:display-test|your-project)\.vercel\.app\b"
                       r"|(?:display-test|your-tunnel)\.ngrok-free\.dev\b)"
                       r"(?:[a-z0-9-]+\.)+(?:vercel\.app|ngrok-free\.dev|workers\.dev)\b"),
    "credential": (r"-----BEGIN [^-\n]*PRIVATE KEY-----|\b(?:sk-|gh[pousr]_|github_pat_|lin_api_|npm_|tskey-|AKIA|xox[baprs]-)[\w-]{16,}"
                   r"|\bBearer [\w./+=-]{20,}|\beyJ[\w-]+\.[\w-]+\.[\w-]+"
                   r"""|\b(?:\w+_)?(?:token|password|secret|api[_-]?key|auth)["']?\s*[:=]\s*["']?[\w+/=-]{20,}(?![\w./+-])"""),
    "signing team": r"""\bDEVELOPMENT_TEAM["']?\s*[:=]\s*["']?[A-Z0-9]{10}\b""",
}
CHECKS = [(reason, re.compile(pattern, re.I)) for reason, pattern in RULES.items()]


class Finding(Exception):
    pass


def git(*args, data=None):
    return subprocess.run(["git", "--no-replace-objects", *args], input=data,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True).stdout


def inspect(raw, label):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Finding(f"{label}: unreviewed binary") from None
    if "\0" in text:
        raise Finding(f"{label}: unreviewed binary")
    for reason, check in CHECKS:
        match = check.search(text)
        if match:
            line = text.count("\n", 0, match.start()) + 1
            raise Finding(f"{label}, line {line}: possible {reason}")
    return text


def commit(ref):
    return git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").strip().decode()


def scan(ref, commits, staged):
    if staged:
        trees = [git("write-tree").strip().decode()]
        for identity in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
            inspect(git("var", identity), "local Git identity")
    elif commits is not None:
        refs = commits.split("..")
        if len(refs) != 2 or not all(refs):
            raise ValueError
        base, head = map(commit, refs)
        git("merge-base", base, head)
        trees = git("rev-list", base + ".." + head).decode().splitlines() or [head]
    else:
        trees = [commit(ref or "HEAD")]

    pending = {}
    for tree in trees:
        if not staged:
            inspect(git("cat-file", "commit", tree), f"commit {tree[:12]}")
        for item in git("ls-tree", "--full-tree", "-rz", tree).split(b"\0")[:-1]:
            meta, raw_path = item.split(b"\t", 1)
            mode, kind, oid = meta.decode().split()
            label = f"object {oid[:12]}"
            path = inspect(raw_path, label)
            if mode not in ("100644", "100755") or kind != "blob" or PRIVATE.search(path):
                raise Finding(f"{label}: restricted file or mode")
            if MEDIA.get(path) == oid:
                continue
            if MEDIA_SUFFIX.search(path):
                raise Finding(f"{label}: unreviewed media")
            pending[oid] = label

    # Read each unique text blob once across the entire range, including files
    # deleted before the last commit. No working-tree filters or checkouts.
    batch = io.BytesIO(git("cat-file", "--batch", data="".join(k + "\n" for k in pending).encode()))
    for oid, label in pending.items():
        found, kind, size = batch.readline().decode().split()
        raw = batch.read(int(size))
        if found != oid or kind != "blob" or len(raw) != int(size) or batch.read(1) != b"\n":
            raise ValueError
        inspect(raw, label)
    print(f"Privacy check passed for {len(trees)} snapshot(s).")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--staged", action="store_true", help="check the index and Git identities")
    group.add_argument("--range", metavar="BASE..HEAD", help="check every new commit")
    group.add_argument("revision", nargs="?", help="single commit (default HEAD)")
    args = parser.parse_args()
    try:
        scan(args.revision, args.range, args.staged)
    except Finding as finding:
        sys.exit(f"Privacy check failed: {finding}. Inspect locally before sharing.")
    except (ValueError, OSError, subprocess.CalledProcessError):
        sys.exit("Privacy check could not read the requested Git objects or identity. Check the history and index.")
