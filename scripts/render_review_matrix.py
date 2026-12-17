"""Render only synthetic --usage fixtures; never starts the normal App.

Requires the reviewed offscreen side-effect guards in UsageFeedLoader/PanelView.
Creates a new output directory; existing reports/images are never overwritten.
Pillow is used only to assemble inspection sheets, not to edit product images.
"""
import argparse
import itertools
import json
import os
import subprocess
import tempfile
import time
from pathlib import Path

LANGUAGES = ("zh",)
SCHEMES = ("light", "dark")
MODES = ("cards", "quota", "dashboard", "projects", "accounts", "tools", "settings")


def fixture(empty=False):
    zero = {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0,
            "thoughts": 0, "reason": 0, "cost": 0, "sessions": 0, "models": [],
            "tasks": 0, "completed": 0, "failed": 0}
    payload = {}
    for tool in ("claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"):
        payload[tool] = {"ranges": {r: dict(zero) for r in ("today", "yesterday", "week", "last_week", "month", "year", "all")},
                         "session_name": "synthetic", "session_total": 0}
    if not empty:
        now = int(time.time())
        for tool in ("claude", "codex", "grok"):
            for row in payload[tool]["ranges"].values():
                row.update({"in": 12_345_678, "out": 987_654, "cr": 23_456_789,
                            "cw": 345_678, "cached": 23_456_789, "tokens": 37_135_799,
                            "sessions": 18, "cost": 1337.21, "hit": 65.52, "turns": 20,
                            "usage_calls": 18, "calls": 18})
        payload["claude"].update(q5=79, q7=91, q5_reset=now+7200, q7_reset=now+86400,
                                  q_updated=now, q5_stale=False, q7_stale=False)
        payload["codex"].update(p5=34, pw=86, r5=now+12000, rw=now+172800,
                                 q_updated=now, p5_stale=False, pw_stale=False)
        payload["grok"].update(pct=24, reset=now+86400, q_updated=now, stale=False, source="log")
    return payload


def cases():
    result = [(mode, scheme, lang, []) for mode, scheme, lang in itertools.product(MODES, SCHEMES, LANGUAGES)]
    for tab, scheme, lang in itertools.product(("data", "sync"), SCHEMES, LANGUAGES):
        result.append(("settings-"+tab, scheme, lang, ["--tab", tab]))
    for scheme, lang in itertools.product(SCHEMES, LANGUAGES):
        result += [("wrapped", scheme, lang, ["--wrapped-sample"]),
                   ("expanded", scheme, lang, ["--expand", "claude,codex"])]
    for scheme in SCHEMES:
        result += [("empty", scheme, "zh", []), ("shape", scheme, "zh", ["--panel-shape"])]
    result += [("active-menu", "dark", "zh", ["--menubar-sample"]),
               ("idle-menu", "dark", "zh", ["--menubar-idle-sample"])]
    return result


def main():
    from PIL import Image, ImageDraw
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default=str(root / "Tokei/.build/release/Tokei"))
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    output = Path(args.output).resolve()
    # Check the mandatory side-effect guards before invoking any view lifecycle.
    loader = (root / "Tokei/Sources/Tokei/DataLoader.swift").read_text()
    panel = "\n".join(p.read_text() for p in sorted((root / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
    if 'if RenderMode.offscreen && CommandLine.arguments.contains("--usage")' not in loader \
            or 'guard !RenderMode.offscreen else { return }' not in panel:
        raise SystemExit("reviewed offscreen safety guards are missing")
    binary = Path(args.binary).resolve()
    if not binary.is_file():
        raise SystemExit("build the guarded candidate first")
    # Only use the freshly compiled reviewed workspace binary, not an old App.
    if binary != (root / "Tokei/.build/release/Tokei").resolve():
        raise SystemExit("only the workspace release candidate is supported")
    output.mkdir(parents=True, exist_ok=False)
    rows = []
    with tempfile.TemporaryDirectory(prefix="tokei-render-review-") as home:
        populated, empty = Path(home, "usage.json"), Path(home, "empty.json")
        populated.write_text(json.dumps(fixture()))
        empty.write_text(json.dumps(fixture(True)))
        env = {k:v for k,v in os.environ.items() if not k.startswith("TOKEI_")}
        env.update(HOME=home, USERPROFILE=home, CFFIXED_USER_HOME=home,
                   TOKEI_CACHE_DIR=home+"/cache", TOKEI_ICON_DIR=str(root / "Tokei/Sources/Tokei/Resources/icons"))
        for mode, scheme, lang, extra in cases():
            path = output / f"{mode}-{scheme}-{lang}.png"
            page = mode if mode in MODES else "settings" if mode.startswith("settings-") else "cards"
            command = [str(binary), "--shot", str(path), "--usage", str(empty if mode == "empty" else populated),
                       "--mode", page, "--scheme", scheme, "--lang", lang, *extra]
            run = subprocess.run(command, env=env, cwd=root, capture_output=True, text=True, timeout=30)
            if run.returncode or not path.exists() or "Tokei --usage:" in run.stderr:
                raise RuntimeError(f"render failed: {path.name}; exit={run.returncode}")
            with Image.open(path) as im:
                size = im.size
                if im.getbbox() is None:
                    raise RuntimeError("blank image: " + path.name)
            rows.append({"file":path.name,"mode":mode,"scheme":scheme,"lang":lang,"pixels":size})
            if len(rows) % 10 == 0:
                print(f"rendered {len(rows)}/{len(cases())}", flush=True)
    (output / "manifest.json").write_text(json.dumps(rows, indent=2))
    for mode in dict.fromkeys(row["mode"] for row in rows):
        entries = [r for r in rows if r["mode"] == mode]
        width = 380
        thumbs=[]
        for row in entries:
            with Image.open(output/row["file"]) as im:
                rgb=Image.new("RGB",im.size,(224,229,236))
                rgb.paste(im,mask=im.getchannel("A") if im.mode=="RGBA" else None)
                rgb.thumbnail((width, 1500))
                thumbs.append((row,rgb.copy()))
        cell_h=max(im.height for _,im in thumbs)+28
        columns=min(5,len(thumbs))
        sheet=Image.new("RGB",(columns*width, ((len(thumbs)+columns-1)//columns)*cell_h),(238,241,245))
        draw=ImageDraw.Draw(sheet)
        for n,(row,im) in enumerate(thumbs):
            x,y=(n%columns)*width,(n//columns)*cell_h
            draw.text((x+8,y+7),row["scheme"]+" / "+row["lang"],fill=(20,28,39))
            sheet.paste(im,(x,y+28))
        sheet.save(output/("sheet-"+mode+".jpg"),quality=94)
    print(f"saved {len(rows)} fixtures and inspection sheets: {output}")


if __name__ == "__main__":
    main()
