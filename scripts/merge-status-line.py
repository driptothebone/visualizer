#!/usr/bin/env python3
"""Non-destructively add visualizer's statusLine hook with an atomic replace."""

import json
import os
import stat
import sys
import tempfile


def main() -> int:
    settings_path, hook_cmd = sys.argv[1], sys.argv[2]
    data = {}
    existing_mode = 0o600
    if os.path.exists(settings_path):
        try:
            existing_mode = stat.S_IMODE(os.stat(settings_path).st_mode)
            with open(settings_path, encoding="utf-8") as settings_file:
                data = json.load(settings_file)
            if not isinstance(data, dict):
                raise ValueError("top-level value is not an object")
        except Exception as error:
            print(f"  ! Could not parse {settings_path} ({error}); leaving it untouched.")
            print(
                f'  ! Add this manually:  "statusLine": '
                f'{{"type":"command","command":"{hook_cmd}"}}'
            )
            return 0

    if "statusLine" in data:
        existing = data["statusLine"]
        if isinstance(existing, dict) and existing.get("command") == "bash ~/.claude/visualizer/capture-rates.sh":
            existing["command"] = hook_cmd
        elif isinstance(existing, dict) and "capture-rates.sh" in str(existing.get("command", "")):
            print("  statusLine already points at capture-rates.sh; nothing to do.")
            return 0
        else:
            print("  ! You already have a custom statusLine; NOT overwriting it.")
            print("  ! Rate-limit bars need capture-rates.sh to run on each status update.")
            print(f"  ! Either switch your statusLine command to:  {hook_cmd}")
            print("  ! or have your existing statusLine script forward the same stdin")
            print("  ! through capture-rates.sh before rendering its own output.")
            return 0

    data["statusLine"] = {"type": "command", "command": hook_cmd}
    directory = os.path.dirname(settings_path)
    os.makedirs(directory, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".settings-", suffix=".tmp", dir=directory)
    try:
        os.fchmod(fd, existing_mode)
        with os.fdopen(fd, "w", encoding="utf-8") as settings_file:
            fd = -1
            json.dump(data, settings_file, indent=2)
            settings_file.write("\n")
            settings_file.flush()
            os.fsync(settings_file.fileno())
        os.replace(temporary, settings_path)
        directory_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    finally:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass

    print("  Wired statusLine -> capture-rates.sh in ~/.claude/settings.json")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
