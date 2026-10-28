#!/usr/bin/env python3
"""Check WorkSlop/Localizable.xcstrings against the Swift sources (root-fix #9).

Modes:
  check  (default)  Report: per-locale key counts, keys missing a locale
                   value, format-shape mismatches (%lld vs %@, etc.),
                   token-preservation failures, and naive orphans
                   (keys with no exact string literal in any Swift file).
  prune              Delete exactly the keys in PRUNE_ALLOWLIST, after
                   re-verifying each one has no exact quoted literal in
                   any Swift file. Refuses to run if any allowlisted
                   key IS quoted literally in source.

Naive orphans OVER-report: keys built by concatenation (e.g. the
WillEncrypt paragraph) or by interpolation never appear as one
literal, so an orphan here is a candidate, not proof of death.
Pruning therefore uses only the explicit allowlist below: keys from
root-audit D.8 whose death was verified by distinctive-substring
grep on the phase3f tree, plus two exact-key near-misses (a live
sentence that differs by one word, and a live key that is longer).
Single-word keys are never pruned: a dynamic value could produce
them, and the audit marks them lower-confidence.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
XCSTRINGS = ROOT / "WorkSlop" / "Localizable.xcstrings"
TOKENS = ["RemoveItemsNotRestored", "LocalDevVPN", "disabled.plist"]

# Exact current-tree keys, verified dead 2026-10-28 (see REPORT.md).
# The Find My entry: the live sentence uses a comma, not "and".
# The Skin entry: the live key is longer (cache-invalidation variant);
# this one carries a trailing space and is never looked up.
PRUNE_ALLOWLIST = [
    "This device runs iOS %lld: full backup → modify → restore, then restart.",
    "Add app icon",
    "App color",
    "Pick an image, fill the app name and its bundle ID (for example com.apple.mobilesafari). Staged icons are written as Home Screen web clips by the same restore payload as the desktop icon themes.",
    "A bundle ID is required before this icon can be staged. The app name may stay empty (hidden label, like desktop).",
    "Import image (JPEG / PNG / RAW)",
    "Your Icons",
    "Official iOS 18 icon pack by catwithabaloon (v2.0), shipped byte-identical from WorkSlop Desktop v15.",
    "Up to 5 files ride one apply (desktop cap).",
    "Import pairing file (.plist)",
    "Only a .plist pairing file is accepted - nothing was saved.",
    "That file is not a readable pairing record (.plist) - nothing was saved.",
    "The file could not be read - nothing was saved.",
    "Could not delete the pairing file: %@",
    "Could not save the pairing file: %@",
    "Import Template file (.batter)",
    "Templates (.batter)",
    "Nothing imported. Templates install and manage delivered PosterBoard content the desktop way.",
    "Template packages manage delivered PosterBoard content. (The database/Configurations side exists on desktop and is not offered on mobile.)",
    "Apply (%lld tweaks)",
    "Stalled in %@: no progress for 10 minutes. Aborting rather than hanging forever.",
    "No tweaks staged. Stage at least one tweak before running the restore method.",
    "Restore cancelled by the user.",
    "A restore already in flight is never interrupted - cancel only takes effect between phases.",
    "A restore run is already in flight. Wait for it to finish or cancel it first — runs are never stacked.",
    "Cancel (between phases only)",
    "Could not read this device's iOS version - refusing to guess.",
    'Devices below iOS 16.0 or above iOS 27 get an "iOS version not supported" notice instead of this app.',
    "The device confirmed the restore. Reboot from Settings → General → Shut Down, then verify the tweaks.",
    "Find My is OFF on this iPhone",
    "Find My must be OFF before an apply and back ON afterwards - same rule as the desktop.",
    "Partial restore on iOS 26, Full backup → modify → restore on iOS 27 - the same split as desktop.",
    "iOS 26 and below: Partial restore (sparse restore, no wipe). iOS 27: Full backup → modify → restore with all data - the WorkSlop Desktop method.",
    "Target: Library/SpringBoard/statusBarOverrides - a fixed 3,944-byte struct, not a plist (firmware-audited on iOS 26.6.1). The full-bars look without a SIM is visual only; it does not restore cellular service.",
    "Values stage here exactly like the desktop page. The struct is built from the device's captured base during the restore session.",
    "Backup password (only if the backup is encrypted)",
    "Status Bar details",
    "Free. Creates its own local VPN profile for the same kind of loopback tunnel.",
    "The official WireGuard app (free). With a loopback configuration it opens the tunnel WorkSlop detects - the standard choice.",
    "Read the full license (GPL-3.0)",
    "Skin flashed to %@. Force-close Wallet to see it. ",
]

SPEC = re.compile(r"%(\d+\$)?[@dluofegxcs]")

def load():
    return json.loads(XCSTRINGS.read_text())

def swift_files():
    return sorted((ROOT / "WorkSlop").rglob("*.swift"))

def quoted_literal(key):
    esc = key.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
    return '"' + esc + '"'

def check():
    data = load()
    strings = data["strings"]
    locales = sorted({loc for v in strings.values() for loc in v.get("localizations", {})})
    print(f"keys: {len(strings)}  locales: {locales}")
    missing, shape_bad, token_bad = [], [], []
    for key, entry in strings.items():
        locs = entry.get("localizations", {})
        src = entry.get("localizations", {}).get("en", {}).get("stringUnit", {}).get("value")
        src_specs = set(SPEC.findall(src)) if src else set()
        for loc in locales:
            unit = locs.get(loc, {}).get("stringUnit", {})
            if "value" not in unit:
                missing.append((key, loc))
                continue
            val = unit["value"]
            if set(SPEC.findall(val)) != src_specs:
                shape_bad.append((key, loc, src, val))
            for tok in TOKENS:
                if tok in key and tok not in val:
                    token_bad.append((key, loc, tok))
    print(f"missing locale values: {len(missing)}")
    for k, loc in missing[:20]:
        print(f"  MISSING {loc}: {k!r}")
    print(f"format-shape mismatches: {len(shape_bad)}")
    for k, loc, src, val in shape_bad[:20]:
        print(f"  SHAPE {loc}: {k!r} en={src!r} {loc}={val!r}")
    print(f"token-preservation failures: {len(token_bad)}")
    for k, loc, tok in token_bad[:20]:
        print(f"  TOKEN {loc} missing {tok}: {k!r}")
    literals = set()
    for f in swift_files():
        src = f.read_text(encoding="utf-8", errors="replace")
        for m in re.finditer(r'"((?:[^"\\]|\\.)*)"', src):
            s = m.group(1).replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")
            literals.add(s)
    orphans = [k for k in strings if k not in literals]
    print(f"naive orphans (candidate only, see header): {len(orphans)}")
    return 0

def prune():
    # Surgical text deletion, NOT a json round-trip: re-serializing
    # the catalog rewrites every non-ASCII value's escaping and
    # turns a 41-key deletion into a whole-file diff. Each key
    # block is 4-space indented and ends at the first `    },`
    # (or `    }` for the file's last key) after its header line.
    data = load()
    strings = data["strings"]
    files = swift_files()
    for key in PRUNE_ALLOWLIST:
        assert key in strings, f"allowlisted key missing from catalog: {key!r}"
        q = quoted_literal(key)
        hits = [str(f) for f in files if q in f.read_text(encoding="utf-8", errors="replace")]
        assert not hits, f"allowlisted key IS a literal in source: {key!r} in {hits}"
    lines = XCSTRINGS.read_text().splitlines(keepends=True)
    spans = []
    for key in PRUNE_ALLOWLIST:
        header = None
        for ascii_flag in (False, True):
            pat = "    " + json.dumps(key, ensure_ascii=ascii_flag) + ": {"
            for i, ln in enumerate(lines):
                if ln.rstrip("\n") == pat:
                    header = i
                    break
            if header is not None:
                break
        assert header is not None, f"block not found: {key!r}"
        j = header + 1
        while lines[j].rstrip("\n") not in ("    },", "    }"):
            j += 1
        spans.append((header, j))
    for i, j in sorted(spans, reverse=True):
        del lines[i:j + 1]
    XCSTRINGS.write_text("".join(lines))
    after = load()
    assert set(after["strings"]) == set(strings) - set(PRUNE_ALLOWLIST)
    assert all(after["strings"][k] == strings[k] for k in after["strings"])
    print(f"pruned {len(PRUNE_ALLOWLIST)} keys; {len(after['strings'])} remain")
    return 0

if __name__ == "__main__":
    sys.exit(prune() if len(sys.argv) > 1 and sys.argv[1] == "prune" else check())
