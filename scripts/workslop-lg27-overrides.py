#!/usr/bin/env python3
"""Re-apply the WorkSlop step-2 (Liquid Glass iOS 27) overrides on top of
`WorkSlop/Backend/TweakCatalog.swift`.

WHY THIS SCRIPT EXISTS
----------------------
`TweakCatalog.swift` is a GENERATED file: its header says it is emitted
from an external registry by a generator script. That generator script is
NOT in this checkout (no `scripts/gen-tweaks-from-goldennugget.py` here),
so "fix it at the generator" is not an available move — and any future
regenerate would silently wipe hand edits made to the generated file
(the step-2 catalog changes were previously lost exactly this way: a
one-line ungating with no record of it).

This script is the in-repo record of those overrides. It is the ONLY
place the step-2 catalog decisions live in executable form:

  * `ForceSolariumFallback` MUST stay ungated (maxVersion nil). A
    regenerate that re-imposes a 26.99 cap is a hard failure, not a
    silent change: the script exits non-zero naming the spec.
  * `UISolariumFallback`, `DisableSolariumSwiftUI`, `SolariumCornerRadius`
    are capped at 26.99, so no path (menu, compiler, preset import) can
    stage them on iOS 27. Their detail strings record why.
  * `ForceSolariumFallback`, `ForceSolariumIntelligence` and
    `ForceEnhancedSpeculars` carry honest per-component detail text:
    reader-verified is not device-proven, and the fallback is not a
    system-wide Liquid Glass off switch.

WHAT IT DOES NOT COVER
----------------------
Only `TweakCatalog.swift` is generated. The step-2 menu code
(`Feature.swift` 27 set, `BackendAdapter.swift` mapping,
`AllTweaksView.swift` 27 branch, `TweakComponents.swift` caption) is
hand-written app code: a regenerate does not touch it, so it needs no
override script.

USAGE
-----
After ANY regenerate of `TweakCatalog.swift`, run from the repo root::

    python3 scripts/workslop-lg27-overrides.py

It is idempotent: running it twice changes nothing the second time.
To verify a checkout without writing anything::

    python3 scripts/workslop-lg27-overrides.py --check

`--check` exits 0 only when every override is already present (and the
fallback is still ungated); otherwise it lists the drift and exits 1.
That is the guard to run before any commit that touches the catalog.
"""

import re
import sys
from pathlib import Path

CATALOG = Path(__file__).resolve().parent.parent / "WorkSlop" / "Backend" / "TweakCatalog.swift"

# spec id -> {detail, maxVersion}: maxVersion None means "must be nil
# (assert ungated, do not write a cap)"; a string means "must equal it".
OVERRIDES = {
    "ForceSolariumFallback": {
        "maxVersion": None,
        "detail": "Requests the DesignLibrary legacy material spec for the "
        "components that honour it. This is a per-component fallback, "
        "not a system-wide Liquid Glass off switch: Control Center "
        "does not necessarily follow it. Not device-proven on iOS 27.",
    },
    "ForceSolariumIntelligence": {
        "detail": "Forces the experimental Solarium 'Intelligence' rendering "
        "features (adaptive, machine-driven effects). New in iOS 27: "
        "the key sits in the DesignLibrary recipe table, but its "
        "visible effect is not device-proven on iOS 27.",
    },
    "ForceEnhancedSpeculars": {
        "detail": "Enables the enhanced specular (highlight and reflection) "
        "rendering pass. New in iOS 27: the key sits in the "
        "DesignLibrary recipe table, but its visible effect is not "
        "device-proven on iOS 27.",
    },
    "UISolariumFallback": {
        "maxVersion": "26.99",
        "detail": "Retired from iOS 27: the key has no proven reader in the "
        "iOS 27 firmware (no reader sites in either version), while "
        "the DesignLibrary fallback key is the reader-verified one. "
        "Kept capped at iOS 26.99 so no 27 device can stage it.",
    },
    "DisableSolariumSwiftUI": {
        "maxVersion": "26.99",
        "detail": "Asks SwiftUI to skip Solarium (Liquid Glass) rendering. "
        "Not offered on iOS 27: the key has no standalone hit in "
        "the iOS 27 firmware.",
    },
    "SolariumCornerRadius": {
        "maxVersion": "26.99",
        "detail": "Writes SolariumCornerRadius 0 with its companion "
        "SolariumInsetsAndCornerRadiusEnabled flag, so glass corners "
        "render square. Not offered on iOS 27: SolariumCornerRadius "
        "has no standalone defaults token in the iOS 27 firmware "
        "(only a fragment inside an accessor name).",
    },
}


def spec_block(text: str, spec_id: str) -> tuple[str, int, int]:
    """Return (block, start, end) for one TweakSpec block, or fail loudly."""
    pattern = re.compile(
        r"        TweakSpec\(\n            id: \"%s\",.*?\n        \),"
        % re.escape(spec_id),
        re.S,
    )
    match = pattern.search(text)
    if match is None:
        raise SystemExit(
            f"OVERRIDE FAILED: spec {spec_id!r} block not found in "
            f"{CATALOG} — the generated file was restructured. Do NOT "
            "commit a regenerated catalog until this script is updated "
            "to match the new shape."
        )
    return match.group(0), match.start(), match.end()


def apply_overrides(text: str) -> tuple[str, list[str]]:
    """Apply every override; return (new text, list of changes made)."""
    changes: list[str] = []
    for spec_id, want in OVERRIDES.items():
        block, start, end = spec_block(text, spec_id)
        new_block = block
        if "maxVersion" in want:
            current = re.search(r'maxVersion: (nil|"[^"]*")', block)
            assert current is not None, spec_id
            if want["maxVersion"] is None:
                # Ungated is a requirement, not a default: a regenerate
                # that caps the fallback must fail here, loudly.
                if current.group(1) != "nil":
                    raise SystemExit(
                        f"OVERRIDE FAILED: {spec_id} is capped at "
                        f"{current.group(1)} — the step-2 ungating was "
                        "lost. Refusing to silently re-cap or un-cap; "
                        "resolve the cap decision explicitly, then "
                        "re-run."
                    )
            else:
                new_block = re.sub(
                    r'maxVersion: (nil|"[^"]*")',
                    f'maxVersion: "{want["maxVersion"]}"',
                    new_block,
                    count=1,
                )
        if "detail" in want:
            new_block = re.sub(
                r'detail: "[^"]*"',
                'detail: "%s"' % want["detail"].replace("\\", "\\\\"),
                new_block,
                count=1,
            )
        if new_block != block:
            changes.append(spec_id)
            text = text[:start] + new_block + text[end:]
    return text, changes


def main(argv: list[str]) -> int:
    check_only = "--check" in argv
    text = CATALOG.read_text()
    new_text, changes = apply_overrides(text)
    if check_only:
        if changes:
            print("DRIFT: catalog is missing step-2 overrides for: "
                  + ", ".join(changes))
            print("Run without --check to apply them, then commit.")
            return 1
        print("OK: all step-2 catalog overrides present.")
        return 0
    if not changes:
        print("OK: overrides already present, nothing changed.")
        return 0
    CATALOG.write_text(new_text)
    print("Applied step-2 overrides to: " + ", ".join(changes))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
