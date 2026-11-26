import Foundation

/// Standard-library-only Claude usage probe. The child reads only the current
/// OAuth access credential, never performs credential recovery, and emits only
/// allowlisted quota fields from the fixed Anthropic usage endpoint.
public enum ClaudeReadOnlyUsageProbe {
    public static let script = #"""
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

MAX_RESPONSE_BYTES = 1024 * 1024
MAX_CREDENTIAL_BYTES = 64 * 1024
SECURITY_PATH = "/usr/bin/security"
KEYCHAIN_SERVICES = ("Claude Code-credentials", "Claude Code")

def emit(payload):
    print(json.dumps(payload, separators=(",", ":")))

try:
    os.setsid()
except OSError:
    pass

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

def safe_window(value):
    if not isinstance(value, dict):
        return None
    return {
        "utilization": value.get("utilization"),
        "resets_at": value.get("resets_at"),
    }

def safe_scoped_limit(value):
    if not isinstance(value, dict):
        return None
    scope = value.get("scope")
    model = scope.get("model") if isinstance(scope, dict) else None
    return {
        "kind": value.get("kind"),
        "group": value.get("group"),
        "percent": value.get("percent"),
        "resets_at": value.get("resets_at"),
        "is_active": value.get("is_active"),
        "scope": {
            "model": {
                "id": model.get("id"),
                "display_name": model.get("display_name"),
            }
        } if isinstance(model, dict) else None,
    }

class ReadFailure(Exception):
    def __init__(self, reason):
        self.reason = reason

# Only bounded categories cross the child boundary. Never include stderr or
# credential contents. Unclassified store failures are not proof of absence.
FAILURE_PRIORITY = {"absent": 0, "expired": 1, "invalid_response": 2, "access_blocked": 3, "timeout": 4}

def access_token_from_blob(blob):
    if not isinstance(blob, (bytes, bytearray)) or len(blob) > MAX_CREDENTIAL_BYTES:
        return ""
    try:
        store = json.loads(bytes(blob).decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return ""
    oauth = store.get("claudeAiOauth") if isinstance(store, dict) else None
    token = str(oauth.get("accessToken") or "").strip() if isinstance(oauth, dict) else ""
    expires_at = oauth.get("expiresAt") if isinstance(oauth, dict) else None
    if token and isinstance(expires_at, (int, float)) and expires_at <= time.time() * 1000:
        raise ReadFailure("expired")
    return token

def load_access_token(claude_home):
    failure = "absent"
    def remember(reason):
        nonlocal failure
        if FAILURE_PRIORITY[reason] > FAILURE_PRIORITY[failure]:
            failure = reason
    credential_path = os.path.join(claude_home, ".credentials.json")
    try:
        with open(credential_path, "rb") as handle:
            blob = handle.read(MAX_CREDENTIAL_BYTES + 1)
        token = access_token_from_blob(blob)
        if token:
            return token
    except ReadFailure as error:
        remember(error.reason)
    except FileNotFoundError:
        pass
    except OSError:
        remember("access_blocked")

    if sys.platform != "darwin" or not os.path.isfile(SECURITY_PATH):
        raise ReadFailure(failure)
    keychain_environment = {
        "HOME": os.environ.get("HOME", ""),
        "PATH": "/usr/bin:/bin",
        "LANG": "C",
        "LC_ALL": "C",
    }
    # Newer Claude Code CLIs store the live credential under the login
    # username while an older item with the same service name can linger
    # with blanked tokens. A bare service lookup returns whichever item the
    # Keychain lists first, so the account-scoped lookup must run before the
    # bare fallback or the stale item permanently shadows the live one.
    account = os.environ.get("USER", "").strip()
    if not account:
        home = os.environ.get("HOME", "").strip()
        account = os.path.basename(os.path.normpath(home)) if home else ""
    lookups = []
    for service in KEYCHAIN_SERVICES:
        if account:
            lookups.append((service, account))
        lookups.append((service, None))
    for lookup_index, (service, service_account) in enumerate(lookups):
        command = [SECURITY_PATH, "find-generic-password", "-s", service]
        if service_account is not None:
            command += ["-a", service_account]
        command.append("-w")
        try:
            result = subprocess.run(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                # Preserve the existing bounded lookup contract. Do not add
                # credential recovery, access grants or interactive retries.
                timeout=12.0 if lookup_index == 0 else 2.0,
                check=False,
                env=keychain_environment,
            )
        except subprocess.TimeoutExpired:
            remember("timeout")
            continue
        except (OSError, subprocess.SubprocessError):
            remember("access_blocked")
            continue
        if result.returncode == 0:
            try:
                token = access_token_from_blob(result.stdout)
                if token:
                    return token
            except ReadFailure as error:
                remember(error.reason)
        elif result.returncode != 44:  # errSecItemNotFound (low exit byte)
            remember("access_blocked")
    raise ReadFailure(failure)

try:
    test_mode = os.environ.get("VISUALIZER_CLAUDE_READ_ONLY_TEST")
    if test_mode == "1":
        emit({"ok": False, "source": "test"})
        raise SystemExit(0)

    claude_home = os.environ.get("CLAUDE_HOME", "").strip()
    if not claude_home:
        raise ValueError("missing Claude home")
    token = load_access_token(claude_home)
    if test_mode == "keychain":
        emit({"ok": bool(token), "source": "keychain-test"})
        raise SystemExit(0)
    if not token:
        emit({"ok": False, "reason": "absent"})
        raise SystemExit(0)


    request = urllib.request.Request(
        "https://api.anthropic.com/api/oauth/usage",
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "Content-Type": "application/json",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "claude-code/visualizer-read-only",
        },
    )
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)
    try:
        response = opener.open(request, timeout=5.0)
    except urllib.error.HTTPError as error:
        raise ReadFailure("http_401" if error.code == 401 else "http_refused")
    with response:
        encoded = response.read(MAX_RESPONSE_BYTES + 1)
        if len(encoded) > MAX_RESPONSE_BYTES:
            raise ValueError("quota response too large")
        source = json.loads(encoded.decode("utf-8")) or {}

    safe_limits = []
    for entry in source.get("limits") or []:
        safe = safe_scoped_limit(entry)
        if safe is not None:
            safe_limits.append(safe)
    emit({
        "ok": True,
        "five_hour": safe_window(source.get("five_hour")),
        "seven_day": safe_window(source.get("seven_day")),
        "limits": safe_limits,
    })
except SystemExit:
    raise
except ReadFailure as error:
    emit({"ok": False, "reason": error.reason})
except (TimeoutError, subprocess.TimeoutExpired):
    emit({"ok": False, "reason": "timeout"})
except urllib.error.URLError as error:
    emit({"ok": False, "reason": "timeout" if isinstance(error.reason, TimeoutError) else "transport"})
except Exception:
    emit({"ok": False, "reason": "invalid_response"})
"""#
}
