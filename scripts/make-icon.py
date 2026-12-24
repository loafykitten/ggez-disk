"""Draws the app icon's layers: a sunburst chart, like the one in the app.

Writes App/AppIcon.icon, the layered format that macOS 26 lights and shades itself.
"""

import json
import math
import os

OUT = "App/AppIcon.icon"
SIZE = 1024
C = SIZE / 2


def point(r, turn):
    a = turn * 2 * math.pi - math.pi / 2
    return C + r * math.cos(a), C + r * math.sin(a)


def slice_path(inner, outer, start, end, gap=9):
    """A ring slice with parallel gaps, so the gap looks equally wide all along it."""
    pi, po = gap / (2 * math.pi * inner), gap / (2 * math.pi * outer)
    x1, y1 = point(outer, start + po)
    x2, y2 = point(outer, end - po)
    x3, y3 = point(inner, end - pi)
    x4, y4 = point(inner, start + pi)
    large = 1 if end - start > 0.5 else 0
    return (
        f"M{x1:.1f} {y1:.1f}A{outer} {outer} 0 {large} 1 {x2:.1f} {y2:.1f}"
        f"L{x3:.1f} {y3:.1f}A{inner} {inner} 0 {large} 0 {x4:.1f} {y4:.1f}Z"
    )


def svg(name, shapes):
    body = "".join(f'<path d="{d}" fill="{fill}"/>' for d, fill in shapes)
    with open(f"{OUT}/Assets/{name}.svg", "w") as f:
        f.write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{SIZE}" height="{SIZE}" viewBox="0 0 {SIZE} {SIZE}">{body}</svg>\n')


os.makedirs(f"{OUT}/Assets", exist_ok=True)
inner, middle, outer = (138, 232), (241, 322), (331, 396)
svg("inner", [
    (slice_path(*inner, 0.00, 0.40), "#FFFFFF"),
    (slice_path(*inner, 0.40, 0.64), "#FFB057"),
    (slice_path(*inner, 0.64, 0.83), "#4FE0C8"),
    (slice_path(*inner, 0.83, 1.00), "#FF86B0"),
])
svg("middle", [
    (slice_path(*middle, 0.00, 0.23), "#E6EAFF"),
    (slice_path(*middle, 0.23, 0.36), "#D3DAFF"),
    (slice_path(*middle, 0.40, 0.55), "#FFC27F"),
    (slice_path(*middle, 0.64, 0.76), "#83EBD9"),
    (slice_path(*middle, 0.83, 0.93), "#FFA6C5"),
])
svg("outer", [
    (slice_path(*outer, 0.00, 0.13), "#C3CCFF"),
    (slice_path(*outer, 0.13, 0.23), "#B3BEFF"),
    (slice_path(*outer, 0.40, 0.48), "#FFD5A6"),
    (slice_path(*outer, 0.64, 0.70), "#B2F3E7"),
])


def group(name):
    return {
        "layers": [{"image-name": f"{name}.svg", "name": name}],
        "shadow": {"kind": "neutral", "opacity": 0.4},
        "translucency": {"enabled": True, "value": 0.25},
    }


json.dump(
    {
        "fill": {"linear-gradient": ["display-p3:0.36000,0.45000,1.00000,1.00000", "display-p3:0.25000,0.17000,0.72000,1.00000"]},
        "groups": [group("inner"), group("middle"), group("outer")],
        "supported-platforms": {"squares": ["macOS"]},
    },
    open(f"{OUT}/icon.json", "w"),
    indent=2,
)
