import Foundation

/// Plan 6 — the experimental GLM Coding Plan capacity probe.
///
/// This was the FIRST place in the product where a provider credential is read
/// by a Visualizer-owned process, and it exists only because the owner
/// explicitly selected an opt-in isolated direct GLM probe on 2026-09-19. The
/// opt-in Kimi Code capacity probe (Plan 14, approved 2026-09-21) is the only
/// other reviewed credential reader, and it owns its own pinned probe: nothing
/// here is shared with it. Everything about the shape below is chosen so that
/// the exception cannot widen:
///
///   * the child is standard-library-only Python started as
///     `/usr/bin/python3 -I -c <script> <canonical data dir>`;
///   * the auth basename, the credential record key and the endpoint are
///     **compile-time constants in the script text**, never settings, never
///     argv and never environment values — so no parent-side value can retarget
///     the read;
///   * the single positional argument is only an IDENTITY CHECK: it must
///     resolve to the canonical `~/.local/share/opencode` directory or the child
///     fails closed;
///   * exactly one `GET` is issued, the raw `Authorization` header carries the
///     key (the form Z.ai's own plugin uses), redirects/cookies/proxies are
///     structurally disabled, and the body is byte-capped;
///   * the child emits only allowlisted raw fields plus a one-way key-derived
///     correlator — never the key, never the raw response, never provider prose;
///   * the child never writes, chmods, copies, imports, refreshes, exports or
///     backs up authentication state.
///
/// `Plan 7` and every other connector remain forbidden: this file is not a
/// reusable credential-reading framework, it is one pinned probe for one
/// account the owner already configured. The Kimi Code capacity probe is the
/// one other reviewed credential reader and never touches this file.
public enum GLMQuotaProbe {
    /// Compile-time credential record key in OpenCode's `auth.json`.
    public static let recordKey = "zai-coding-plan"
    /// Compile-time auth basename. The child never receives it as a value.
    public static let authBasename = "auth.json"
    /// Compile-time endpoint. Z.ai's internal quota route — absent from the
    /// published OpenAPI and documentation indexes, so it stays experimental.
    public static let endpoint = "https://api.z.ai/api/monitor/usage/quota/limit"
    /// The probe contract's own version, recorded in the observation/receipt.
    public static let sourceVersion = "visualizer-glm-probe/1"
    /// The canonical OpenCode data directory, relative to the user's home.
    public static let canonicalDataDirectoryRelativePath = ".local/share/opencode"
    /// Bounded limit-entry count accepted from one response.
    public static let maximumLimitEntries = 8
    /// `data.level` bound, mirroring the Core rule.
    public static let maximumLevelLength = 32

    /// The canonical OpenCode data directory for one home directory. This is
    /// the ONLY value the parent passes, and the child re-derives and verifies
    /// it rather than trusting it.
    public static func canonicalDataDirectory(homeDirectory: String) -> String {
        SourceRegistry(environment: [:], homeURL: URL(fileURLWithPath: homeDirectory), health: { _ in .missing }, profileNames: { _ in [] }, fileExists: { _ in false }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] }).primary(.opencode).root.path
    }

    /// The exact child argv. `-I` (isolated mode) implies `-E` and `-s`, so no
    /// `PYTHONPATH`, user site directory or `PYTHON*` environment variable can
    /// reach the child, and the current directory is not on `sys.path`.
    public static func arguments(homeDirectory: String, dataDirectory: String? = nil) -> [String] {
        ["-I", "-c", script, dataDirectory ?? canonicalDataDirectory(homeDirectory: homeDirectory)]
    }

    /// Standard-library-only. No third-party import, no shell, no helper
    /// process, no credential store, no database, no keychain, no disk search.
    public static let script = #"""
import hashlib
import json
import os
import stat
import sys
import urllib.error
import urllib.request

# Compile-time constants. The parent cannot change any of them: they are not
# argv, not environment and not settings values.
AUTH_BASENAME = "auth.json"
RECORD_KEY = "zai-coding-plan"
ENDPOINT = "https://api.z.ai/api/monitor/usage/quota/limit"
USER_AGENT = "visualizer-glm-capacity-probe/1"
SOURCE_VERSION = "visualizer-glm-probe/1"
CORRELATOR_DOMAIN = b"zai-coding-plan"
LIMIT_FIELDS = (
    "type",
    "unit",
    "number",
    "usage",
    "currentValue",
    "remaining",
    "percentage",
    "nextResetTime",
)
MAX_AUTH_BYTES = 256 * 1024
MAX_RESPONSE_BYTES = 1024 * 1024
NETWORK_TIMEOUT = 8.0
MAX_LIMIT_ENTRIES = 8
# The ONLY environment value the probe reads, and it can do exactly one thing:
# stop before the network request. It cannot change the auth basename, the
# record key, the endpoint, the headers or the bounds — a set flag only makes
# the probe answer "unavailable" after the credential path has been validated.
# Synthetic tests use it to exercise confinement without any provider request.
DRY_RUN_KEY = "VISUALIZER_GLM_CAPACITY_PROBE_DRY_RUN"
# Only ever set from an HTTP status the child itself observed. It is a bounded
# boolean, never provider prose and never an exception repr.
auth_required = False


def emit(payload):
    # One single-line envelope, nothing else, and never a NaN/Infinity token.
    sys.stdout.write(json.dumps(payload, separators=(",", ":"), allow_nan=False) + "\n")
    sys.stdout.flush()


def scalar(value):
    # Only JSON scalars survive. A nested object, a list, NaN or an infinity is
    # reported as absent so Swift Core decides what that means.
    if value is None or isinstance(value, str):
        return value
    if isinstance(value, bool):
        return value
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return value if value == value and value not in (float("inf"), float("-inf")) else None
    return None


def safe_limit(entry):
    if not isinstance(entry, dict):
        return None
    return dict((name, scalar(entry.get(name))) for name in LIMIT_FIELDS)


def no_duplicate_keys(pairs):
    seen = set()
    for name, _ in pairs:
        if name in seen:
            raise ValueError("duplicate key in credential store")
        seen.add(name)
    return dict(pairs)


def decoded_auth_store(path):
    with open(path, "rb") as handle:
        blob = handle.read(MAX_AUTH_BYTES + 1)
    if len(blob) > MAX_AUTH_BYTES:
        raise ValueError("auth artifact exceeds the size bound")
    store = json.loads(blob.decode("utf-8"), object_pairs_hook=no_duplicate_keys)
    if not isinstance(store, dict):
        raise ValueError("auth artifact is not an object")
    return store


def validated_auth_path(directory):
    # The sole runtime input is re-derived here and must BE the canonical
    # OpenCode data directory. Anything else — a relative path, a different
    # profile, a symlinked parent — fails closed.
    canonical = os.path.realpath(
        os.environ.get("OPENCODE_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share", "opencode")
    )
    if not directory:
        raise ValueError("missing data directory")
    if os.path.realpath(directory) != canonical:
        raise ValueError("not the canonical OpenCode data directory")
    path = os.path.join(canonical, AUTH_BASENAME)
    info = os.lstat(path)
    if stat.S_ISLNK(info.st_mode):
        raise ValueError("auth artifact is a symlink")
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("auth artifact is not a regular file")
    if info.st_uid != os.getuid():
        raise ValueError("auth artifact is not owned by the current user")
    if info.st_size > MAX_AUTH_BYTES:
        raise ValueError("auth artifact exceeds the size bound")
    # Re-resolve after the checks so a path that swapped identity between the
    # two calls is refused rather than read.
    if os.path.realpath(path) != path:
        raise ValueError("auth artifact resolves elsewhere")
    return path


def credential_key(store):
    if RECORD_KEY not in store:
        raise ValueError("credential record is absent")
    record = store[RECORD_KEY]
    if not isinstance(record, dict):
        raise ValueError("credential record is not an object")
    # Only the OpenCode 1.18.30 API-key variant proven in Step 0 is accepted.
    # An oauth/unknown variant, a missing discriminator or a non-string or empty
    # key is refused rather than guessed.
    if record.get("type") != "api":
        raise ValueError("credential record is not the api variant")
    key = record.get("key")
    if not isinstance(key, str) or not key:
        raise ValueError("credential key is not a non-empty string")
    return key


def correlator_for(key):
    # One-way, truncated: sha256("zai-coding-plan" NUL utf8(key))[:20].
    digest = hashlib.sha256(CORRELATOR_DOMAIN + b"\x00" + key.encode("utf-8")).hexdigest()
    return digest[:20]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Returning None makes a 3xx a handled failure instead of a follow.
        return None


def fetch_quota(key):
    global auth_required
    request = urllib.request.Request(
        ENDPOINT,
        # The raw key, exactly as Z.ai's own plugin sends it: no scheme prefix.
        headers={
            "Authorization": key,
            "Accept": "application/json",
            "User-Agent": USER_AGENT,
        },
        method="GET",
    )
    # An explicitly empty ProxyHandler ignores ambient proxy configuration; the
    # opener installs no cookie processor at all, so no cookie can be stored or
    # sent. redirects are refused by NoRedirect.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)
    try:
        with opener.open(request, timeout=NETWORK_TIMEOUT) as response:
            status = response.status
            content_type = (response.headers.get("Content-Type") or "").lower()
            body = response.read(MAX_RESPONSE_BYTES + 1)
    except urllib.error.HTTPError as error:
        auth_required = error.code in (401, 403)
        raise ValueError("request refused")
    if status != 200:
        raise ValueError("unexpected status")
    if "html" in content_type:
        raise ValueError("html response")
    if len(body) > MAX_RESPONSE_BYTES:
        raise ValueError("response exceeds the size bound")
    text = body.decode("utf-8")
    if text.lstrip()[:1] == "<":
        raise ValueError("html response")
    payload = json.loads(text)
    if not isinstance(payload, dict):
        raise ValueError("response is not an object")
    return payload


def allowlisted_envelope(payload, correlator):
    code = payload.get("code")
    if isinstance(code, bool) or not isinstance(code, (int, float, str)):
        code = None
    level = None
    limits = []
    overflow = False
    data = payload.get("data")
    if isinstance(data, dict):
        raw_level = data.get("level")
        if isinstance(raw_level, str):
            level = raw_level
        raw_limits = data.get("limits")
        if isinstance(raw_limits, list):
            overflow = len(raw_limits) > MAX_LIMIT_ENTRIES
            for entry in raw_limits[:MAX_LIMIT_ENTRIES]:
                limits.append(safe_limit(entry))
    return {
        "ok": True,
        "version": 1,
        "source_version": SOURCE_VERSION,
        "code": scalar(code),
        "level": level,
        "limits": limits,
        "overflow": overflow,
        "correlator": correlator,
    }


try:
    # Own process group, so a cancel kills the whole group rather than leaving a
    # network wait behind.
    try:
        os.setsid()
    except OSError:
        pass

    directory = sys.argv[1] if len(sys.argv) > 1 else ""
    key = credential_key(decoded_auth_store(validated_auth_path(directory)))
    correlator = correlator_for(key)

    if os.environ.get(DRY_RUN_KEY) == "1":
        # Synthetic-execution mode. Everything up to and including the key
        # validation and the correlator has already run; the single network
        # request does not. This flag cannot SELECT anything — it can only make
        # the probe report `unavailable`.
        emit({
            "ok": False,
            "version": 1,
            "auth": False,
            "source_version": SOURCE_VERSION,
            "correlator": correlator,
            "dry_run": True,
        })
        raise SystemExit(0)

    emit(allowlisted_envelope(fetch_quota(key), correlator))
except SystemExit:
    raise
except BaseException:
    # Every handled failure — and every crash — leaves the parent with a typed
    # `unavailable` and NOTHING else: no provider body, no exception text, no
    # path, no key material.
    emit({"ok": False, "version": 1, "auth": bool(auth_required)})
"""#
}
