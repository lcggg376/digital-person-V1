"""Prepare an ignored runtime copy; never mutate the author's source assets."""

import hashlib
import json
import shutil
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "DeepSeek免费公皮" / "DeepSeek免费公皮"
TARGET = ROOT / "digital-client" / "assets" / "avatar"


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
    model["FileReferences"]["Motions"] = {
        "Idle": [{"File": "Animation/IDLE.motion3.json"}]
    }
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
        "Animation/IDLE.motion3.json",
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
