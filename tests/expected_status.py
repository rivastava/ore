"""Expected process exit status metadata for tests/cases/<name>.ore.

A case may declare its expected process exit status in
tests/cases/<name>.status: one decimal integer in 0..255 (surrounding
whitespace ignored, leading zeros normalized). Absence means status 0.
Malformed metadata is a harness error, never a silent fallback to 0.

The general runner (ore/test.sh) reads the same files in shell; this module
lets the Python differential harnesses enforce the identical convention.
"""
from pathlib import Path

CASES_DIR = Path(__file__).resolve().parent / "cases"


class StatusMetadataError(ValueError):
    """Raised when a tests/cases/<name>.status file is malformed."""


def expected_status(name, cases_dir=None):
    """Return the declared exit status for case `name` (default 0)."""
    base = Path(cases_dir) if cases_dir is not None else CASES_DIR
    path = base / (name + ".status")
    if not path.is_file():
        return 0
    raw = path.read_text().strip()
    if not raw or not raw.isascii() or not raw.isdigit():
        raise StatusMetadataError(
            "invalid expected-status metadata (not a decimal integer): %s" % path)
    value = int(raw, 10)
    if value < 0 or value > 255:
        raise StatusMetadataError(
            "expected-status metadata outside 0..255: %s" % path)
    return value
