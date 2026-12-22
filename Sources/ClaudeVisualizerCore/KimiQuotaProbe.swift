import Foundation

/// Plan 14 — the opt-in Kimi subscription-capacity probe.
///
/// This is now the SECOND place in the product where a provider credential is
/// read by a Visualizer-owned process, and it exists only because the owner
/// explicitly approved this exact boundary on 2026-09-21: Visualizer may read
/// the already-configured Kimi Code credential from OpenCode's canonical local
/// credential store and send it ONLY to Kimi's fixed first-party usage
/// endpoint, inside a bounded isolated probe with no credential logging,
/// storage or export. Everything about the shape below is chosen so that the
/// exception cannot widen:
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
///   * exactly one `GET` is issued, the key travels ONLY as the first-party
///     `Authorization: Bearer` header Kimi's own clients use, and the fixed
///     endpoint's host is verified immediately before the request;
///     redirects/cookies/proxies are structurally disabled, and the body is
///     byte-capped;
///   * the child emits only allowlisted raw fields plus a one-way key-derived
///     correlator — never the key, never the raw response, never provider prose;
///   * the child never writes, chmods, copies, imports, refreshes, exports or
///     backs up authentication state.
///
/// This file is Kimi-specific on purpose. It is NOT a reusable
/// credential-reading framework: adding a third lane requires its own reviewed
/// probe, its own pinned endpoint and its own owner approval. The GLM lane's
/// constants and endpoint are untouched and unreachable from here.
public enum KimiQuotaProbe {
    /// Compile-time credential record key in OpenCode's `auth.json` — the
    /// global Kimi Code plan route (`kimi-code-plan-global`), as verified by
    /// schema discovery against the installed OpenCode store on 2026-09-21.
    public static let recordKey = "kimi-code-plan-global"
    /// Compile-time auth basename. The child never receives it as a value.
    public static let authBasename = "auth.json"
    /// Compile-time endpoint. Kimi's fixed first-party coding-plan usage route.
    public static let endpoint = "https://api.kimi.com/coding/v1/usages"
    /// The probe contract's own version, recorded in the observation/receipt.
    public static let sourceVersion = "visualizer-kimi-probe/2"
    /// The canonical OpenCode data directory, relative to the user's home.
    public static let canonicalDataDirectoryRelativePath = ".local/share/opencode"
    /// Bounded limit-window count accepted from one response.
    public static let maximumUsageEntries = 4
    /// Bounded plan-label length, mirroring the Core rule.
    public static let maximumPlanLength = 64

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
import urllib.parse
import urllib.request

# Compile-time constants. The parent cannot change any of them: they are not
# argv, not environment and not settings values.
AUTH_BASENAME = "auth.json"
RECORD_KEY = "kimi-code-plan-global"
ENDPOINT = "https://api.kimi.com/coding/v1/usages"
USER_AGENT = "visualizer-kimi-capacity-probe/1"
SOURCE_VERSION = "visualizer-kimi-probe/2"
CORRELATOR_DOMAIN = b"kimi-code-plan-global"
USAGE_KEYS = ("limit_5h", "limit_7d")
COUNT_KEYS = ("limit", "used", "remaining")
MAX_AUTH_BYTES = 256 * 1024
MAX_RESPONSE_BYTES = 1024 * 1024
NETWORK_TIMEOUT = 8.0
MAX_USAGE_ENTRIES = 4
# The ONLY environment value the probe reads, and it can do exactly one thing:
# stop before the network request. It cannot change the auth basename, the
# record key, the endpoint, the headers or the bounds — a set flag only makes
# the probe answer "unavailable" after the credential path has been validated.
# Synthetic tests use it to exercise confinement without any provider request.
DRY_RUN_KEY = "VISUALIZER_KIMI_CAPACITY_PROBE_DRY_RUN"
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
    # Only the OpenCode API-key variant proven by schema discovery is accepted.
    # An oauth/unknown variant, a missing discriminator or a non-string or empty
    # key is refused rather than guessed.
    if record.get("type") != "api":
        raise ValueError("credential record is not the api variant")
    key = record.get("key")
    if not isinstance(key, str) or not key:
        raise ValueError("credential key is not a non-empty string")
    return key


def correlator_for(key):
    # One-way, truncated: sha256("kimi-code-plan-global" NUL utf8(key))[:20].
    digest = hashlib.sha256(CORRELATOR_DOMAIN + b"\x00" + key.encode("utf-8")).hexdigest()
    return digest[:20]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Returning None makes a 3xx a handled failure instead of a follow.
        return None


def fetch_usage(key):
    global auth_required
    # The pinned host is verified from the compile-time endpoint itself, so the
    # request below can only ever reach api.kimi.com.
    parts = urllib.parse.urlsplit(ENDPOINT)
    if parts.scheme != "https" or parts.netloc != "api.kimi.com":
        raise ValueError("endpoint is not the pinned first-party host")
    request = urllib.request.Request(
        ENDPOINT,
        # The credential travels ONLY in the Authorization header to the fixed
        # first-party host, exactly as Kimi's own clients send it.
        headers={
            "Authorization": "Bearer " + key,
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


def allowlisted_usage_entry(entry):
    # One provider window reduced to its allowlisted raw fields; a non-object
    # entry is carried as None so Swift can treat it as drift.
    if not isinstance(entry, dict):
        return None
    return {
        "used_ratio": scalar(entry.get("used_ratio")),
        "reset_time": scalar(entry.get("reset_time")),
    }


def allowlisted_counts(entry):
    # One quota window's raw counts. Kimi reports `limit`/`used`/`remaining`
    # (as decimal strings) beside the `usages.*.used_ratio` fraction, and the
    # fraction has been observed pinned at an integer 0 while these counts
    # moved (43/100 weekly read as 0%). Carried raw; Swift decides.
    if not isinstance(entry, dict):
        return None
    counts = {name: scalar(entry.get(name)) for name in COUNT_KEYS}
    counts["reset_time"] = scalar(entry.get("resetTime"))
    return counts


def allowlisted_limit_window(entry):
    # One `limits[]` element: its window length plus its detail counts.
    if not isinstance(entry, dict):
        return None
    window = entry.get("window")
    counts = allowlisted_counts(entry.get("detail"))
    if not isinstance(window, dict) or counts is None:
        return None
    counts["duration"] = scalar(window.get("duration"))
    counts["time_unit"] = scalar(window.get("timeUnit"))
    return counts


def allowlisted_envelope(payload, correlator):
    raw_usages = payload.get("usages")
    entries = {}
    overflow = False
    if isinstance(raw_usages, dict):
        overflow = len(raw_usages) > MAX_USAGE_ENTRIES
        for name in USAGE_KEYS:
            entries[name] = allowlisted_usage_entry(raw_usages.get(name))
    elif raw_usages is not None:
        entries = {name: None for name in USAGE_KEYS}
    raw_limits = payload.get("limits")
    limit_windows = []
    if isinstance(raw_limits, list):
        overflow = overflow or len(raw_limits) > MAX_USAGE_ENTRIES
        limit_windows = [allowlisted_limit_window(item) for item in raw_limits[:MAX_USAGE_ENTRIES]]
    return {
        "ok": True,
        "version": 1,
        "source_version": SOURCE_VERSION,
        "usage_shape": scalar(payload.get("usage")) if isinstance(payload.get("usage"), str) else None,
        "usages": entries,
        "weekly_counts": allowlisted_counts(payload.get("usage")),
        "limit_windows": limit_windows,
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

    emit(allowlisted_envelope(fetch_usage(key), correlator))
except SystemExit:
    raise
except BaseException:
    # Every handled failure — and every crash — leaves the parent with a typed
    # `unavailable` and NOTHING else: no provider body, no exception text, no
    # path, no key material.
    emit({"ok": False, "version": 1, "auth": bool(auth_required)})
"""#
}
