#!/usr/bin/env python3
"""Plan 13 release privacy scan: forbidden content in release trees, app bundles
and generated payload/report/API/log fixtures.

This scanner is the executable form of the Plan 13 gate

    "Run exact Plan 9 adversarial suite and forbidden-field scan against
     packaged bytes and generated payload/report/API fixtures."

It does **not** invent a vocabulary. Every word, fragment, shape rule and rule
name below is taken from the in-tree surfaces that already own it:

* ``Sources/ClaudeVisualizerCore/FleetScopes.swift`` — ``FleetForbiddenFields``
  (the wire/scope vocabulary: ``forbiddenWords``, ``maximumStringValueBytes``,
  ``words(ofField:)``, ``valueRule``) and ``FleetScopeEnforcement``.
* ``Sources/ClaudeVisualizerCore/ReadOnlyPrivacyRules.swift`` — ``ReadOnlyPrivacyRules``
  (``forbiddenValueFragments``, ``emittableFields``, ``allowsRawIdentifier``,
  ``looksLikeRawIdentifier``) and ``FleetSyncDocumentKind``.
* ``Sources/ClaudeVisualizerCore/FleetHubSummary.swift`` —
  ``FleetSummaryVocabulary.forbiddenWords`` and ``FleetSummaryPrivacy`` (the
  Plan 9 summary scan the Python dashboard mirrors).
* ``Sources/ClaudeVisualizerCore/ReadOnlyQueryPrivacy.swift`` — the Plan 12
  redaction pass; its ``forbiddenWords`` is the **union** of the layers above
  plus ``folder``/``revisionpath``/``sealedby``, and its ``digestValuedKeys``
  names the leaves whose value is deliberately a digest. This scanner applies
  that same union, so a leaf no fleet document could carry is a finding here
  too.
* ``Sources/ClaudeVisualizerCore/UsageReportBuilder.swift`` —
  ``UsageReportRedaction`` (``forbiddenFieldNames``, ``forbiddenPathFragments``)
  for rendered reports.
* ``dashboard/server.py`` — ``FLEET_HUB_SUMMARY_FORBIDDEN_WORDS`` /
  ``_fleet_is_forbidden_word``: the Python half of the same rule.
* ``docs/RELEASE-PROCESS.md`` — source export hygiene and review requirements.


Rule names are the in-tree names where one exists (``forbidden_value``,
``forbidden_word_<word>``, ``absolute_path``, ``oversize_value``,
``credential_shape``, ``raw_identifier``, ``personal_identifier_shape``,
``account_correlator_shape``, ``account_fingerprint_shape``,
``origin_not_a_pseudonym``); the rest describe conditions no runtime document
can express (bundle/entitlement, file name, archive member and allowlist
hygiene) and are printed by ``--list-rules``.

Findings carry a **path, a rule name and a compile-time pattern label**, never
the offending value — the same discipline ``FleetForbiddenFieldViolation``
states ("path and rule name only"). Credentials, identifiers, private-name
tokens and oversize values are reported masked, with a ``matchSha256`` prefix so
a reviewer can name the exact hit in an allowlist without copying it.

Kinds
-----

``release-tree``
    an exported source tree. Every file is scanned for absolute paths,
    credential shapes, private infrastructure names and forbidden file names and
    directories. Keys of ordinary JSON are *not* word-screened (that vocabulary
    belongs to generated documents), but a nested JSON document that declares
    itself generated (it carries ``generator``/``schemaVersion``) is screened as
    a document.

``bundle``
    an ``*.app`` bundle or its ``Contents/Resources`` tree. As ``release-tree``,
    plus: the exact ``com.apple.security.application-groups`` entitlement key in
    any packaged byte fails (Plan 13's entitlement gate), binary resources are
    byte-scanned rather than assumed text, ``Info.plist`` values are read through
    ``plistlib`` (so a UTF-16 binary plist is not a blind spot), and the settled
    ATS posture is reported as a note.

``fixtures``
    generated payload/report/API/log fixtures. Rendered reports, payload
    documents, API responses and logs get the document rules on top of the text
    rules: the forbidden-field word scan over every key, the value-shape rules,
    and ``UsageReportRedaction``'s literal field names and path fragments for a
    rendered report.

``auto`` picks ``bundle`` for an ``*.app``/``Contents`` tree, ``fixtures`` for a
file, and ``release-tree`` for any other directory.

Word-rule reach
---------------

``--word-rules`` decides how far the forbidden *field-name* rule reaches:
``auto`` (default) screens every document in the ``fixtures`` kind — the caller
has declared that corpus to be generated artifacts — and only self-declaring
documents (``generator``/``schemaVersion``) inside a release tree or bundle;
``declared`` narrows even the ``fixtures`` kind to self-declaring documents,
which is what a mixed fixture directory of third-party session transcripts
needs; ``always`` parses every document-shaped file; ``never`` disables the rule
and leaves the text and value-shape rules.

Reviewed false positives
------------------------

``--allowlist PATH`` takes an explicit review record:

.. code-block:: json

    {
      "version": 1,
      "reviewer": "name", "reviewedAt": "2026-09-20",
      "entries": [
        {
          "path": "glob/over/the/reported/path",
          "rule": "forbidden_value",
          "match": "/Users/",            // or "matchSha256": "…"
          "reason": "why this is not a leak",
          "reviewer": "name", "reviewedAt": "2026-09-20",
          "expires": "2027-09-20"        // optional
        }
      ]
    }

``path`` and ``rule`` are required, and a ``rule`` of ``*`` must carry a
``match`` or ``matchSha256`` constraint, so no entry can suppress everything.
``reason``, ``reviewer`` and ``reviewedAt`` are required and ``expires`` may
retire an entry. ``path`` is matched against both the working-directory-relative
and target-root-relative form of a finding. Suppressed findings are reported
under ``allowlisted`` with the entry's reason, never dropped silently; an entry
that suppresses nothing is a ``stale_allowlist_entry`` finding, an expired entry
is an ``expired_allowlist_entry`` finding, and an entry that is not a valid
review record is a ``malformed_allowlist`` error (exit ``2``). An allowlist can
therefore never accumulate doubt: it either names a reviewed false positive or
it fails the gate.

Exit codes
----------

``0``  nothing to review.
``1``  findings (including allowlist hygiene: a stale, expired or malformed
       entry is itself something to review).
``2``  the scan could not run as asked: bad arguments, an unreadable target, or
       an allowlist that is not a valid reviewed-false-positive record.

Only the Python 3 standard library is used, and nothing is written outside
stdout.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import contextlib
import datetime
import fnmatch
import hashlib
import io
import json
import plistlib
import re
import os
import pwd
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Sequence, Set, Tuple

SCANNER_NAME = "scan_release_privacy"
SCANNER_VERSION = 1

EXIT_CLEAN = 0
EXIT_FINDINGS = 1
EXIT_ERROR = 2

KINDS = ("auto", "release-tree", "bundle", "fixtures")

# ---------------------------------------------------------------------------
# Vocabulary (provenance: see the module docstring)
# ---------------------------------------------------------------------------

# `FleetForbiddenFields.forbiddenWords` (FleetScopes.swift).
FIELD_FORBIDDEN_WORDS: Tuple[str, ...] = (
    "id", "ids", "uuid", "guid",
    "name", "names", "title",
    "path", "paths", "dir", "directory", "cwd",
    "command", "commands", "pid", "pids", "process",
    "prompt", "prompts", "transcript", "transcripts",
    "message", "messages", "content", "text",
    "token", "secret", "secrets", "password", "passwd",
    "credential", "credentials", "apikey", "jwt", "bearer", "cookie", "oauth",
    "database", "hostname", "machinename", "env", "environment",
    "raw", "log", "logs", "stderr", "stdout", "rollout", "conversation", "thread",
)

# `FleetSummaryVocabulary.forbiddenWords` (FleetHubSummary.swift), which the
# Python dashboard mirrors as `FLEET_HUB_SUMMARY_FORBIDDEN_WORDS`.
SUMMARY_FORBIDDEN_WORDS: Tuple[str, ...] = (
    "nodeid", "keyid", "secret", "token", "password", "credential", "apikey",
    "path", "prompt", "transcript", "profile", "username", "host", "address",
    "sessionid", "fingerprint", "pid", "nonce", "signature", "privatekey",
)

# `ReadOnlyQueryPrivacy.forbiddenWords` adds exactly these three.
READ_ONLY_REPORT_FORBIDDEN_WORDS: Tuple[str, ...] = ("folder", "revisionpath", "sealedby")

# Keys whose *word* rule the owning in-tree document contract does not apply,
# because the key is a compiled emittable field and its value is what is
# constrained instead: `nodeId` is a wire field with a canonical-identifier
# value rule (`FleetSyncPrivacy.allowsRawIdentifier`), and `accountFingerprint`
# is shape-checked by `FleetForbiddenFields` rather than forbidden.
WORDS_EXEMPT_KEYS: Set[str] = {"nodeId", "accountFingerprint"}

# The union `ReadOnlyQueryPrivacy.forbiddenWords` compiles. Matching is
# word-exact after camelCase/separator splitting: `inputTokens` splits to
# `input` + `tokens`, and `tokens` is deliberately not a forbidden word.
FORBIDDEN_KEY_WORDS: Set[str] = set(
    FIELD_FORBIDDEN_WORDS + SUMMARY_FORBIDDEN_WORDS + READ_ONLY_REPORT_FORBIDDEN_WORDS
)

# `FleetForbiddenFields.maximumStringValueBytes`.
MAXIMUM_STRING_VALUE_BYTES = 256

# `FleetSyncPrivacy.forbiddenValueFragments` — the wire layer.
SYNC_VALUE_FRAGMENTS: Tuple[Tuple[str, str], ...] = (
    ("home_directory", "/Users/"),
    ("var_directory", "/var/"),
    ("private_directory", "/private/"),
    ("tmp_directory", "/tmp/"),
    ("home_other", "/home/"),
    ("claude_profile", ".claude"),
    ("hermes_profile", ".hermes"),
    ("file_url", "file://"),
    ("bearer_header", "Bearer "),
    ("openai_key_prefix", "sk-"),
    ("pem_private_key", "BEGIN PRIVATE KEY"),
)

# `FleetSummaryPrivacy.forbiddenValueFragments` / the dashboard's
# `FLEET_HUB_SUMMARY_FORBIDDEN_VALUE_FRAGMENTS` (Plan 9's narrower list).
SUMMARY_VALUE_FRAGMENTS: Tuple[Tuple[str, str], ...] = (
    ("home_directory", "/Users/"),
    ("var_directory", "/var/"),
    ("private_directory", "/private/"),
    ("tmp_directory", "/tmp/"),
    ("claude_profile", ".claude"),
    ("hermes_profile", ".hermes"),
    ("file_url", "file://"),
)

# What any packaged byte or generated document may never contain: the union of
# the two in-tree fragment lists, deduplicated by fragment.
VALUE_FRAGMENTS: Tuple[Tuple[str, str], ...] = tuple(
    sorted(set(SYNC_VALUE_FRAGMENTS + SUMMARY_VALUE_FRAGMENTS), key=lambda item: item[1])
)

# `UsageReportRedaction.forbiddenFieldNames` — literal (quoted) names a rendered
# report may never carry; JSON bodies are covered by the word rule instead.
REPORT_FIELD_LITERALS: Tuple[str, ...] = (
    '"prompt"', '"prompts"', '"transcript"', '"transcripts"',
    '"title"', '"titles"', '"cwd"', '"pid"', '"pids"',
    '"environment"', '"env"', '"credential"', '"credentials"',
    '"apiKey"', '"api_key"', '"accessToken"', '"access_token"',
    '"rawDatabase"', '"ledgerPath"', '"reportPath"',
)

# `UsageReportRedaction.forbiddenPathFragments`.
REPORT_PATH_FRAGMENTS: Tuple[str, ...] = (
    "/Users/", "/home/", "/private/", ".claude/", ".codex/", ".hermes/",
    "usage-ledger", "weekly-reports", "usage-reports", "state.json",
    "visualizer/visualizer/",
)

# `FleetSyncPrivacy.allowsRawIdentifier` (wire + facade) plus
# `ReadOnlyQueryPrivacy`'s digest-valued leaves: the only keys whose value may
# be an opaque identifier rather than a finding.
RAW_IDENTIFIER_ALLOWED_KEYS: Set[str] = {
    "nodeId", "contentDigest", "batchDigest", "previousBatchDigest",
    "fleetRevisionDigest", "vectorDigest", "factDigest",
}
DIGEST_VALUED_KEYS: Set[str] = {
    "sealDigest", "digest", "revisionDigest", "vectorDigest", "factDigest",
    "cursor", "report", "accountCorrelator",
}

# Credential shapes. `credential_shape` is the in-tree rule name; the label is
# this scanner's pattern identifier.
CREDENTIAL_PREFIX_PATTERNS: Tuple[Tuple[str, str], ...] = (
    ("anthropic_key_prefix", "sk-ant-"),
    ("openai_key_prefix", "sk-"),
    ("github_pat_prefix", "ghp_"),
    ("github_oauth_prefix", "gho_"),
    ("github_app_prefix", "ghs_"),
    ("github_refresh_prefix", "ghr_"),
    ("github_fine_grained_pat", "github_pat_"),
    ("slack_bot_token", "xoxb-"),
    ("slack_user_token", "xoxp-"),
    ("slack_app_token", "xoxa-"),
    ("bearer_header", "Bearer "),
)
CREDENTIAL_REGEX_PATTERNS: Tuple[Tuple[str, "re.Pattern"], ...] = (
    ("aws_access_key_id", re.compile(rb"\bAKIA[0-9A-Z]{16}\b")),
    ("google_api_key", re.compile(rb"\bAIza[0-9A-Za-z_\-]{35}\b")),
    ("pem_private_key_block", re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    ("jwt_shape", re.compile(rb"\b[A-Za-z0-9_\-]{16,}\.[A-Za-z0-9_\-]{16,}\.[A-Za-z0-9_\-]{16,}\b")),
)

# Native code necessarily contains path fragments and credential *prefixes*
# used to find local stores, construct headers, and reject sensitive values.
# Inspect all executable bytes for concrete paths and credential payloads;
# do not exempt the executable or allowlist a prefix that could hide a real key.
MACHO_MAGICS = {
    b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe",
    b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
NATIVE_PRIVATE_PATH = re.compile(
    rb"/(?:Users|home)/[^/\x00\r\n\t \"<>]+(?:/[^\x00\r\n\t \"<>]*)?"
    rb"|/(?:private/)?var/folders/[^\x00\r\n\t \"<>]+"
    rb"|[A-Za-z]:\\Users\\[^\x00\r\n\t \"<>]+"
)

# Value-shape regexes mirroring `FleetForbiddenFields.valueRule`.
UUID_SHAPE = re.compile(rb"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b")
LONG_HEX_SHAPE = re.compile(rb"\b[0-9a-fA-F]{32,}\b")
CANONICAL_IDENTIFIER_SHAPE = re.compile(rb"\b[A-Za-z0-9_\-]{43}\b")
EMAIL_SHAPE = re.compile(rb"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+\b")
PHONE_SHAPE = re.compile(rb"(?<![A-Za-z0-9_+])\+[1-9][0-9]{8,14}(?![A-Za-z0-9_])")
ACCOUNT_HEX_SHAPE = re.compile(rb"\A[0-9a-f]{20}\Z")
# One pass over a text line for the three identifier shapes, so the precedence
# in `valueRule` (canonical, then uuid, then long hex) can be applied per match.
IDENTIFIER_SHAPE = re.compile(
    rb"\b(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    rb"|[0-9a-fA-F]{32,}"
    rb"|[A-Za-z0-9_\-]{43})\b"
)

# Private infrastructure names. Each is a machine, account or registry name that
# PUBLIC-SOURCE-HYGIENE.md excludes ("private service names", "account
# handles", "machine inventories") and that is evidenced in-tree as private-only
# rather than product vocabulary. Labels, not values, travel in the report.
PRIVATE_NAME_TOKENS: Tuple[Tuple[str, str], ...] = (
    ("local_build_registry", "tic" + "-tools"),
)

# Bundle rule: this literal key may not exist anywhere in packaged bytes
# (Plan 13: "any `com.apple.security.application-groups` entry fails").
BUNDLE_FORBIDDEN_STRINGS: Tuple[Tuple[str, str], ...] = (
    ("application_groups_entitlement", "com.apple.security.application-groups"),
)
BUNDLE_APPLICATION_GROUPS_RULE = "bundle_application_groups"
ATS_KEY = "NSAppTransportSecurity"

# Export hygiene: files and directories that must not be shipped at all.
FORBIDDEN_FILE_NAMES: Set[str] = {
    ".env", ".netrc", ".claude.json", ".bash_history", ".zsh_history",
    ".python_history", "id_rsa", "id_ed25519", "id_ecdsa",
    "credentials.json", "secrets.json", "token.json", "keychain.json",
}
FORBIDDEN_FILE_SUFFIXES: Set[str] = {
    ".p12", ".pfx", ".mobileprovision", ".provisionprofile", ".key", ".pem",
    ".keystore", ".jks", ".sqlite", ".sqlite3", ".db", ".log",
}
FORBIDDEN_DIRECTORY_NAMES: Set[str] = {".hermes", ".claude", ".codex"}
PRIVATE_METADATA_DIRECTORY = ".git"

# A path *inside* a tree whose own name leaks a machine location.
PATH_FRAGMENT_RULES: Tuple[Tuple[str, str], ...] = (
    ("claude_profile", ".claude"),
    ("hermes_profile", ".hermes"),
    ("codex_profile", ".codex"),
    ("usage_ledger", "usage-ledger"),
    ("weekly_reports", "weekly-reports"),
    ("usage_reports", "usage-reports"),
)

# Directories never descended into. `.git` is separate: `--require-history-free`
# turns its presence into a finding.
EXCLUDED_DIR_NAMES: Set[str] = {
    PRIVATE_METADATA_DIRECTORY, ".build", "node_modules", "DerivedData",
    ".xcode-compile-check", "__pycache__", ".venv", "venv",
    ".bounded-output", ".bounded-cache",
}
EXCLUDED_FILE_SUFFIXES: Set[str] = {".pyc", ".pyo", ".o", ".swp", ".orig", ".rej"}
EXCLUDED_FILE_NAMES: Set[str] = {".DS_Store"}

# Archives whose member lists and text members are inspected
# (PUBLIC-SOURCE-HYGIENE.md check 5). Containers the standard library cannot
# open are reported as coverage notes, never assumed clean.
INSPECTABLE_ARCHIVE_SUFFIXES: Tuple[str, ...] = (
    ".zip", ".jar", ".whl", ".tar", ".tar.gz", ".tgz", ".tar.bz2", ".tbz2",
    ".tar.xz", ".txz",
)
UNINSPECTABLE_CONTAINER_SUFFIXES: Tuple[str, ...] = (".dmg", ".pkg", ".xcarchive", ".ipa")
ARCHIVE_MEMBER_FRAGMENTS: Tuple[Tuple[str, str], ...] = (
    ("home_directory", "/Users/"),
    ("claude_profile", ".claude"),
    ("hermes_profile", ".hermes"),
    ("private_metadata", ".git/"),
    ("node_modules", "node_modules/"),
    ("excluded_build_output", ".bounded-output/"),
)
ARCHIVE_UNSAFE_MEMBER_RULE = "archive_unsafe_member"
ARCHIVE_FORBIDDEN_MEMBER_RULE = "archive_forbidden_member"

# Extensions whose *text* gets the identifier-shape rules (documents and logs).
# `.json`/`.jsonl`/`.ndjson`/`.log` always qualify; rendered-document extensions
# qualify in the `bundle` and `fixtures` kinds only, so a source tree's prose is
# not screened for sample UUIDs.
DOCUMENT_IDENTITY_SUFFIXES: Set[str] = {".json", ".jsonl", ".ndjson", ".log"}
RENDERED_DOCUMENT_SUFFIXES: Set[str] = {
    ".md", ".markdown", ".html", ".htm", ".txt", ".csv", ".rst",
}
GENERATED_DOCUMENT_SUFFIXES: Set[str] = {".json", ".jsonl", ".ndjson"}
FIXTURE_DOCUMENT_SUFFIXES: Set[str] = {".json", ".jsonl", ".ndjson", ".log"}

# How far the forbidden *field-name* rule reaches. `auto` (the default) applies it
# to every document in the `fixtures` kind — the caller has declared that corpus
# to be generated payloads, reports, API responses and logs — and only to
# documents that declare themselves generated inside a release tree or bundle.
# `declared` narrows even the fixtures kind to self-declaring documents, which is
# what a mixed fixture directory of third-party transcripts needs.
WORD_RULES_MODES: Tuple[str, ...] = ("auto", "always", "declared", "never")
GENERATED_DECLARATION_KEYS: Tuple[str, ...] = ("generator", "schemaVersion", "schema_version")

# Rules whose matched text is a compile-time pattern, a file name or a
# vocabulary word, so it may appear in the report. Every other rule masks.
REVEALED_RULES: Set[str] = {
    "forbidden_value",
    "report_forbidden_field",
    "report_forbidden_path_fragment",
    "forbidden_path_fragment",
    "forbidden_file_name",
    "forbidden_file_suffix",
    "forbidden_directory",
    BUNDLE_APPLICATION_GROUPS_RULE,
    ARCHIVE_UNSAFE_MEMBER_RULE,
    ARCHIVE_FORBIDDEN_MEMBER_RULE,
}

MALFORMED_ALLOWLIST_RULE = "malformed_allowlist"
STALE_ENTRY_RULE = "stale_allowlist_entry"
EXPIRED_ENTRY_RULE = "expired_allowlist_entry"
UNINSPECTABLE_RULE = "uninspectable_container"
SCAN_ERROR_RULE = "scan_error"

DEFAULT_MAX_FILE_BYTES = 8 * 1024 * 1024
DEFAULT_MAX_FINDINGS_PER_FILE = 25


# ---------------------------------------------------------------------------
# Findings
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Finding:
    """One violation. ``matched`` is kept in memory for allowlist matching and is
    never serialized; the report carries ``masked`` and ``match_sha256``."""

    path: str
    root_relative_path: str
    kind: str
    rule: str
    pattern: str
    line: int
    matched: str = field(repr=False, compare=False)

    @property
    def match_sha256(self) -> str:
        return hashlib.sha256(self.matched.encode("utf-8", "replace")).hexdigest()[:16]

    @property
    def masked(self) -> str:
        value = self.matched
        if self.rule in REVEALED_RULES or self.rule.startswith("forbidden_word_"):
            return value if len(value) <= 60 else value[:57] + "..."
        if len(value) <= 8:
            return "<%d chars>" % len(value)
        # A non-revealed value is described, never excerpted: printing its first
        # and last characters would leak credential-shaped material into a report
        # the reviewer is expected to paste into a ticket.
        return "<%d chars>" % len(value)

    def as_json(self) -> Dict[str, Any]:
        return {
            "path": self.path,
            "rootRelativePath": self.root_relative_path,
            "kind": self.kind,
            "rule": self.rule,
            "pattern": self.pattern,
            "line": self.line,
            "matchSha256": self.match_sha256,
            "masked": self.masked,
        }

    def sort_key(self) -> Tuple[str, int, str, str, str]:
        return (self.path, self.line, self.rule, self.pattern, self.match_sha256)


def _dedupe_key(finding: Finding) -> Tuple[str, str, str, int, str]:
    return (finding.path, finding.rule, finding.pattern, finding.line, finding.match_sha256)


# ---------------------------------------------------------------------------
# Shape helpers (mirrors of the Swift rules)
# ---------------------------------------------------------------------------


def field_words(name: str) -> List[str]:
    """`FleetForbiddenFields.words(ofField:)`: camelCase and ``_ - .`` split."""
    words: List[str] = []
    current = ""
    for character in name:
        if character in ("_", "-", "."):
            if current:
                words.append(current.lower())
                current = ""
            continue
        if character.isupper():
            if current:
                words.append(current.lower())
            current = character
        else:
            current += character
    if current:
        words.append(current.lower())
    return words


def is_forbidden_word(word: str) -> bool:
    """`FleetSummaryPrivacy.isForbiddenWord` / the dashboard's rule."""
    normalised = word.replace("_", "").replace("-", "").lower()
    return normalised in FORBIDDEN_KEY_WORDS


def forbidden_words_of(key: str) -> List[str]:
    """`FleetForbiddenFields.scan`: the whole joined name is tested first, so a
    compound entry reports its own rule rather than the word it contains."""
    if key in WORDS_EXEMPT_KEYS:
        return []
    words = field_words(key)
    joined = "".join(words)
    if is_forbidden_word(joined):
        return [joined]
    return [word for word in words if is_forbidden_word(word)]


def is_canonical_base64url_identifier(text: str, expected_bytes: int = 32) -> bool:
    """`FleetBase64URL.isCanonical(text, expectedBytes:)`."""
    if not text or any(character in text for character in ("=", "+", "/")):
        return False
    alphabet = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    if any(character not in alphabet for character in text):
        return False
    padded = text + "=" * (-len(text) % 4)
    try:
        decoded = base64.urlsafe_b64decode(padded)
    except (binascii.Error, ValueError):
        return False
    if len(decoded) != expected_bytes:
        return False
    return base64.urlsafe_b64encode(decoded).decode("ascii").rstrip("=") == text


def is_email_shape(text: str) -> bool:
    """`FleetForbiddenFields.isEmailShape`."""
    if " " in text or "@" not in text:
        return False
    _, _, domain = text.partition("@")
    return bool(domain) and "." in domain


def is_uuid_shape(text: str) -> bool:
    parts = text.split("-")
    if [len(part) for part in parts] != [8, 4, 4, 4, 12]:
        return False
    return all(character in "0123456789abcdefABCDEF" for character in "".join(parts))


def is_long_hex_shape(text: str) -> bool:
    return len(text) >= 32 and all(character in "0123456789abcdefABCDEF" for character in text)


def is_jwt_shape(text: str) -> bool:
    parts = text.split(".")
    if len(parts) != 3 or any(len(part) < 16 for part in parts):
        return False
    return all(
        character.isascii() and (character.isalnum() or character in "-_")
        for character in "".join(parts)
    )


def is_phone_shape(text: str) -> bool:
    return PHONE_SHAPE.match(text.encode("utf-8", "replace")) is not None


def is_account_hex_shape(text: Optional[str]) -> bool:
    """Exactly twenty lowercase hex characters — `AccountFingerprintRules`."""
    if not text:
        return False
    return ACCOUNT_HEX_SHAPE.match(text.encode("utf-8", "replace")) is not None


def is_installation_pseudonym(text: str) -> bool:
    """`FleetPseudonyms.installationPrefix` + `isWellFormedInstallationPseudonym`."""
    if not text.startswith("pz1-"):
        return False
    return is_canonical_base64url_identifier(text[4:], 16)


# ---------------------------------------------------------------------------
# Allowlist
# ---------------------------------------------------------------------------


@dataclass
class AllowlistEntry:
    index: int
    path_glob: str
    rule: str
    match_glob: Optional[str]
    match_sha256: Optional[str]
    reason: str
    reviewer: str
    reviewed_at: str
    expires: Optional[str]


class AllowlistError(Exception):
    """The allowlist is not a valid reviewed-false-positive record."""


class Allowlist:
    """Reviewed false positives, each one a recorded decision.

    A finding is suppressed only when an entry names its path **and** its rule
    (or a ``match``/``matchSha256`` that identifies the exact hit), and an entry
    that suppresses nothing is reported stale, so the list cannot silently grow.
    An entry may not be unbounded: ``rule: "*"`` needs a match constraint.
    """

    def __init__(self, path: Optional[str], entries: Sequence[AllowlistEntry]):
        self.path = path
        self.entries = list(entries)
        self.used: List[int] = []

    def match(self, finding: Finding) -> Optional[AllowlistEntry]:
        today = datetime.date.today().isoformat()
        for entry in self.entries:
            if entry.expires and entry.expires < today:
                continue
            if entry.rule != "*" and entry.rule != finding.rule:
                continue
            if not self._path_matches(entry, finding):
                continue
            if entry.match_sha256 and entry.match_sha256 != finding.match_sha256:
                continue
            if entry.match_glob and not fnmatch.fnmatchcase(finding.matched, entry.match_glob):
                continue
            self.used.append(entry.index)
            return entry
        return None

    @staticmethod
    def _path_matches(entry: AllowlistEntry, finding: Finding) -> bool:
        pattern = entry.path_glob
        candidates = [finding.path, finding.root_relative_path]
        for candidate in candidates:
            if candidate and fnmatch.fnmatchcase(candidate, pattern):
                return True
        # A relative pattern also matches from any directory prefix, so a
        # checked-in allowlist survives being run from the repository root.
        if not pattern.startswith(("/", "*")):
            for candidate in candidates:
                if candidate and fnmatch.fnmatchcase(candidate, "*/" + pattern):
                    return True
        return False

    def stale_entries(self) -> List[AllowlistEntry]:
        used = set(self.used)
        return [entry for entry in self.entries if entry.index not in used]

    def expired_entries(self) -> List[AllowlistEntry]:
        today = datetime.date.today().isoformat()
        return [entry for entry in self.entries if entry.expires and entry.expires < today]


def _iso_date(value: Any, where: str) -> str:
    if not isinstance(value, str) or not value:
        raise AllowlistError("%s must be an ISO date string" % where)
    try:
        datetime.date.fromisoformat(value)
    except ValueError:
        raise AllowlistError("%s is not an ISO date: %r" % (where, value))
    return value


def load_allowlist(path: Path) -> Allowlist:
    """Parse and validate a reviewed-false-positive allowlist."""
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as error:
        raise AllowlistError("allowlist %s is unreadable: %s" % (path, error))
    try:
        document = json.loads(raw)
    except ValueError as error:
        raise AllowlistError("allowlist %s is not valid JSON: %s" % (path, error))
    if not isinstance(document, dict):
        raise AllowlistError("allowlist %s must be a JSON object" % path)
    if document.get("version") != 1:
        raise AllowlistError("allowlist %s must declare version 1" % path)
    _iso_date(document.get("reviewedAt"), "allowlist.reviewedAt")
    if not document.get("reviewer"):
        raise AllowlistError("allowlist %s must name a reviewer" % path)
    entries_raw = document.get("entries")
    if not isinstance(entries_raw, list) or not entries_raw:
        raise AllowlistError("allowlist %s must carry a non-empty entries list" % path)
    entries: List[AllowlistEntry] = []
    for index, item in enumerate(entries_raw):
        where = "allowlist.entries[%d]" % index
        if not isinstance(item, dict):
            raise AllowlistError("%s must be an object" % where)
        path_glob = item.get("path")
        if not isinstance(path_glob, str) or not path_glob.strip():
            raise AllowlistError("%s.path is required" % where)
        rule = item.get("rule")
        if not isinstance(rule, str) or not rule.strip():
            raise AllowlistError("%s.rule is required" % where)
        match_glob = item.get("match")
        if match_glob is not None and not isinstance(match_glob, str):
            raise AllowlistError("%s.match must be a string" % where)
        match_sha256 = item.get("matchSha256")
        if match_sha256 is not None:
            if not isinstance(match_sha256, str) or len(match_sha256) != 16:
                raise AllowlistError("%s.matchSha256 must be 16 hex characters" % where)
        if rule == "*" and (not match_glob or match_glob in ("", "*")) and not match_sha256:
            raise AllowlistError(
                "%s is unbounded: rule \"*\" requires a match or matchSha256 constraint "
                "that actually names the hit" % where
            )
        reason = item.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            raise AllowlistError(
                "%s.reason is required (a reviewed false positive states why)" % where
            )
        reviewer = item.get("reviewer")
        if not isinstance(reviewer, str) or not reviewer.strip():
            raise AllowlistError("%s.reviewer is required" % where)
        reviewed_at = _iso_date(item.get("reviewedAt"), "%s.reviewedAt" % where)
        expires = item.get("expires")
        if expires is not None:
            expires = _iso_date(expires, "%s.expires" % where)
        entries.append(
            AllowlistEntry(
                index=index,
                path_glob=path_glob.strip(),
                rule=rule.strip(),
                match_glob=match_glob,
                match_sha256=match_sha256,
                reason=reason.strip(),
                reviewer=reviewer.strip(),
                reviewed_at=reviewed_at,
                expires=expires,
            )
        )
    return Allowlist(str(path), entries)


# ---------------------------------------------------------------------------
# Scan result
# ---------------------------------------------------------------------------


@dataclass
class ScanResult:
    targets: List[Dict[str, str]] = field(default_factory=list)
    findings: List[Finding] = field(default_factory=list)
    allowlisted: List[Dict[str, Any]] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)
    coverage: List[str] = field(default_factory=list)
    files: int = 0
    bytes_scanned: int = 0
    skipped_files: int = 0
    truncated_files: int = 0
    allowlist_path: Optional[str] = None
    allowlist_entries: int = 0
    allowlist_used: int = 0
    allowlist_stale: List[int] = field(default_factory=list)
    allowlist_expired: List[int] = field(default_factory=list)
    allowlist_error: Optional[str] = None
    error: Optional[str] = None

    @property
    def result(self) -> str:
        if self.error or self.allowlist_error:
            return "error"
        return "findings" if self.findings else "clean"

    @property
    def exit_code(self) -> int:
        if self.error or self.allowlist_error:
            return EXIT_ERROR
        return EXIT_FINDINGS if self.findings else EXIT_CLEAN


# ---------------------------------------------------------------------------
# Scanner
# ---------------------------------------------------------------------------


DEFAULT_DENYLIST = Path(pwd.getpwuid(os.getuid()).pw_dir) / (".config/tic" + "-tools/privacy-denylist.txt")
# The public commit identities a public repository may carry, one
# "Name <email>" per line, kept with the private policy, outside any export.
DEFAULT_ALLOWED_IDENTITIES = DEFAULT_DENYLIST.with_name("public-git-identities.txt")
GITHUB_NOREPLY = re.compile(r"\d+\+[a-z0-9-]+@users\.noreply\.github\.com", re.I)

# Developer ID scope (owner decision 2026-11-02, same as snippet-bar 4d0445b):
# an individual Developer ID certificate must carry the account holder's legal
# name. In app bundles ONLY the CMS signature blob (code-signature slot
# 0x10000, the certificate chain) is blanked before scanning. Entitlements,
# requirements and the rest of every Mach-O are still scanned; anything that
# does not parse exactly as a Mach-O signature is scanned in full.
LC_CODE_SIGNATURE = 0x1D
CS_SUPERBLOB = 0xFADE0CC0
CS_CMS_BLOB = 0xFADE0B01
CS_SLOT_CMS = 0x10000


def _cms_ranges_in_slice(data: bytes, base: int, end: int) -> List[Tuple[int, int]]:
    if end - base < 32:
        return []
    magic = int.from_bytes(data[base:base + 4], "little")
    if magic == 0xFEEDFACF:
        header = 32
    elif magic == 0xFEEDFACE:
        header = 28
    else:
        return []
    ncmds = int.from_bytes(data[base + 16:base + 20], "little")
    offset = base + header
    for _ in range(min(ncmds, 4096)):
        if offset + 16 > end:
            return []
        cmd = int.from_bytes(data[offset:offset + 4], "little")
        size = int.from_bytes(data[offset + 4:offset + 8], "little")
        if size < 8:
            return []
        if cmd == LC_CODE_SIGNATURE:
            start = base + int.from_bytes(data[offset + 8:offset + 12], "little")
            length = int.from_bytes(data[offset + 12:offset + 16], "little")
            if start + 12 > end or start + length > end:
                return []
            if int.from_bytes(data[start:start + 4], "big") != CS_SUPERBLOB:
                return []
            count = int.from_bytes(data[start + 8:start + 12], "big")
            for index in range(min(count, 64)):
                entry = start + 12 + index * 8
                if entry + 8 > start + length:
                    return []
                slot = int.from_bytes(data[entry:entry + 4], "big")
                blob = start + int.from_bytes(data[entry + 4:entry + 8], "big")
                if slot != CS_SLOT_CMS:
                    continue
                if blob + 8 > start + length or int.from_bytes(data[blob:blob + 4], "big") != CS_CMS_BLOB:
                    return []
                blob_length = int.from_bytes(data[blob + 4:blob + 8], "big")
                if blob + blob_length > start + length:
                    return []
                return [(blob, blob + blob_length)]
            return []
        offset += size
    return []


def cms_signature_ranges(data: bytes) -> List[Tuple[int, int]]:
    """Byte ranges of Developer ID certificate blobs in a thin or universal Mach-O."""
    if data[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        wide = data[3] == 0xBF
        count = int.from_bytes(data[4:8], "big")
        if not 0 < count <= 16:
            return []
        ranges: List[Tuple[int, int]] = []
        step = 32 if wide else 20
        for index in range(count):
            entry = 8 + index * step
            if wide:
                start = int.from_bytes(data[entry + 8:entry + 16], "big")
                size = int.from_bytes(data[entry + 16:entry + 24], "big")
            else:
                start = int.from_bytes(data[entry + 8:entry + 12], "big")
                size = int.from_bytes(data[entry + 12:entry + 16], "big")
            if start + size > len(data):
                return []
            ranges += _cms_ranges_in_slice(data, start, start + size)
        return ranges
    return _cms_ranges_in_slice(data, 0, len(data))


def without_cms_signature(data: bytes) -> bytes:
    ranges = cms_signature_ranges(data)
    if not ranges:
        return data
    buffer = bytearray(data)
    for start, end in ranges:
        buffer[start:end] = b"\0" * (end - start)
    return bytes(buffer)
PERSONAL_EMAIL = re.compile(r"(?<![\w.+-])[\w.+-]+@[\w.-]+\.[a-z]{2,}(?![\w.-])", re.I)

# Mach-O email search (#132): machine code and hashes are byte noise that can
# spell an address-shaped run (`3` `@8h4.Ca` between two non-text bytes in a
# 1.5.20 build). In a Mach-O the address rule therefore reads only string
# data. A string run is a maximal run of text bytes (printable ASCII, tab, CR,
# LF, or a valid UTF-8 multibyte character). It counts when it lies inside a
# non-code, non-zerofill section (`__cstring`, `__const`, `__data`, ...): a
# counted or fixed-width constant such as `char address[17]` has no NUL and
# still lands there. Anywhere else (machine code, the code signature, a file
# the load commands do not describe) a run counts only when it ends at a NUL
# byte or the end of the file, the way compilers emit C, Objective-C and Swift
# string literals, or when it is long enough to be embedded text such as the
# entitlements XML. Code bytes rarely form even a short text run and
# essentially never a long one.
NATIVE_TEXT_RUN = re.compile(
    rb"(?:[\t\n\r\x20-\x7e]"
    rb"|[\xc2-\xdf][\x80-\xbf]"
    rb"|\xe0[\xa0-\xbf][\x80-\xbf]|[\xe1-\xec\xee\xef][\x80-\xbf]{2}|\xed[\x80-\x9f][\x80-\xbf]"
    rb"|\xf0[\x90-\xbf][\x80-\xbf]{2}|[\xf1-\xf3][\x80-\xbf]{3}|\xf4[\x80-\x8f][\x80-\xbf]{2})+"
)
NATIVE_LONG_TEXT_RUN_BYTES = 32


LC_SEGMENT = 0x1
LC_SEGMENT_64 = 0x19
SECTION_TYPE_MASK = 0xFF
SECTION_ZEROFILL_TYPES = (0x1, 0xC, 0x12)  # S_ZEROFILL, S_GB_ZEROFILL, S_THREAD_LOCAL_ZEROFILL
SECTION_CODE_ATTRIBUTES = 0x80000400  # S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS


def _data_section_ranges_in_slice(data: bytes, base: int, end: int) -> List[Tuple[int, int]]:
    """File ranges of the non-code, non-zerofill sections of one thin Mach-O slice."""
    if end - base < 28:
        return []
    magic = data[base:base + 4]
    if magic == b"\xcf\xfa\xed\xfe":
        header, segment_cmd, segment_size, section_size = 32, LC_SEGMENT_64, 72, 80
        size_at, offset_at, flags_at, width = 40, 48, 64, 8
    elif magic == b"\xce\xfa\xed\xfe":
        header, segment_cmd, segment_size, section_size = 28, LC_SEGMENT, 56, 68
        size_at, offset_at, flags_at, width = 36, 40, 56, 4
    else:
        return []
    ranges: List[Tuple[int, int]] = []
    ncmds = int.from_bytes(data[base + 16:base + 20], "little")
    offset = base + header
    for _ in range(min(ncmds, 4096)):
        if offset + 8 > end:
            break
        cmd = int.from_bytes(data[offset:offset + 4], "little")
        size = int.from_bytes(data[offset + 4:offset + 8], "little")
        if size < 8 or offset + size > end:
            break
        if cmd == segment_cmd and size >= segment_size:
            nsects = int.from_bytes(data[offset + segment_size - 8:offset + segment_size - 4], "little")
            for index in range(min(nsects, (size - segment_size) // section_size)):
                section = offset + segment_size + index * section_size
                length = int.from_bytes(data[section + size_at:section + size_at + width], "little")
                start = int.from_bytes(data[section + offset_at:section + offset_at + 4], "little")
                flags = int.from_bytes(data[section + flags_at:section + flags_at + 4], "little")
                if (length == 0 or start == 0 or flags & SECTION_CODE_ATTRIBUTES
                        or flags & SECTION_TYPE_MASK in SECTION_ZEROFILL_TYPES):
                    continue
                if base + start + length <= end:
                    ranges.append((base + start, base + start + length))
        offset += size
    return ranges


def native_data_section_ranges(data: bytes) -> List[Tuple[int, int]]:
    """Sorted, merged file ranges of data sections in a thin or universal Mach-O.

    Empty when the load commands do not parse; the caller then falls back to
    the terminated-or-long run rule for the whole file."""
    ranges: List[Tuple[int, int]] = []
    if data[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        wide = data[3] == 0xBF
        count = int.from_bytes(data[4:8], "big")
        step, width = (32, 8) if wide else (20, 4)
        if 0 < count <= 16 and 8 + count * step <= len(data):
            for index in range(count):
                entry = 8 + index * step
                start = int.from_bytes(data[entry + 8:entry + 8 + width], "big")
                size = int.from_bytes(data[entry + 8 + width:entry + 8 + 2 * width], "big")
                if start + size <= len(data):
                    ranges += _data_section_ranges_in_slice(data, start, start + size)
    else:
        ranges = _data_section_ranges_in_slice(data, 0, len(data))
    merged: List[Tuple[int, int]] = []
    for start, stop in sorted(ranges):
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], stop))
        else:
            merged.append((start, stop))
    return merged


def native_string_runs(data: bytes) -> Iterator[Tuple[int, str]]:
    """(offset, text) of each Mach-O string-data run that contains an ``@``."""
    spans: List[Tuple[int, int, bool]] = []
    position = 0
    for start, stop in native_data_section_ranges(data):
        if start > position:
            spans.append((position, start, False))
        spans.append((start, stop, True))
        position = stop
    if position < len(data):
        spans.append((position, len(data), False))
    for start, stop, in_data_section in spans:
        for run in NATIVE_TEXT_RUN.finditer(data, start, stop):
            chunk = run.group()
            if b"@" not in chunk:
                continue
            end = run.end()
            terminated = end == len(data) or data[end] == 0
            if in_data_section or terminated or len(chunk) >= NATIVE_LONG_TEXT_RUN_BYTES:
                yield run.start(), chunk.decode("utf-8")


def privacy_terms(path: Path) -> List[str]:
    return [line.strip() for line in path.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def identity_matches(text: str, terms: Sequence[str]) -> Iterator[Tuple[int, str]]:
    for number, term in enumerate(terms, 1):
        for match in re.finditer(r"(?<!\w)" + re.escape(term) + r"(?!\w)", text, re.I):
            yield number, match.group()


def is_license_text(path: str) -> bool:
    lower = path.lower()
    return ("licenses" in lower.split("/") or "third-party-notices" in lower
            or Path(lower).name in ("license", "licence")
            or "-license." in lower or "-ofl." in lower)


class IdentityListError(ValueError):
    pass


def allowed_identities(path: Path) -> Set[Tuple[str, str]]:
    """The explicit public identities: exact "Name <noreply address>" lines.
    A GitHub no-reply address alone is not proof that an identity is public."""
    allowed: Set[Tuple[str, str]] = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"(\S(?:.*\S)?) <([^<>\s]+)>", line)
        if not match or not GITHUB_NOREPLY.fullmatch(match.group(2)):
            raise IdentityListError("public Git identity list has a line that is not 'Name <GitHub no-reply address>'")
        allowed.add((match.group(1).lower(), match.group(2).lower()))
    return allowed


def metadata_findings(repo: Path, allowed: Set[Tuple[str, str]]) -> List[Tuple[str, str, str]]:
    output = subprocess.check_output(
        ["git", "-C", str(repo), "log", "--all", "--format=%H%x00%an%x00%ae%x00%cn%x00%ce%x00"],
        stderr=subprocess.DEVNULL).decode("utf-8", "replace")
    hits = []
    for record in output.strip("\n\0").split("\n"):
        fields = record.strip("\0").split("\0")
        if len(fields) != 5:
            continue
        sha, author, author_email, committer, committer_email = fields
        for role, name, email in (("author", author, author_email), ("committer", committer, committer_email)):
            # Only an explicitly listed identity passes: no name words, no
            # "any no-reply address", nothing about the owner hard-coded.
            if (name.lower(), email.lower()) not in allowed:
                hits.append((sha[:12], role, name + " <" + email + ">"))
    return hits


class Scanner:
    def __init__(
        self,
        kind: str = "auto",
        allowlist: Optional[Allowlist] = None,
        max_file_bytes: int = DEFAULT_MAX_FILE_BYTES,
        max_findings_per_file: int = DEFAULT_MAX_FINDINGS_PER_FILE,
        require_history_free: bool = False,
        fail_on_uninspectable: bool = False,
        word_rules: str = "auto",
        denylist: Sequence[str] = (),
    ):
        self.requested_kind = kind
        self.allowlist = allowlist
        self.max_file_bytes = max_file_bytes
        self.max_findings_per_file = max_findings_per_file
        self.require_history_free = require_history_free
        self.fail_on_uninspectable = fail_on_uninspectable
        self.word_rules = word_rules
        self.denylist = denylist
        self.result = ScanResult()
        self.result.allowlist_path = allowlist.path if allowlist else None
        self.result.allowlist_entries = len(allowlist.entries) if allowlist else 0
        self._raw: List[Finding] = []
        self._seen: Set[Tuple[str, str, str, int, str]] = set()
        self._per_file: Dict[str, int] = {}
        self._truncation_noted: Set[str] = set()
        self._cwd = Path.cwd()

    # -- path helpers ------------------------------------------------------

    def _relative(self, path: Path, root: Path, is_file_target: bool) -> Tuple[str, str]:
        resolved = path.resolve()
        try:
            cwd_relative = resolved.relative_to(self._cwd.resolve()).as_posix()
        except ValueError:
            cwd_relative = path.name if is_file_target else path.as_posix()
        if is_file_target:
            root_relative = path.name
        else:
            try:
                root_relative = resolved.relative_to(root.resolve()).as_posix()
            except ValueError:
                root_relative = path.name
        return cwd_relative, root_relative

    # -- emission ----------------------------------------------------------

    def add(
        self,
        kind: str,
        rule: str,
        pattern: str,
        matched: str,
        cwd_relative: str,
        root_relative: str,
        line: int = 0,
    ) -> None:
        emitted = self._per_file.get(cwd_relative, 0)
        if emitted >= self.max_findings_per_file:
            if cwd_relative not in self._truncation_noted:
                self._truncation_noted.add(cwd_relative)
                self.result.truncated_files += 1
                self.note("report capped at %d findings for %s" % (self.max_findings_per_file, cwd_relative))
            return
        finding = Finding(
            path=cwd_relative,
            root_relative_path=root_relative,
            kind=kind,
            rule=rule,
            pattern=pattern,
            line=line,
            matched=matched,
        )
        key = _dedupe_key(finding)
        if key in self._seen:
            return
        self._seen.add(key)
        self._per_file[cwd_relative] = emitted + 1
        self._raw.append(finding)

    def note(self, message: str) -> None:
        if message not in self.result.notes:
            self.result.notes.append(message)

    def cover(self, message: str) -> None:
        if message not in self.result.coverage:
            self.result.coverage.append(message)

    # -- entry point -------------------------------------------------------

    def scan(self, target: Path) -> None:
        if not target.exists():
            raise FileNotFoundError("target does not exist: %s" % target)
        if target.is_symlink():
            self.note("skipped symlink target %s" % target)
            if self.fail_on_uninspectable and self._directory_kind(target) == "bundle":
                self.add("bundle", UNINSPECTABLE_RULE, "symlink", target.name, str(target), target.name)
            return
        if target.is_dir():
            kind = self._directory_kind(target)
            self.result.targets.append({"path": str(target), "kind": kind})
            self._walk_directory(target, target, kind)
        else:
            kind = "fixtures" if self.requested_kind == "auto" else self.requested_kind
            self.result.targets.append({"path": str(target), "kind": kind})
            self._scan_file(target, target, kind, file_target=True)

    def _directory_kind(self, target: Path) -> str:
        if self.requested_kind != "auto":
            return self.requested_kind
        if target.name.endswith(".app") or (target / "Contents" / "Info.plist").exists():
            return "bundle"
        if target.name == "Resources" and target.parent.name == "Contents":
            return "bundle"
        return "release-tree"

    def _walk_directory(self, root: Path, directory: Path, kind: str) -> None:
        complete_bundle = kind == "bundle" and self.fail_on_uninspectable
        try:
            children = sorted(directory.iterdir(), key=lambda item: item.name)
        except OSError as error:
            self.note("unreadable directory %s: %s" % (directory, error))
            if complete_bundle:
                self.add(kind, UNINSPECTABLE_RULE, "unreadable_directory", directory.name,
                         *self._relative(directory, root, False))
            return
        for child in children:
            if child.is_symlink():
                self.note("skipped symlink %s" % child)
                self.result.skipped_files += 1
                if complete_bundle:
                    # Record the link itself. Never resolve it outside the bundle.
                    self.add(kind, UNINSPECTABLE_RULE, "symlink", child.name,
                             str(child), child.relative_to(root).as_posix())
                continue
            if child.is_dir():
                name = child.name
                cwd_relative, root_relative = self._relative(child, root, False)
                if name == PRIVATE_METADATA_DIRECTORY:
                    if self.require_history_free or complete_bundle:
                        self.add(kind, "forbidden_directory", "private_metadata", name,
                                 cwd_relative, root_relative, 0)
                    self.cover("not descended: %s (private metadata)" % cwd_relative)
                    continue
                if name in FORBIDDEN_DIRECTORY_NAMES:
                    self.add(kind, "forbidden_directory", "profile_directory", name,
                             cwd_relative, root_relative, 0)
                    self.cover("not descended: %s (private profile directory)" % cwd_relative)
                    continue
                if name in EXCLUDED_DIR_NAMES:
                    self.cover("not descended: %s (excluded directory)" % cwd_relative)
                    if complete_bundle:
                        self.add(kind, UNINSPECTABLE_RULE, "excluded_directory", name,
                                 cwd_relative, root_relative)
                    continue
                self._walk_directory(root, child, kind)
                continue
            if complete_bundle and not child.is_file():
                self.add(kind, UNINSPECTABLE_RULE, "non_regular_file", child.name,
                         *self._relative(child, root, False))
                continue
            self._scan_file(child, root, kind, file_target=False)

    # -- one file ----------------------------------------------------------

    def _scan_file(self, path: Path, root: Path, kind: str, file_target: bool) -> None:
        cwd_relative, root_relative = self._relative(path, root, file_target)
        name = path.name
        lower_name = name.lower()
        suffix = path.suffix.lower()
        if name in EXCLUDED_FILE_NAMES or suffix in EXCLUDED_FILE_SUFFIXES:
            self.result.skipped_files += 1
            if kind == "bundle" and self.fail_on_uninspectable:
                self.add(kind, UNINSPECTABLE_RULE, "excluded_file", name, cwd_relative, root_relative)
            return
        # Path-level rules.
        for number, matched in identity_matches(root_relative, self.denylist):
            self.add(kind, "private_identity_denylist", "denylist_term_%d" % number,
                     matched, cwd_relative, root_relative)
        for pattern_label, fragment in PATH_FRAGMENT_RULES:
            if fragment in root_relative.lower():
                self.add(kind, "forbidden_path_fragment", pattern_label, fragment,
                         cwd_relative, root_relative)
        if kind in ("release-tree", "bundle"):
            if name in FORBIDDEN_FILE_NAMES:
                self.add(kind, "forbidden_file_name", "credential_file_name", name,
                         cwd_relative, root_relative)
            if suffix in FORBIDDEN_FILE_SUFFIXES:
                self.add(kind, "forbidden_file_suffix", suffix.lstrip("."), suffix,
                         cwd_relative, root_relative)
        # Containers we cannot open are coverage gaps, not silent passes.
        if lower_name.endswith(UNINSPECTABLE_CONTAINER_SUFFIXES):
            self.cover("uninspectable container: %s" % cwd_relative)
            if self.fail_on_uninspectable:
                self.add(kind, UNINSPECTABLE_RULE, lower_name.rsplit(".", 1)[-1], name,
                         cwd_relative, root_relative)
            else:
                self.note("%s is a container this scanner cannot open; inspect its member list"
                          % cwd_relative)
            return
        try:
            size = path.stat().st_size
        except OSError as error:
            self.note("unreadable file %s: %s" % (cwd_relative, error))
            if self.fail_on_uninspectable:
                self.add(kind, UNINSPECTABLE_RULE, "unreadable_file", name,
                         cwd_relative, root_relative)
            self.result.skipped_files += 1
            return
        if size > self.max_file_bytes:
            self.cover("not read (over %d bytes): %s" % (self.max_file_bytes, cwd_relative))
            self.note("skipped oversize file %s (%d bytes)" % (cwd_relative, size))
            self.result.skipped_files += 1
            if self.fail_on_uninspectable:
                self.add(kind, UNINSPECTABLE_RULE, "oversize_file", name,
                         cwd_relative, root_relative)
            return
        if lower_name.endswith(INSPECTABLE_ARCHIVE_SUFFIXES):
            self._scan_archive(path, cwd_relative, root_relative, kind)
            self.result.files += 1
            return
        try:
            data = path.read_bytes()
        except OSError as error:
            self.note("unreadable file %s: %s" % (cwd_relative, error))
            if self.fail_on_uninspectable:
                self.add(kind, UNINSPECTABLE_RULE, "unreadable_file", name,
                         cwd_relative, root_relative)
            self.result.skipped_files += 1
            return
        if kind == "bundle":
            data = without_cms_signature(data)
        self.result.files += 1
        self.result.bytes_scanned += len(data)
        native = kind == "bundle" and data[:4] in MACHO_MAGICS
        email_rules = not is_license_text(root_relative)
        for lineno, raw in enumerate(data.decode("utf-8", "replace").splitlines(), 1):
            for number, matched in identity_matches(raw, self.denylist):
                self.add(kind, "private_identity_denylist", "denylist_term_%d" % number,
                         matched, cwd_relative, root_relative, lineno)
            if email_rules and not native:
                self._personal_emails(raw, kind, cwd_relative, root_relative, lineno)
        if email_rules and native:
            # Runs are in file order. Count each LF once even in a universal
            # binary with thousands of short strings containing an @.
            previous, line = 0, 1
            for offset, text in native_string_runs(data):
                line += data.count(b"\n", previous, offset)
                previous = offset
                self._personal_emails(text, kind, cwd_relative, root_relative, line)
        if native:
            self._scan_native_bytes(data, cwd_relative, root_relative, kind)
            return
        if suffix == ".plist":
            self._scan_plist(data, cwd_relative, root_relative, kind)
            return
        self._scan_bytes(data, cwd_relative, root_relative, kind, suffix)

    def _personal_emails(self, text: str, kind: str, cwd_relative: str, root_relative: str, lineno: int) -> None:
        """Report addresses in ``text``, which starts on line ``lineno``."""
        for match in PERSONAL_EMAIL.finditer(text):
            address = match.group().lower()
            domain = address.rsplit("@", 1)[-1]
            if domain not in ("example.com", "example.org", "example.net", "example.invalid", "example.test") and not address.endswith("@users.noreply.github.com"):
                self.add(kind, "personal_email", "non_noreply_email", match.group(),
                         cwd_relative, root_relative, lineno + text.count("\n", 0, match.start()))

    def _scan_native_bytes(self, data: bytes, cwd_relative: str, root_relative: str, kind: str) -> None:
        self.note("native code inspected: %s (%d bytes; concrete paths and credential payloads)"
                  % (cwd_relative, len(data)))
        for match in NATIVE_PRIVATE_PATH.finditer(data):
            self.add(kind, "absolute_path", "native_private_path",
                     match.group().decode("utf-8", "replace"), cwd_relative, root_relative)
        for label, prefix in CREDENTIAL_PREFIX_PATTERNS:
            pattern = re.compile(rb"(?<![A-Za-z0-9_])" + re.escape(prefix.encode())
                                 + rb"[A-Za-z0-9_./+=-]{8,}")
            for match in pattern.finditer(data):
                self.add(kind, "credential_shape", label,
                         match.group().decode("utf-8", "replace"), cwd_relative, root_relative)
        for label, pattern in CREDENTIAL_REGEX_PATTERNS:
            for match in pattern.finditer(data):
                self.add(kind, "credential_shape", label,
                         match.group().decode("utf-8", "replace"), cwd_relative, root_relative)
        lowered = data.lower()
        for label, token in PRIVATE_NAME_TOKENS:
            if token.encode().lower() in lowered:
                self.add(kind, "private_name", label, token, cwd_relative, root_relative)
        for label, token in BUNDLE_FORBIDDEN_STRINGS:
            if token.encode() in data:
                self.add(kind, BUNDLE_APPLICATION_GROUPS_RULE, label, token,
                         cwd_relative, root_relative)

    def _scan_plist(self, data: bytes, cwd_relative: str, root_relative: str, kind: str) -> None:
        try:
            document = plistlib.loads(data)
        except Exception:
            self._scan_bytes(data, cwd_relative, root_relative, kind, ".plist")
            return
        if isinstance(document, dict) and ATS_KEY in document:
            posture = "unknown"
            section = document.get(ATS_KEY)
            if isinstance(section, dict) and "NSAllowsArbitraryLoads" in section:
                posture = str(bool(section["NSAllowsArbitraryLoads"])).lower()
            self.note("ATS posture in %s: %s=%s" % (cwd_relative, ATS_KEY, posture))
        # Values only: an Info.plist key such as CFBundleName is Apple's own
        # vocabulary, not a document field this contract governs.
        self._walk_document(document, cwd_relative, root_relative, kind, keys=False, line_lookup=None)

    def _scan_bytes(self, data: bytes, cwd_relative: str, root_relative: str, kind: str, suffix: str) -> None:
        identity_rules = suffix in DOCUMENT_IDENTITY_SUFFIXES or (
            kind in ("bundle", "fixtures") and suffix in RENDERED_DOCUMENT_SUFFIXES
        )
        report_rules = kind == "fixtures" and suffix in RENDERED_DOCUMENT_SUFFIXES
        document_rules = self._document_rules_for(kind, suffix, data)
        parsed: Any = None
        if document_rules and suffix == ".json":
            try:
                parsed = json.loads(data.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                parsed = None
        # A JSON document that parsed is judged by the structured walk, which
        # knows each leaf's key (and therefore which keys may carry an opaque
        # identifier). Line-level shapes would only add key-blind noise.
        text_identity_rules = identity_rules and not (suffix == ".json" and parsed is not None)
        for offset, line_bytes in enumerate(data.split(b"\n")):
            lineno = offset + 1
            for rule, pattern_label, matched in self._byte_rules(line_bytes, kind, text_identity_rules):
                self.add(kind, rule, pattern_label, matched, cwd_relative, root_relative, lineno)
            if report_rules:
                for rule, pattern_label, matched in self._report_rules(line_bytes):
                    self.add(kind, rule, pattern_label, matched, cwd_relative, root_relative, lineno)
        if document_rules:
            self._scan_document(data, suffix, cwd_relative, root_relative, kind)

    def _document_rules_for(self, kind: str, suffix: str, data: bytes) -> bool:
        if kind == "fixtures":
            return suffix in FIXTURE_DOCUMENT_SUFFIXES
        if suffix not in GENERATED_DOCUMENT_SUFFIXES:
            return False
        if self.word_rules == "always":
            # `always` asks for the field-name rule everywhere, which means every
            # document-shaped file is parsed, not only the self-declaring ones.
            return True
        return self._declares_generated(data)

    @staticmethod
    def _declares_generated(data: bytes) -> bool:
        head = data[:4096].decode("utf-8", "replace")
        return any(('"%s"' % key) in head for key in GENERATED_DECLARATION_KEYS)

    def _word_rules_apply(self, kind: str, document: Any) -> bool:
        """Whether the forbidden field-name rule reaches this document."""
        mode = self.word_rules
        if mode == "never":
            return False
        if mode == "always":
            return True
        declared = isinstance(document, dict) and any(
            key in document for key in GENERATED_DECLARATION_KEYS
        )
        if declared:
            return True
        if mode == "declared":
            return False
        return kind == "fixtures"

    def _scan_document(self, data: bytes, suffix: str, cwd_relative: str, root_relative: str, kind: str) -> None:
        text = data.decode("utf-8", "replace")
        if suffix == ".json":
            try:
                document = json.loads(text)
            except ValueError:
                return
            self._walk_document(document, cwd_relative, root_relative, kind,
                                keys=self._word_rules_apply(kind, document),
                                line_lookup=lambda key, _text=text: _line_of(_text, key))
            return
        # `.jsonl` / `.ndjson` / `.log`: each line that carries an object is
        # screened as a document, so an embedded payload is judged by its own
        # keys. A log line may prefix the object with a timestamp, so the object
        # is taken from its first `{` to its last `}` rather than from position 0.
        for raw_line in text.splitlines():
            stripped = raw_line.strip()
            start, end = stripped.find("{"), stripped.rfind("}")
            if start < 0 or end <= start:
                continue
            try:
                document = json.loads(stripped[start:end + 1])
            except ValueError:
                continue
            self._walk_document(document, cwd_relative, root_relative, kind,
                                keys=self._word_rules_apply(kind, document),
                                line_lookup=lambda key, _text=text: _line_of(_text, key))

    # -- rules over one line of bytes --------------------------------------

    def _byte_rules(self, line: bytes, kind: str, identity_rules: bool) -> Iterator[Tuple[str, str, str]]:
        lowered = line.lower()
        for pattern_label, fragment in VALUE_FRAGMENTS:
            if lowered.find(fragment.encode("utf-8").lower()) >= 0:
                yield ("forbidden_value", pattern_label, fragment)
        for pattern_label, prefix in CREDENTIAL_PREFIX_PATTERNS:
            if line.find(prefix.encode("utf-8")) >= 0:
                yield ("credential_shape", pattern_label, prefix)
        for pattern_label, regex in CREDENTIAL_REGEX_PATTERNS:
            match = regex.search(line)
            if match:
                yield ("credential_shape", pattern_label, match.group(0).decode("utf-8", "replace"))
        for pattern_label, token in PRIVATE_NAME_TOKENS:
            if lowered.find(token.encode("utf-8").lower()) >= 0:
                yield ("private_name", pattern_label, token)
        if kind == "bundle":
            for pattern_label, literal in BUNDLE_FORBIDDEN_STRINGS:
                if line.find(literal.encode("utf-8")) >= 0:
                    yield (BUNDLE_APPLICATION_GROUPS_RULE, pattern_label, literal)
        if identity_rules:
            # One precedence chain, mirroring `FleetSyncPrivacy.looksLikeRawIdentifier`
            # and the `valueRule` order: a canonical 32-byte identifier is not
            # also reported as a long hex string.
            for match in IDENTIFIER_SHAPE.finditer(line):
                value = match.group(0).decode("utf-8", "replace")
                if is_canonical_base64url_identifier(value):
                    yield ("raw_identifier", "canonical_identifier_shape", value)
                    continue
                if is_uuid_shape(value):
                    yield ("raw_identifier", "uuid_shape", value)
                    continue
                if is_long_hex_shape(value):
                    yield ("raw_identifier", "long_hex_shape", value)
            for match in EMAIL_SHAPE.finditer(line):
                yield ("personal_identifier_shape", "email_shape",
                       match.group(0).decode("utf-8", "replace"))
            for match in PHONE_SHAPE.finditer(line):
                yield ("personal_identifier_shape", "phone_shape",
                       match.group(0).decode("utf-8", "replace"))

    @staticmethod
    def _report_rules(line: bytes) -> Iterator[Tuple[str, str, str]]:
        text = line.decode("utf-8", "replace")
        lowered = text.lower()
        for literal in REPORT_FIELD_LITERALS:
            if literal.lower() in lowered:
                yield ("report_forbidden_field", literal.strip('"'), literal)
        for fragment in REPORT_PATH_FRAGMENTS:
            if fragment.lower() in lowered:
                yield ("report_forbidden_path_fragment", fragment, fragment)

    # -- archive -----------------------------------------------------------

    def _scan_archive(self, path: Path, cwd_relative: str, root_relative: str, kind: str) -> None:
        members: List[str] = []
        try:
            if path.name.lower().endswith((".zip", ".jar", ".whl")):
                with zipfile.ZipFile(path) as archive:
                    for info in archive.infolist():
                        members.append(info.filename)
                        if info.is_dir() or info.file_size > self.max_file_bytes:
                            continue
                        member_suffix = Path(info.filename).suffix.lower()
                        if member_suffix in DOCUMENT_IDENTITY_SUFFIXES:
                            self._scan_bytes(
                                archive.read(info),
                                "%s!%s" % (cwd_relative, info.filename),
                                "%s!%s" % (root_relative, info.filename),
                                kind, member_suffix,
                            )
            else:
                with tarfile.open(path) as archive:
                    for info in archive.getmembers():
                        members.append(info.name)
                        if not info.isfile() or info.size > self.max_file_bytes:
                            continue
                        handle = archive.extractfile(info)
                        if handle is None:
                            continue
                        member_suffix = Path(info.name).suffix.lower()
                        if member_suffix in DOCUMENT_IDENTITY_SUFFIXES:
                            self._scan_bytes(
                                handle.read(),
                                "%s!%s" % (cwd_relative, info.name),
                                "%s!%s" % (root_relative, info.name),
                                kind, member_suffix,
                            )
        except (zipfile.BadZipFile, tarfile.TarError, OSError) as error:
            self.note("archive %s could not be opened: %s" % (cwd_relative, error))
            return
        for member in members:
            if member.startswith("/") or ".." in member.split("/"):
                self.add(kind, ARCHIVE_UNSAFE_MEMBER_RULE, "escaping_member", member,
                         cwd_relative, root_relative)
            for pattern_label, fragment in ARCHIVE_MEMBER_FRAGMENTS:
                if fragment in member:
                    self.add(kind, ARCHIVE_FORBIDDEN_MEMBER_RULE, pattern_label, fragment,
                             cwd_relative, root_relative)

    # -- document rules ----------------------------------------------------

    def _walk_document(
        self,
        document: Any,
        cwd_relative: str,
        root_relative: str,
        kind: str,
        keys: bool,
        line_lookup: Optional[Any],
    ) -> None:
        def lineno(key: str) -> int:
            return line_lookup(key) if line_lookup else 0

        stack: List[Tuple[str, Any]] = [("$", document)]
        while stack:
            node_path, value = stack.pop()
            if isinstance(value, dict):
                for key, child in value.items():
                    leaf_path = "%s.%s" % (node_path, key)
                    if keys:
                        for word in forbidden_words_of(key):
                            self.add(kind, "forbidden_word_%s" % word, "field_name", word,
                                     cwd_relative, root_relative, lineno(key))
                    if key in ("accountCorrelator", "accountFingerprint"):
                        rule = ("account_correlator_shape" if key == "accountCorrelator"
                                else "account_fingerprint_shape")
                        if not is_account_hex_shape(child if isinstance(child, str) else None):
                            self.add(kind, rule, key,
                                     child if isinstance(child, str) else str(child),
                                     cwd_relative, root_relative, lineno(key))
                    if key == "origin" and isinstance(child, str):
                        if not is_installation_pseudonym(child):
                            self.add(kind, "origin_not_a_pseudonym", "origin", child,
                                     cwd_relative, root_relative, lineno(key))
                    stack.append((leaf_path, child))
                continue
            if isinstance(value, list):
                for index, element in enumerate(value):
                    stack.append(("%s[%d]" % (node_path, index), element))
                continue
            if isinstance(value, str):
                leaf_key = node_path.split(".")[-1].split("[")[0]
                for rule, pattern_label, matched in self._document_value_rules(value, leaf_key):
                    self.add(kind, rule, pattern_label, matched, cwd_relative, root_relative,
                             lineno(leaf_key))
                continue

    def _document_value_rules(self, value: str, key: str) -> Iterator[Tuple[str, str, str]]:
        """`FleetSummaryPrivacy.walk` + `ReadOnlyQueryPrivacy.valueRule`, in the
        same order, so a document fails the rule the in-tree scan would pick."""
        lowered = value.lower()
        for pattern_label, fragment in VALUE_FRAGMENTS:
            if fragment.lower() in lowered:
                yield ("forbidden_value", pattern_label, fragment)
        if value.startswith("/") or ":\\" in value or "\\" in value:
            yield ("absolute_path",
                   "leading_slash" if value.startswith("/") else "windows_separator",
                   value)
        if len(value.encode("utf-8")) > MAXIMUM_STRING_VALUE_BYTES:
            yield ("oversize_value", "over_%d_bytes" % MAXIMUM_STRING_VALUE_BYTES, value)
        if is_jwt_shape(value):
            yield ("credential_shape", "jwt_shape", value)
        for pattern_label, prefix in CREDENTIAL_PREFIX_PATTERNS:
            if value.startswith(prefix):
                yield ("credential_shape", pattern_label, prefix)
        if value.startswith("-----BEGIN "):
            yield ("credential_shape", "pem_private_key_block", "-----BEGIN ")
        if is_email_shape(value):
            yield ("personal_identifier_shape", "email_shape", value)
        if is_phone_shape(value):
            yield ("personal_identifier_shape", "phone_shape", value)
        if key in RAW_IDENTIFIER_ALLOWED_KEYS or key in DIGEST_VALUED_KEYS:
            return
        if is_canonical_base64url_identifier(value):
            yield ("raw_identifier", "canonical_identifier_shape", value)
        elif is_uuid_shape(value):
            yield ("raw_identifier", "uuid_shape", value)
        elif is_long_hex_shape(value):
            yield ("raw_identifier", "long_hex_shape", value)

    # -- finish ------------------------------------------------------------

    def finish(self) -> ScanResult:
        allowlist = self.allowlist
        addressed: List[Finding] = []
        for finding in self._raw:
            entry = allowlist.match(finding) if allowlist else None
            if entry is None:
                addressed.append(finding)
                continue
            self.result.allowlisted.append(
                {
                    "finding": finding.as_json(),
                    "entry": entry.index,
                    "reason": entry.reason,
                    "reviewer": entry.reviewer,
                    "reviewedAt": entry.reviewed_at,
                }
            )
        if allowlist:
            self.result.allowlist_used = len(set(allowlist.used))
            for entry in allowlist.stale_entries():
                self.result.allowlist_stale.append(entry.index)
                addressed.append(self._allowlist_finding(STALE_ENTRY_RULE, entry))
            for entry in allowlist.expired_entries():
                self.result.allowlist_expired.append(entry.index)
                addressed.append(self._allowlist_finding(EXPIRED_ENTRY_RULE, entry))
        self.result.findings = sorted(addressed + self._error_findings(), key=Finding.sort_key)
        return self.result

    def _allowlist_reference(self) -> str:
        if not self.allowlist or not self.allowlist.path:
            return "<allowlist>"
        path = Path(self.allowlist.path)
        try:
            return path.resolve().relative_to(self._cwd.resolve()).as_posix()
        except ValueError:
            return str(path)

    def _allowlist_finding(self, rule: str, entry: AllowlistEntry) -> Finding:
        reference = self._allowlist_reference()
        return Finding(
            path=reference,
            root_relative_path=reference,
            kind="allowlist",
            rule=rule,
            pattern="entry_%d" % entry.index,
            line=0,
            matched=entry.path_glob,
        )

    def _error_findings(self) -> List[Finding]:
        out: List[Finding] = []
        for rule, pattern, message in (
            ("malformed_allowlist", "unusable_allowlist", self.result.allowlist_error),
            (SCAN_ERROR_RULE, "unusable_target", self.result.error),
        ):
            if not message:
                continue
            reference = self._allowlist_reference() if rule == "malformed_allowlist" else "<target>"
            out.append(
                Finding(
                    path=reference,
                    root_relative_path=reference,
                    kind="error",
                    rule=rule,
                    pattern=pattern,
                    line=0,
                    matched=message,
                )
            )
        return out


def _line_of(text: str, key: str) -> int:
    """Best-effort line number of a JSON key, for a report a human can follow."""
    needle = '"%s"' % key
    for index, line in enumerate(text.splitlines(), start=1):
        if needle in line:
            return index
    return 0


# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------


def result_to_json(result: ScanResult) -> Dict[str, Any]:
    return {
        "tool": SCANNER_NAME,
        "version": SCANNER_VERSION,
        "result": result.result,
        "exitCode": result.exit_code,
        "targets": result.targets,
        "counts": {
            "files": result.files,
            "bytes": result.bytes_scanned,
            "findings": len(result.findings),
            "allowlisted": len(result.allowlisted),
            "skippedFiles": result.skipped_files,
            "truncatedFiles": result.truncated_files,
        },
        "allowlist": {
            "path": result.allowlist_path,
            "entries": result.allowlist_entries,
            "used": result.allowlist_used,
            "stale": result.allowlist_stale,
            "expired": result.allowlist_expired,
            "error": result.allowlist_error,
        },
        "findings": [finding.as_json() for finding in result.findings],
        "allowlisted": result.allowlisted,
        "notes": result.notes,
        "coverage": result.coverage,
        "rules": sorted({finding.rule for finding in result.findings}),
    }


def print_human(result: ScanResult, stream: Any = None) -> None:
    stream = stream or sys.stdout
    targets = ", ".join("%s (%s)" % (item["path"], item["kind"]) for item in result.targets)
    print("%s: %d target(s): %s" % (SCANNER_NAME, len(result.targets), targets), file=stream)
    print("  %d file(s), %d byte(s), %d finding(s), %d allowlisted"
          % (result.files, result.bytes_scanned, len(result.findings), len(result.allowlisted)),
          file=stream)
    for finding in result.findings:
        location = "%s:%d" % (finding.path, finding.line) if finding.line else finding.path
        print("  FAIL %s  %s [%s] %s" % (location, finding.rule, finding.pattern, finding.masked),
              file=stream)
    for entry in result.allowlisted:
        finding = entry["finding"]
        location = ("%s:%d" % (finding["path"], finding["line"]) if finding["line"] else finding["path"])
        print("  allowlisted %s  %s [%s] (entry %d: %s)"
              % (location, finding["rule"], finding["pattern"], entry["entry"], entry["reason"]),
              file=stream)
    if result.allowlist_path:
        print("  allowlist %s: %d entr(ies), %d used, stale %s, expired %s"
              % (result.allowlist_path, result.allowlist_entries, result.allowlist_used,
                 result.allowlist_stale or "none", result.allowlist_expired or "none"),
              file=stream)
    if result.error:
        print("  ERROR %s" % result.error, file=stream)
    for note in result.notes:
        print("  note: %s" % note, file=stream)
    if result.coverage:
        print("  coverage: %d path(s) not read (see --json for the list)" % len(result.coverage),
              file=stream)
    print("RESULT: %s (exit %d)" % (result.result.upper(), result.exit_code), file=stream)


def print_rules(stream: Any = None) -> None:
    stream = stream or sys.stdout
    print("forbidden key words (union of FleetForbiddenFields.forbiddenWords,")
    print("FleetSummaryVocabulary.forbiddenWords and ReadOnlyQueryPrivacy.forbiddenWords;")
    print("matched word-exact after camelCase/separator splitting):")
    print("  " + ", ".join(sorted(FORBIDDEN_KEY_WORDS)))
    print("value fragments (FleetSyncPrivacy + FleetSummaryPrivacy):")
    print("  " + ", ".join("%s=%r" % item for item in VALUE_FRAGMENTS))
    print("credential prefixes:")
    print("  " + ", ".join("%s=%r" % item for item in CREDENTIAL_PREFIX_PATTERNS))
    print("credential regexes:")
    print("  " + ", ".join(label for label, _ in CREDENTIAL_REGEX_PATTERNS))
    print("private infrastructure names:")
    print("  " + ", ".join("%s=%r" % item for item in PRIVATE_NAME_TOKENS))
    print("bundle forbidden strings:")
    print("  " + ", ".join("%s=%r" % item for item in BUNDLE_FORBIDDEN_STRINGS))
    print("report literals (UsageReportRedaction.forbiddenFieldNames):")
    print("  " + ", ".join(REPORT_FIELD_LITERALS))
    print("report path fragments (UsageReportRedaction.forbiddenPathFragments):")
    print("  " + ", ".join(REPORT_PATH_FRAGMENTS))
    print("private_identity_denylist: numbered, word-bounded external terms in filenames and content")
    print("personal_email: non-noreply addresses outside license texts and reserved examples")
    print("git_metadata_identity: an author/committer of any local Git ref not in the public identity list")
    print("raw-identifier value rule applies to every leaf except:")
    print("  " + ", ".join(sorted(RAW_IDENTIFIER_ALLOWED_KEYS | DIGEST_VALUED_KEYS)))
    print("keys exempt from the word rule (compiled emittable fields):")
    print("  " + ", ".join(sorted(WORDS_EXEMPT_KEYS)))
    print("kinds: " + ", ".join(KINDS) + " (auto: *.app or a Contents/ directory is a bundle;"
          " a file is fixtures; any other directory is a release tree)")
    print("word-rule modes (--word-rules): " + ", ".join(WORD_RULES_MODES))
    print("exit codes: 0 clean, 1 findings, 2 configuration or input error")


# ---------------------------------------------------------------------------
# Self test
# ---------------------------------------------------------------------------

FIXTURE_ROOT = Path(__file__).resolve().parent / "tests" / "fixtures" / "release-privacy"


@dataclass(frozen=True)
class SelfTestCase:
    label: str
    target: str
    kind: str
    expected_exit: int
    required_rules: Tuple[str, ...] = ()
    allowlist: str = ""
    expected_allowlisted: int = 0


SELF_TEST_CASES: Tuple[SelfTestCase, ...] = (
    SelfTestCase("clean source tree", "clean/release-tree", "release-tree", EXIT_CLEAN),
    SelfTestCase(
        "dirty source tree", "dirty/release-tree", "release-tree", EXIT_FINDINGS,
        ("forbidden_value", "credential_shape", "private_name", "forbidden_file_name",
         "forbidden_directory"),
    ),
    SelfTestCase("clean bundle", "clean/Visualizer-bundle", "bundle", EXIT_CLEAN),
    SelfTestCase(
        "dirty bundle", "dirty/Visualizer-bundle", "bundle", EXIT_FINDINGS,
        ("bundle_application_groups", "forbidden_file_suffix", "credential_shape",
         "forbidden_value"),
    ),
    SelfTestCase("clean fixtures", "fixtures/clean", "fixtures", EXIT_CLEAN),
    SelfTestCase(
        "dirty fixtures", "fixtures/dirty", "fixtures", EXIT_FINDINGS,
        ("forbidden_word_prompt", "forbidden_word_cwd", "absolute_path", "oversize_value",
         "raw_identifier", "report_forbidden_field", "report_forbidden_path_fragment",
         "personal_identifier_shape", "account_correlator_shape"),
    ),
    SelfTestCase(
        "reviewed false positive", "fixtures/dirty/usage-report.md", "fixtures", EXIT_CLEAN,
        allowlist="allowlist/reviewed-false-positive.json", expected_allowlisted=7,
    ),
    SelfTestCase(
        "stale allowlist", "fixtures/dirty", "fixtures", EXIT_FINDINGS,
        ("stale_allowlist_entry",), allowlist="allowlist/stale.json",
    ),
    SelfTestCase(
        "malformed allowlist", "fixtures/dirty", "fixtures", EXIT_ERROR,
        ("malformed_allowlist",), allowlist="allowlist/malformed.json",
    ),
    SelfTestCase(
        "unbounded allowlist", "fixtures/dirty", "fixtures", EXIT_ERROR,
        ("malformed_allowlist",), allowlist="allowlist/unbounded.json",
    ),
)


def _run_cli(argv: Sequence[str]) -> Tuple[int, str, str]:
    """Run the CLI capturing stdout/stderr, returning (exit_code, stdout, stderr)."""
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = main(list(argv))
    return code, out.getvalue(), err.getvalue()


def run_self_test(as_json: bool = False) -> int:
    checks: List[Dict[str, Any]] = []
    failures: List[str] = []

    def check(label: str, condition: bool, detail: str = "") -> None:
        checks.append({"check": label, "ok": bool(condition), "detail": detail})
        if not condition:
            failures.append("%s%s" % (label, (": " + detail) if detail else ""))

    check("synthetic identity matches whole word only",
          list(identity_matches("ALEX EXAMPLE / NotAlex Exampleton", ["Alex Example"])) == [(1, "ALEX EXAMPLE")])
    with tempfile.TemporaryDirectory() as identity_dir:
        identity_list = Path(identity_dir) / "identities.txt"
        identity_list.write_text("# fixture\nPublic Bot <123+public-bot@users.noreply.github.com>\n", encoding="utf-8")
        check("public identity list is exact name and address",
              allowed_identities(identity_list) == {("public bot", "123+public-bot@users.noreply.github.com")})
        identity_list.write_text("Public Bot <public-bot@example.org>\n", encoding="utf-8")
        try:
            allowed_identities(identity_list)
            check("public identity list refuses a non-no-reply address", False)
        except IdentityListError:
            check("public identity list refuses a non-no-reply address", True)
    check("personal email differs from noreply",
          bool(PERSONAL_EMAIL.search("person@example.org")) and
          "person@example.org".lower().endswith("@users.noreply.github.com") is False)
    check("Mach-O byte noise is not string data",
          list(native_string_runs(b"\x15\xc3\x33" b"@8h4.Ca\xe9\x13")) == [])
    check("a Mach-O C string is string data",
          list(native_string_runs(b"\x15\xc3" + b"person@example.org\0")) == [(2, "person@example.org")])
    constant = (b"\xcf\xfa\xed\xfe" + b"\0" * 12 + (1).to_bytes(4, "little") + (152).to_bytes(4, "little")
                + b"\0" * 8 + (0x19).to_bytes(4, "little") + (152).to_bytes(4, "little") + b"\0" * 56
                + (1).to_bytes(4, "little") + b"\0" * 4 + b"__const".ljust(16, b"\0") + b"__TEXT".ljust(16, b"\0")
                + b"\0" * 8 + (19).to_bytes(8, "little") + (184).to_bytes(4, "little") + b"\0" * 28
                + b"person@" + b"example.org\xff")
    check("a fixed-width constant in a Mach-O data section is string data",
          list(native_string_runs(constant)) == [(184, "person@example.org")])
    check("upstream license text is separately classified", is_license_text("licenses/UPSTREAM.txt"))
    # Vocabulary invariants: the alignment with the in-tree rule, asserted.
    check("field_words splits camelCase", field_words("inputTokens") == ["input", "tokens"])
    check("inputTokens carries no forbidden word",
          not any(is_forbidden_word(word) for word in field_words("inputTokens")))
    check("a compound name matches before its words",
          field_words("machineName") == ["machine", "name"] and is_forbidden_word("machinename"))
    check("sessionId is forbidden", "sessionid" in FORBIDDEN_KEY_WORDS)
    check("apiKey is forbidden", "apikey" in FORBIDDEN_KEY_WORDS)
    check("folder is forbidden (read-only report surface)", "folder" in FORBIDDEN_KEY_WORDS)
    check("a canonical 32-byte base64url value is an identifier",
          is_canonical_base64url_identifier("A" * 43))
    check("a 16-byte pseudonym body is not a raw identifier",
          not is_canonical_base64url_identifier("A" * 22))
    check("a uuid shape is recognised", is_uuid_shape("1f0c9a7e-1111-2222-3333-444455556666"))
    check("twenty lowercase hex is an account shape", is_account_hex_shape("0123456789abcdef0123"))
    check("uppercase hex is not an account shape", not is_account_hex_shape("0123456789ABCDEF0123"))

    if not FIXTURE_ROOT.exists():
        check("self-test fixtures exist", False, "missing %s" % FIXTURE_ROOT)
    else:
        for case in SELF_TEST_CASES:
            argv = [str(FIXTURE_ROOT / case.target), "--kind", case.kind, "--json"]
            if case.allowlist:
                argv += ["--allowlist", str(FIXTURE_ROOT / case.allowlist)]
            code, out, err = _run_cli(argv)
            try:
                report = json.loads(out)
            except ValueError:
                check(case.label, False, "no JSON output (stderr: %s)" % err.strip()[:200])
                continue
            rules = {finding["rule"] for finding in report.get("findings", [])}
            check("%s exits %d" % (case.label, case.expected_exit),
                  code == case.expected_exit, "exit %d, rules %s" % (code, sorted(rules)))
            missing = [rule for rule in case.required_rules if rule not in rules]
            check("%s reports its rules" % case.label, not missing, "missing %s" % missing)
            if case.expected_allowlisted:
                check("%s suppresses %d reviewed finding(s)" % (case.label, case.expected_allowlisted),
                      report["counts"]["allowlisted"] >= case.expected_allowlisted,
                      "allowlisted %d" % report["counts"]["allowlisted"])

    code, out, _ = _run_cli([str(FIXTURE_ROOT / "clean/release-tree"), "--kind", "release-tree"])
    check("a clean tree in human mode exits 0", code == EXIT_CLEAN, "exit %d" % code)
    code, out, _ = _run_cli([str(FIXTURE_ROOT / "dirty/release-tree"), "--kind", "release-tree"])
    check("a dirty tree in human mode exits 1", code == EXIT_FINDINGS, "exit %d" % code)
    check("human output names the rule", "forbidden_value" in out, out[:200])
    code, _, _ = _run_cli(["--list-rules"])
    check("--list-rules exits 0", code == EXIT_CLEAN, "exit %d" % code)

    if as_json:
        print(json.dumps({"tool": SCANNER_NAME, "result": "self-test", "ok": not failures,
                          "checks": checks, "failures": failures}, indent=2, sort_keys=True))
    else:
        for entry in checks:
            if entry["ok"]:
                print("  ok   %s" % entry["check"])
            else:
                print("  FAIL %s — %s" % (entry["check"], entry["detail"]))
        print("SELF-TEST: %s (%d checks, %d failure(s))"
              % ("PASS" if not failures else "FAIL", len(checks), len(failures)))
    return EXIT_CLEAN if not failures else EXIT_FINDINGS


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog=SCANNER_NAME,
        description=(
            "Plan 13 release privacy scan: forbidden content in release trees, app bundles "
            "and generated payload/report/API/log fixtures. Exits 0 when nothing needs "
            "review, 1 on any finding, 2 when the scan cannot run as asked."
        ),
        epilog=(
            "allowlist file (JSON, version 1): {\"version\":1,\"reviewer\":\"...\","
            "\"reviewedAt\":\"YYYY-MM-DD\",\"entries\":[{\"path\":\"glob\",\"rule\":\"rule name\","
            "\"match\":\"glob over the matched text\",\"matchSha256\":\"16 hex\","
            "\"reason\":\"why this is a reviewed false positive\",\"reviewer\":\"...\","
            "\"reviewedAt\":\"YYYY-MM-DD\",\"expires\":\"YYYY-MM-DD\"}]}. Every entry needs a "
            "reason, a reviewer and a review date; rule \"*\" needs a match constraint; an "
            "entry that suppresses nothing is reported stale (exit 1) and an expired entry "
            "stops suppressing. Findings never print the offending value."
        ),
    )
    parser.add_argument("targets", nargs="*",
                        help="release tree, app bundle, or fixture file/directory")
    parser.add_argument("--kind", choices=KINDS, default="auto",
                        help="how to read the target (default: auto)")
    parser.add_argument("--json", action="store_true", help="emit one JSON report on stdout")
    parser.add_argument("--allowlist", metavar="PATH",
                        help="reviewed-false-positive allowlist (JSON)")
    parser.add_argument("--max-file-bytes", type=int, default=DEFAULT_MAX_FILE_BYTES,
                        help="files larger than this are not read (default: 8 MiB)")
    parser.add_argument("--max-findings-per-file", type=int, default=DEFAULT_MAX_FINDINGS_PER_FILE,
                        help="cap reported findings per file (default: 25)")
    parser.add_argument("--word-rules", choices=WORD_RULES_MODES, default="auto",
                        help="reach of the forbidden field-name rule: auto (fixtures kind, plus "
                             "self-declaring documents elsewhere), always, declared, never")
    parser.add_argument("--require-history-free", action="store_true",
                        help="a .git directory in the target is a finding (export check)")
    parser.add_argument("--fail-on-uninspectable", action="store_true",
                        help="unreadable/oversized files and unsupported containers are findings")
    parser.add_argument("--denylist", metavar="PATH", help="external private identity terms (also TIC_PRIVACY_DENYLIST)")
    parser.add_argument("--strict", action="store_true", help="require a readable nonempty private denylist")
    parser.add_argument("--git-metadata", action="store_true", help="audit all Git refs' author/committer identities only")
    parser.add_argument("--allowed-identities", metavar="PATH",
                        help="with --git-metadata: the only accepted 'Name <email>' identities "
                             "(also TIC_PUBLIC_GIT_IDENTITIES; default next to the denylist)")
    parser.add_argument("--list-rules", action="store_true", help="print the vocabulary and exit")
    parser.add_argument("--self-test", action="store_true",
                        help="run the scanner against its own checked-in fixtures and exit 0 "
                             "when they behave")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.list_rules:
        print_rules()
        return EXIT_CLEAN

    if args.self_test:
        return run_self_test(as_json=args.json)

    if not args.targets:
        parser.error("at least one TARGET is required (or use --self-test)")

    allowlist: Optional[Allowlist] = None
    allowlist_error: Optional[str] = None
    if args.allowlist:
        try:
            allowlist = load_allowlist(Path(args.allowlist))
        except AllowlistError as error:
            allowlist_error = str(error)

    terms: List[str] = []
    policy_path = Path(args.denylist or os.environ.get("TIC_PRIVACY_DENYLIST", str(DEFAULT_DENYLIST)))
    try:
        terms = privacy_terms(policy_path)
    except OSError:
        pass
    if not terms and (args.strict or not args.git_metadata):
        print("WARNING: external private identity denylist missing or empty", file=sys.stderr)

    scanner = Scanner(
        kind=args.kind,
        allowlist=allowlist,
        max_file_bytes=args.max_file_bytes,
        max_findings_per_file=args.max_findings_per_file,
        require_history_free=args.require_history_free,
        fail_on_uninspectable=args.fail_on_uninspectable,
        word_rules=args.word_rules,
        denylist=terms,
    )
    if args.strict and not terms:
        scanner.result.error = "external private identity denylist missing or empty"
    if args.git_metadata:
        allowed: Set[Tuple[str, str]] = set()
        identities_path = Path(args.allowed_identities or os.environ.get(
            "TIC_PUBLIC_GIT_IDENTITIES", str(DEFAULT_ALLOWED_IDENTITIES)))
        try:
            allowed = allowed_identities(identities_path)
        except OSError:
            pass
        except IdentityListError as error:
            scanner.result.error = str(error)
        if not allowed:
            # Fails closed either way: with nothing listed, every role is a finding.
            print("WARNING: public Git identity list missing or empty", file=sys.stderr)
            if args.strict or args.allowed_identities:
                scanner.result.error = scanner.result.error or "public Git identity list missing or empty"
        for target in args.targets:
            try:
                for sha, role, identity in metadata_findings(Path(target), allowed):
                    scanner.add("git-metadata", "git_metadata_identity", role, identity,
                                Path(target).name + "@" + sha, Path(target).name + "@" + sha)
            except (OSError, subprocess.CalledProcessError):
                scanner.result.error = "cannot read Git metadata"
        result = scanner.finish()
        if args.json:
            print(json.dumps(result_to_json(result), indent=2, sort_keys=True))
        else:
            print_human(result)
        return result.exit_code
    if allowlist_error:
        scanner.result.allowlist_path = args.allowlist
        scanner.result.allowlist_error = allowlist_error
    for target in args.targets:
        try:
            scanner.scan(Path(target))
        except FileNotFoundError as error:
            scanner.result.error = scanner.result.error or str(error)
        except OSError as error:
            scanner.result.error = scanner.result.error or "unreadable target %s: %s" % (target, error)
    result = scanner.finish()

    if args.json:
        print(json.dumps(result_to_json(result), indent=2, sort_keys=True))
    else:
        print_human(result)
    return result.exit_code


if __name__ == "__main__":
    sys.exit(main())
