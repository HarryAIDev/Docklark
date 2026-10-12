#!/usr/bin/env python3
"""Developer-only regeneration of the committed Finder layout; NOT needed for app builds.
Use an isolated venv with ds-store==1.3.3 and mac-alias==2.2.3. No local folder history is read.
"""
import gzip
import hashlib
import json
import tempfile
from pathlib import Path
from ds_store import DSStore

root = Path(__file__).resolve().parents[2]
target = root / "Resources/DMG"
target.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "FinderLayout.dsstore"
    with DSStore.open(str(path), "w+") as d:
        d["."]["vSrn"] = ("long", 1)
        d["."]["bwsp"] = {
            "ShowStatusBar": False, "ShowTabView": False, "ShowToolbar": False,
            "ShowPathbar": False, "ShowSidebar": False, "ContainerShowSidebar": False,
            "WindowBounds": "{{200, 180}, {660, 360}}", "SidebarWidth": 0,
        }
        d["."]["icvp"] = {
            "viewOptionsVersion": 1, "backgroundType": 0,
            "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
            "iconSize": 112.0, "textSize": 15.0, "labelOnBottom": True,
            "showItemInfo": False, "showIconPreview": True, "arrangeBy": "none",
            "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0,
            "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        }
        d["."]["icvl"] = ("type", b"icnv")
        d["Docklark.app"]["Iloc"] = (165, 160)
        d["Applications"]["Iloc"] = (495, 160)
    with DSStore.open(str(path), "r") as d:
        assert d["Docklark.app"]["Iloc"] == (165, 160)
        assert d["Applications"]["Iloc"] == (495, 160)
    raw = path.read_bytes()
    (target / "FinderLayout.dsstore.gz").write_bytes(gzip.compress(raw, mtime=0))
    (target / "layout.json").write_text(json.dumps({
        "generator": "ds-store 1.3.3", "raw_sha256": hashlib.sha256(raw).hexdigest(),
        "window": [660, 360], "app": [165, 160], "Applications": [495, 160],
    }, indent=2) + "\n")
