#!/usr/bin/env python3
"""Bump the vendored ksmbd-tools package to the latest upstream version.

- ksmbd-tools: follow the AUR package version and its release tarball.

Prints a human-readable summary and writes changed=true|false + summary to
$GITHUB_OUTPUT when running in GitHub Actions.
"""

import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KSMBD_PKGBUILD = os.path.join(ROOT, "packaging/ksmbd-tools/PKGBUILD")

KSMBD_TARBALL = "https://github.com/cifsd-team/ksmbd-tools/archive/refs/tags/{version}.tar.gz"
AUR_RPC = "https://aur.archlinux.org/rpc/v5/info?arg[]=ksmbd-tools"

TIMEOUT = 120
ATTEMPTS = 3


def fetch(url, attempts=ATTEMPTS):
    """Fetch a URL, retrying transient failures instead of hiding them."""
    last_error = None
    for attempt in range(1, attempts + 1):
        request = urllib.request.Request(
            url, headers={"User-Agent": "nanopi-r2c-update-check"}
        )
        try:
            with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
                return response.read()
        except Exception as error:  # network, HTTP status, timeout, ...
            last_error = error
            if attempt < attempts:
                delay = 5 * attempt
                print(
                    f"warning: {url} failed (attempt {attempt}/{attempts}): "
                    f"{error}; retrying in {delay}s",
                    file=sys.stderr,
                )
                time.sleep(delay)
    raise RuntimeError(f"could not fetch {url}: {last_error}")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def write(path, text):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def replace_line(text, key, value):
    new_text, count = re.subn(
        rf"^{re.escape(key)}=.*$", f"{key}={value}", text, count=1, flags=re.MULTILINE
    )
    if count != 1:
        raise RuntimeError(f"missing {key}= in PKGBUILD")
    return new_text


def replace_sums(text, digest):
    new_text, count = re.subn(
        r"^sha256sums=\(.*\)$", f"sha256sums=('{digest}')", text, count=1, flags=re.MULTILINE
    )
    if count != 1:
        raise RuntimeError("missing sha256sums= in PKGBUILD")
    return new_text


def version_gt(candidate, current):
    """True when candidate is strictly newer than current.

    Use pacman's vercmp when available (the CI runner is Ubuntu, where dpkg is
    available instead).  Never guess: an inconclusive comparison is an error,
    because a wrong answer silently freezes the vendored package.
    """
    try:
        result = subprocess.run(
            ["vercmp", candidate, current], capture_output=True, text=True, check=False
        )
    except FileNotFoundError:
        result = None
    if result is not None and result.returncode == 0:
        return result.stdout.strip() == "1"

    try:
        result = subprocess.run(
            ["dpkg", "--compare-versions", candidate, "gt", current], check=False
        )
    except FileNotFoundError:
        raise RuntimeError("neither vercmp nor dpkg is available for version comparison")
    if result.returncode not in (0, 1):
        raise RuntimeError(f"dpkg could not compare {candidate} and {current}")
    return result.returncode == 0


def check_ksmbd(changes):
    payload = json.loads(fetch(AUR_RPC))
    entries = [item for item in payload.get("results", []) if item.get("Name") == "ksmbd-tools"]
    if not entries:
        raise RuntimeError("ksmbd-tools not found in the AUR RPC response")

    # Version looks like "3.5.7-1"; pkgver is the part before the last dash.
    latest = entries[0]["Version"].rsplit("-", 1)[0]

    text = read(KSMBD_PKGBUILD)
    match = re.search(r"^pkgver=(\S+)$", text, re.MULTILINE)
    if not match:
        raise RuntimeError("missing pkgver= in ksmbd-tools PKGBUILD")
    current = match.group(1)

    if latest == current:
        print(f"ksmbd-tools: up to date ({current})")
        return
    if not version_gt(latest, current):
        print(f"ksmbd-tools: AUR has {latest}, vendored {current} is newer; keeping it")
        return

    digest = sha256(fetch(KSMBD_TARBALL.format(version=latest)))
    text = replace_line(text, "pkgver", latest)
    text = replace_sums(text, digest)
    write(KSMBD_PKGBUILD, text)
    changes.append(f"ksmbd-tools {current} -> {latest}")


def main():
    changes = []
    failures = []

    for check in (check_ksmbd,):
        try:
            check(changes)
        except Exception as error:
            failures.append(f"{check.__name__}: {error}")
            print(f"error: {check.__name__} failed: {error}", file=sys.stderr)

    changed = "true" if changes else "false"
    summary = "; ".join(changes) if changes else "packages up to date"

    print(f"changed={changed}: {summary}")

    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"changed={changed}\n")
            handle.write(f"summary={summary}\n")

    # A persistent AUR/release outage must be visible: the nightly workflow
    # used to stay green forever while the vendored package silently went
    # stale. Set ALLOW_UPDATE_CHECK_FAILURE=1 only for genuinely best-effort
    # local runs.
    if failures and os.environ.get("ALLOW_UPDATE_CHECK_FAILURE") != "1":
        for failure in failures:
            print(f"::error::update check failed: {failure}", file=sys.stderr)
        print("::error::refusing to report success after a failed update check", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
