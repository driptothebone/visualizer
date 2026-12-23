"""Developer ID signature scope: only the CMS certificate blob is exempt."""
import json
import pathlib
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCANNER = ROOT / "scripts/scan_release_privacy.py"
TERM = b"Fixturename"


def thin_macho(cms_payload, tail=b""):
    """Minimal 64-bit Mach-O: header, one LC_CODE_SIGNATURE, a superblob with a CMS blob."""
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 16, 0, 0)
    sig_offset = 32 + 16 + 16
    cms = struct.pack(">II", 0xFADE0B01, 8 + len(cms_payload)) + cms_payload
    superblob = struct.pack(">III", 0xFADE0CC0, 12 + 8 + len(cms), 1) + struct.pack(">II", 0x10000, 20) + cms
    command = struct.pack("<IIII", 0x1D, 16, sig_offset, len(superblob))
    return header + command + b"\0" * 16 + superblob + tail


def universal(*slices):
    out = struct.pack(">II", 0xCAFEBABE, len(slices))
    offset = 4096
    body = b""
    for data in slices:
        out += struct.pack(">IIIII", 0x0100000C, 0, offset + len(body), len(data), 0)
        body += data
    return out + b"\0" * (offset - len(out)) + body


class SignatureScopeTests(unittest.TestCase):
    def scan(self, binary, app_bundle, *extra):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            policy = tmp / "policy.txt"
            policy.write_bytes(TERM + b"\n")
            app = tmp / "Fixture.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Info.plist").write_text("<plist><dict/></plist>")
            (app / "Contents/MacOS/Fixture").write_bytes(binary)
            args = [sys.executable, "-I", str(SCANNER), "--strict", "--denylist", str(policy), "--word-rules", "never"]
            if app_bundle:
                args += ["--kind", "bundle"]
            return subprocess.run(args + [*extra, str(app)], capture_output=True, text=True)

    def check(self, binary, expect_clean):
        result = self.scan(binary, "--kind" in SCANNER.read_text())
        self.assertEqual(result.returncode, 0 if expect_clean else 1, result.stdout + result.stderr)
        self.assertNotIn(TERM.decode(), result.stdout + result.stderr)

    def test_name_only_in_certificate_blob_is_allowed(self):
        self.check(thin_macho(b"cert CN=" + TERM), expect_clean=True)

    def test_universal_binary_certificate_blobs_are_allowed(self):
        self.check(universal(thin_macho(b"CN=" + TERM), thin_macho(b"CN=" + TERM)), expect_clean=True)

    def test_name_outside_signature_still_fails(self):
        self.check(thin_macho(b"CN=" + TERM, tail=b" about " + TERM), expect_clean=False)

    def test_malformed_signature_is_scanned_in_full(self):
        broken = bytearray(thin_macho(b"CN=" + TERM))
        broken[64:68] = b"\0\0\0\0"  # corrupt the superblob magic
        self.check(bytes(broken), expect_clean=False)

    def test_non_macho_file_is_scanned_in_full(self):
        self.check(b"plain text " + TERM, expect_clean=False)

    def test_native_addresses_keep_their_file_lines_across_slices(self):
        address = b"fixture" + b"@" + b"sample.invalid"
        data = universal(thin_macho(b"CMS", b"\n\0one@2x\0\n\0" + address + b"\0"),
                         thin_macho(b"CMS", b"\n\n\0" + address + b"\0"))
        result = self.scan(data, True, "--json")
        self.assertEqual(result.returncode, 1, result.stderr)
        lines = [f["line"] for f in json.loads(result.stdout)["findings"] if f["rule"] == "personal_email"]
        self.assertEqual(sorted(lines), [1 + data.count(b"\n", 0, offset)
                                         for offset in (data.index(address), data.rindex(address))])


if __name__ == "__main__":
    unittest.main()
