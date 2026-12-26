"""Expose owned source literals for structural contracts after localization.

Translation content/arguments are validated by the native localization suite.
Only simple AppL10n.text wrappers are removed; the source's actions, guards,
accessibility identifiers, and interpolation remain available to these checks.
"""
import re
from pathlib import Path


def owned_swift_source(path: Path) -> str:
    return re.sub(
        r'AppL10n\.text\("[^"]+",\s*source:\s*("(?:[^"\\]|\\.)*")\)',
        r'\1',
        path.read_text(encoding="utf-8"),
    )
