#!/usr/bin/env python3
# Copyright (C) 2026 Ardhitama
# SPDX-License-Identifier: AGPL-3.0-only
# Additional terms for the SwiftFLAC name and icon: see NOTICE.
#
"""Writes SwiftFLAC's app icon (Resources/SwiftFLAC.icon) and renders its
high-resolution Light and Dark logos (assets/logo.png, assets/logo_dark.png)
using Xcode's Icon Composer CLI (ictool).

The mark is a four-pillar faceted harmonic waveform: four jewel-cut 45-degree
chamfered acoustic prisms in four tones of studio jade-emerald, lit from the
top left, each stroked in its own colour to close antialiasing seams, as
Liquid Glass layers over a light and a dark gradient.

The script is the source of truth: it overwrites the Icon Composer document
and exported logos, so change the constants here rather than the generated
files.
"""

import colorsys
import json
import math
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ICON = ROOT / "Resources" / "SwiftFLAC.icon"
LOGO_LIGHT = ROOT / "assets" / "logo.png"
LOGO_DARK = ROOT / "assets" / "logo_dark.png"

# Optical canvas centre on the 1024-unit Icon Composer canvas.
CENTRE = 512

# The tiles: white to #E6E8EC, and #23272E to #14161A (matching FanMac).
BACKGROUNDS = {
    "light": ("srgb:1.00000,1.00000,1.00000,1.00000", "srgb:0.90196,0.90980,0.92549,1.00000"),
    "dark": ("srgb:0.13725,0.15294,0.18039,1.00000", "srgb:0.07843,0.08627,0.10196,1.00000"),
}

# Four tones, lightest to darkest, around studio jade-emerald (162°–174°),
# shaded by the exact perceptual luminance-step rules of FanMac and Cleven's
# four-facet gem mark:
# - Neighbouring tones step apart in the gem's proportions, wider towards the
#   shadow; the dark appearance's set is lifted, with flatter steps.
# - The lightest dark-mode emerald keeps HSV saturation 0.58 so high-luminance
#   green stays rich jade rather than washing out to white-mint, while still
#   satisfying the >= 0.40 saturation floor.
# - Contrast anchors: lightest >= 1.7:1 against #E9EAEB (light tile);
#   darkest >= 3.0:1 against #262A31 (dark tile), luminance >= 0.073.
HUES = (163.0, 166.5, 170.0, 172.0)
GEM_DARKEST = 0.073
SHADING = {
    "light": ((1.45, 1.94, 2.33), (1.00, 0.85, 0.85, 0.90), 0.46, ("lightest", "#E9EAEB", 1.7)),
    "dark": ((1.40, 1.70, 2.11), (1.00, 0.85, 0.68, 0.84), 0.58, ("darkest", "#262A31", 3.0)),
}

# Maps the 824-unit macOS icon grid onto the 1024-unit canvas (matching FanMac).
LAYER_SCALE = 1.2427

# Four uniform-width 45-degree chamfered harmonic prisms spanning 490 x 500
# on the 824-unit grid (matching FanMac's 2 * 250 = 500 visual footprint).
HALF_WIDTH = 44
PILLARS = (
    # (x_offset, half_height, tone_index) — lit top-left to shadow bottom-right
    (-201, 136, 0),
    (-67, 250, 1),
    (67, 194, 2),
    (201, 118, 3),
)


def luminance(hex_colour):
    def linear(v):
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4
    r, g, b = (int(hex_colour[i:i + 2], 16) / 255 for i in (1, 3, 5))
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)


def contrast(a, b):
    la, lb = luminance(a), luminance(b)
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)


def hex_of(rgb):
    return "#%02X%02X%02X" % tuple(round(channel * 255) for channel in rgb)


def hsv_saturation(hex_colour):
    channels = [int(hex_colour[i:i + 2], 16) for i in (1, 3, 5)]
    return 1 - min(channels) / max(channels)


def tone(hue, saturation, target):
    """Find the colour at `hue` and HSL `saturation` whose relative luminance
    matches `target` by bisecting lightness."""
    def at(lightness):
        return hex_of(colorsys.hls_to_rgb(hue / 360, lightness, saturation))
    low, high = 0.0, 1.0
    for _ in range(40):
        middle = (low + high) / 2
        low, high = (middle, high) if luminance(at(middle)) < target else (low, middle)
    return min((at(low), at(high)), key=lambda c: abs(luminance(c) - target))


def tones(appearance):
    """Compute the four tones, lightest first, and verify contrast invariants."""
    steps, saturations, palest, (end, tile, ratio) = SHADING[appearance]
    lightest = luminance(hex_of(colorsys.hsv_to_rgb(HUES[0] / 360, palest, 1)))
    darkest = GEM_DARKEST
    if end == "lightest":
        lightest = min(lightest, (luminance(tile) + 0.05) / ratio - 0.05)
    else:
        darkest = max(darkest, ratio * (luminance(tile) + 0.05) - 0.05)
    span = math.log((lightest + 0.05) / (darkest + 0.05))
    power = span / sum(math.log(step) for step in steps)
    scaled = [step ** power for step in steps]
    levels = [lightest]
    for step in scaled:
        levels.append((levels[-1] + 0.05) / step - 0.05)
    colours = [tone(hue, saturation, level) for hue, saturation, level in zip(HUES, saturations, levels)]

    for (lighter, darker), step in zip(zip(colours, colours[1:]), scaled):
        assert abs(contrast(lighter, darker) - step) < 0.03, (appearance, lighter, darker, step)
    assert scaled == sorted(scaled), (appearance, scaled)
    assert hsv_saturation(colours[0]) >= palest - 0.01, (appearance, colours[0])
    assert luminance(colours[-1]) >= GEM_DARKEST - 0.002, (appearance, colours[-1])
    anchored = colours[0] if end == "lightest" else colours[-1]
    assert contrast(anchored, tile) >= ratio - 0.02, (appearance, anchored, tile, ratio)
    return colours


TONES = {appearance: tones(appearance) for appearance in SHADING}


def pillar_points(cx, half_w, half_h):
    """Hexagonal harmonic prism with exact 45-degree chamfered tips."""
    bevel = half_w
    pts = [
        (cx, -half_h),
        (cx + half_w, -half_h + bevel),
        (cx + half_w, half_h - bevel),
        (cx, half_h),
        (cx - half_w, half_h - bevel),
        (cx - half_w, -half_h + bevel),
    ]
    return [(CENTRE + x, CENTRE + y) for x, y in pts]


def path_data(points):
    return " ".join(f"{'M' if i == 0 else 'L'}{x:.1f} {y:.1f}" for i, (x, y) in enumerate(points)) + " Z"


def facet_svg(number, points, colour):
    label = f"SwiftFLAC facet {number}"
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024.00 1024.00" width="1024.00" height="1024.00" '
        f'role="img" aria-label="{label}"><title>{label}</title>'
        f'<path d="{path_data(points)}" fill="{colour}" stroke="{colour}" stroke-width="1.5" stroke-linejoin="round"/></svg>\n'
    )


def gradient(top, bottom):
    return {
        "linear-gradient": [top, bottom],
        "orientation": {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 1}},
    }


def layer(number):
    return {
        "glass": True,
        "image-name-specializations": [
            {"value": f"facet-{number}.svg"},
            {"appearance": "dark", "value": f"facet-{number}-dark.svg"},
        ],
        "name": f"facet-{number}",
        "position": {"scale": LAYER_SCALE, "translation-in-points": [0, 0]},
    }


def write_icon():
    assets = ICON / "Assets"
    assets.mkdir(parents=True, exist_ok=True)
    for index, (cx, half_h, tone_index) in enumerate(PILLARS):
        number = index + 1
        points = pillar_points(cx, HALF_WIDTH, half_h)
        (assets / f"facet-{number}.svg").write_text(
            facet_svg(number, points, TONES["light"][tone_index]), encoding="utf-8"
        )
        (assets / f"facet-{number}-dark.svg").write_text(
            facet_svg(number, points, TONES["dark"][tone_index]), encoding="utf-8"
        )

    document = {
        "fill-specializations": [
            {"value": gradient(*BACKGROUNDS["light"])},
            {"appearance": "dark", "value": gradient(*BACKGROUNDS["dark"])},
        ],
        "groups": [
            {
                "layers": [layer(number) for number in range(1, len(PILLARS) + 1)],
                "shadow": {"kind": "neutral", "opacity": 0.5},
                "specular": True,
                "translucency": {"enabled": False, "value": 0.3},
            }
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }
    (ICON / "icon.json").write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")


def write_logos():
    developer = subprocess.run(["xcode-select", "-p"], check=True, capture_output=True, text=True).stdout.strip()
    ictool = Path(developer).parent / "Applications/Icon Composer.app/Contents/Executables/ictool"
    LOGO_LIGHT.parent.mkdir(parents=True, exist_ok=True)
    for rendition, output in (("Default", LOGO_LIGHT), ("Dark", LOGO_DARK)):
        subprocess.run(
            [
                str(ictool), str(ICON),
                "--export-image",
                "--output-file", str(output),
                "--platform", "macOS",
                "--rendition", rendition,
                "--width", "512",
                "--height", "512",
                "--scale", "1",
            ],
            check=True,
            capture_output=True,
        )


if __name__ == "__main__":
    write_icon()
    write_logos()
    for path in (ICON, LOGO_LIGHT, LOGO_DARK):
        print(f"Wrote {path.relative_to(ROOT)}")
