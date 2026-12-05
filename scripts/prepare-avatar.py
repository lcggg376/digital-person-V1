"""Prepare an ignored runtime copy; never mutate the author's source assets."""

import hashlib
import json
import shutil
from itertools import pairwise
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "DeepSeek免费公皮" / "DeepSeek免费公皮"
TARGET = ROOT / "digital-client" / "assets" / "avatar"
IDLE_MOTION = "Animation/companion-idle.motion3.json"
FACIAL_PRESETS = {
    "squeezed-eyes": "＞＜",
    "heart-eyes": "爱心眼",
    "spiral-eyes": "圈圈眼",
    "sly-eyes": "屑屑眼",
    "blush": "脸红",
    "dark-face": "黑脸",
    "tears": "流泪",
    "cold-sweat": "流冷汗",
    "loading": "加载",
}


def prepare_idle_motion():
    # These are the author's tracking inputs. The model's physics carries them
    # into the head, shoulders, clothing, and tail with its own follow-through.
    # Keep the track timing staggered and meet at a neutral pose at the loop seam.
    duration = 16
    tracks = {
        "AngleX": [(2.1, 1.1), (4.8, -4.6), (7.4, -1.4), (11.5, 4.1), (14.2, 0.8)],
        "AngleY": [(2.8, 0.8), (6.2, -2.2), (8.5, 0.2), (12.4, 1.8), (14.5, 0.7)],
        "AngleZ": [(2.4, -0.5), (5.4, 2.2), (8.0, 0.6), (11.9, -2.0), (14.0, -0.7)],
        "PositionX": [(3.3, 0.6), (5.8, -2.7), (8.3, -1.0), (12.5, 2.4), (14.8, 0.5)],
        "PositionY": [(2.5, 0.4), (5.3, -0.8), (8.3, 0.6), (11.1, -0.5), (13.8, 0.7)],
        "PositionZ": [(3.0, -0.4), (6.1, 1.4), (8.8, 0.5), (12.8, -1.3), (14.6, -0.3)],
    }
    curves = []
    segment_count = 0
    for parameter, keys in tracks.items():
        points = [(0, 0), *keys, (duration, 0)]
        segments = [*points[0]]
        for (start, value), (end, next_value) in pairwise(points):
            third = (end - start) / 3
            segments.extend(
                [
                    1,
                    round(start + third, 4),
                    value,
                    round(end - third, 4),
                    next_value,
                    end,
                    next_value,
                ]
            )
            segment_count += 1
        curves.append({"Target": "Parameter", "Id": parameter, "Segments": segments})

    motion = {
        "Version": 3,
        "Meta": {
            "Duration": duration,
            "Fps": 30,
            "Loop": True,
            "AreBeziersRestricted": True,
            "CurveCount": len(curves),
            "TotalSegmentCount": segment_count,
            "TotalPointCount": len(curves) + 3 * segment_count,
            "UserDataCount": 0,
            "TotalUserDataSize": 0,
        },
        "Curves": curves,
    }
    (TARGET / IDLE_MOTION).write_text(json.dumps(motion), encoding="utf-8")


def prepare():
    source_model = SOURCE / "DeepSeek"
    source_files = list(source_model.rglob("*"))
    before = {
        p: hashlib.sha256(p.read_bytes()).hexdigest()
        for p in source_files
        if p.is_file()
    }
    TARGET.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source_model, TARGET, dirs_exist_ok=True)
    # ASCII runtime aliases work with Flutter's release asset encoding on
    # static servers too. The original files and directory structure remain.
    for path in source_files:
        if path.is_file() and "大肥鱼" in str(path.relative_to(source_model)):
            destination = TARGET / str(path.relative_to(source_model)).replace(
                "大肥鱼", "avatar"
            )
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, destination)
    for notice in SOURCE.glob("*.txt"):
        shutil.copy2(notice, TARGET / notice.name)
    entry = TARGET / "avatar.model3.json"
    model = json.loads(
        entry.read_text(encoding="utf-8-sig").replace("大肥鱼", "avatar")
    )
    prepare_idle_motion()
    model["FileReferences"]["Motions"] = {"Idle": [{"File": IDLE_MOTION}]}
    expressions = []
    for name, original in FACIAL_PRESETS.items():
        relative = f"Exp3/companion-{name}.exp3.json"
        shutil.copy2(source_model / f"Exp3/{original}.exp3.json", TARGET / relative)
        expressions.append({"Name": name, "File": relative})
    model["FileReferences"]["Expressions"] = expressions
    for group in model["Groups"]:
        if group["Name"] == "LipSync":
            group["Ids"] = ["ParamMouthOpenY"]
    entry.write_text(json.dumps(model, ensure_ascii=False, indent=2), encoding="utf-8")
    references = model["FileReferences"]
    for name in [
        references["Moc"],
        references["Physics"],
        references["DisplayInfo"],
        *references["Textures"],
        IDLE_MOTION,
        *(expression["File"] for expression in expressions),
    ]:
        if not (TARGET / name).is_file():
            raise FileNotFoundError(name)
    if any(
        hashlib.sha256(path.read_bytes()).hexdigest() != digest
        for path, digest in before.items()
    ):
        raise RuntimeError("Source assets changed")
    print("Prepared avatar, references checked; source hashes unchanged.")


if __name__ == "__main__":
    prepare()
