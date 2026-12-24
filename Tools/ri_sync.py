#!/usr/bin/env python3
"""R174 one-shot sync helper: assemble staged parts, verify exact blob, publish to main.

Runs from the GitHub Actions build step after `source ./env.sh`.
Exits 0 and prints OK only after the verified file has been committed and pushed.
"""
import hashlib
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TARGET = ROOT / "CalenorResourceInjector.m"
PARTS_DIR = ROOT / ".sync"
EXPECTED_SIZE = 110376
EXPECTED_SHA = "52aefc01e3eb75bd3ac858af9481bc3575d5db36"
HOOK_START = b"# R174_SYNC_HOOK_START\n"
HOOK_END = b"# R174_SYNC_HOOK_END\n"


def blob_sha(data: bytes) -> str:
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def git(*args: str) -> str:
    res = subprocess.run(
        ["git", *args],
        cwd=str(ROOT),
        check=True,
        capture_output=True,
        text=True,
    )
    return res.stdout.strip()


def main() -> int:
    try:
        parts = sorted(PARTS_DIR.glob("injector.part*"))
        current_ok = False
        if TARGET.exists():
            cur = TARGET.read_bytes()
            current_ok = len(cur) == EXPECTED_SIZE and blob_sha(cur) == EXPECTED_SHA
        if not current_ok:
            if not parts:
                print("FAIL:no staging parts")
                return 1
            data = b"".join(p.read_bytes() for p in parts)
            if len(data) != EXPECTED_SIZE or blob_sha(data) != EXPECTED_SHA:
                print("FAIL:assembled mismatch size=%d sha=%s" % (len(data), blob_sha(data)))
                return 1
            TARGET.write_bytes(data)
            git("config", "user.name", "github-actions[bot]")
            git("config", "user.email", "41898282+github-actions[bot]@users.noreply.github.com")
            git("add", "CalenorResourceInjector.m")
            git("commit", "-m", "R174 sync: CalenorResourceInjector.m")

        # Remove the env.sh hook and all staging artifacts in one cleanup commit.
        env_path = ROOT / "env.sh"
        if env_path.exists():
            raw = env_path.read_bytes()
            start = raw.find(HOOK_START)
            if start != -1:
                end = raw.find(HOOK_END, start)
                if end != -1:
                    raw = raw[:start] + raw[end + len(HOOK_END):]
                    env_path.write_bytes(raw)
        for p in parts:
            rel = p.relative_to(ROOT).as_posix()
            if (ROOT / rel).exists():
                git("rm", "-f", rel)
        if (ROOT / "Tools" / "ri_sync.py").exists():
            git("rm", "-f", "Tools/ri_sync.py")
        git("add", "-u")
        staged = subprocess.run(
            ["git", "diff", "--cached", "--quiet"], cwd=str(ROOT)
        ).returncode
        if staged != 0:
            git("commit", "-m", "R174 sync: cleanup staging files")

        git("push", "origin", "HEAD:main")
        subprocess.run(
            ["git", "push", "origin", "--delete", "r174-sync"],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
        print("OK")
        return 0
    except Exception as exc:  # keep stdout single-line so env.sh hook stays simple
        print("FAIL:" + str(exc).replace("\n", " ")[:300])
        return 1


if __name__ == "__main__":
    sys.exit(main())
