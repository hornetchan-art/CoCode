#!/usr/bin/env python3
"""Write App/Resources/land-dots.json: a grid of [lng, lat] points that fall on land.

The home globe draws these points. Input is the Natural Earth 110m land outline
as TopoJSON (land-110m.json from the world-atlas package, public domain data).

Usage:  python3 scripts/make_land_dots.py path/to/land-110m.json
"""

import json
import sys
from pathlib import Path

STEP = 2.5  # degrees between grid points

OUT = Path(__file__).resolve().parent.parent / "App" / "Resources" / "land-dots.json"


def decode_arcs(topo):
    """Turn delta-encoded, quantized TopoJSON arcs into lists of (lng, lat)."""
    sx, sy = topo["transform"]["scale"]
    tx, ty = topo["transform"]["translate"]
    arcs = []
    for arc in topo["arcs"]:
        x = y = 0
        points = []
        for dx, dy in arc:
            x += dx
            y += dy
            points.append((x * sx + tx, y * sy + ty))
        arcs.append(points)
    return arcs


def arc_points(arcs, index):
    # A negative index means the arc is used in reverse, stored as ~index.
    return arcs[index] if index >= 0 else arcs[~index][::-1]


def rings_of(geometry, arcs):
    """Every ring of a Polygon or MultiPolygon as a closed list of (lng, lat)."""
    polygons = geometry["arcs"] if geometry["type"] == "MultiPolygon" else [geometry["arcs"]]
    rings = []
    for polygon in polygons:
        for ring_indices in polygon:
            ring = []
            for index in ring_indices:
                points = arc_points(arcs, index)
                ring.extend(points if not ring else points[1:])
            rings.append(ring)
    return rings


def inside(lng, lat, rings):
    """Even-odd ray casting over all rings. Holes flip the parity back to outside."""
    hit = False
    for ring in rings:
        n = len(ring)
        for i in range(n):
            x1, y1 = ring[i]
            x2, y2 = ring[(i + 1) % n]
            if (y1 > lat) != (y2 > lat):
                cross = x1 + (lat - y1) * (x2 - x1) / (y2 - y1)
                if lng < cross:
                    hit = not hit
    return hit


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    topo = json.loads(Path(sys.argv[1]).read_text())
    arcs = decode_arcs(topo)
    rings = []
    for geometry in topo["objects"]["land"]["geometries"]:
        rings.extend(rings_of(geometry, arcs))

    dots = []
    lat = -58.0
    while lat <= 84.0:
        lng = -180.0
        while lng < 180.0:
            if inside(lng + STEP / 2, lat, rings):
                dots.append([round(lng + STEP / 2, 1), round(lat, 1)])
            lng += STEP
        lat += STEP

    OUT.write_text(json.dumps({"step": STEP, "dots": dots}, separators=(",", ":")))
    print(f"{len(dots)} land dots -> {OUT}")


if __name__ == "__main__":
    main()
