"""Prepare the pinned runtime with local avatar rendering and lip-sync fixes."""

import hashlib
import json
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / ".tools/live2d_flutter"
SCRIPTS = ROOT / "scripts"

# Order matters for the three head inputs: scale their idle motion before
# adding the small pose offsets. Both runtimes use the same bounds and defaults.
IDLE_MOOD_CHANNELS = {
    "CompanionHeadMotionFactor": (["AngleX", "AngleY", "AngleZ"], 0.65, 1.0, 1.0),
    "CompanionHeadOffsetX": (["AngleX"], -2.0, 2.0, 0.0),
    "CompanionHeadOffsetY": (["AngleY"], -2.0, 2.0, 0.0),
    "CompanionHeadOffsetZ": (["AngleZ"], -2.0, 2.0, 0.0),
    "CompanionEyeSmile": (["EyeSmile"], -0.2, 0.2, 0.0),
    "CompanionMouthSmileL": (["MouthSmile_L"], -0.15, 0.15, 0.0),
    "CompanionMouthSmileR": (["MouthSmile_R"], -0.15, 0.15, 0.0),
    "CompanionEyeOpenFactor": (["ParamEyeLOpen", "ParamEyeROpen"], 0.8, 1.0, 1.0),
    "CompanionBrowOffsetL": (["ParamBrowLY"], -0.1, 0.1, 0.0),
    "CompanionBrowOffsetR": (["ParamBrowRY"], -0.1, 0.1, 0.0),
}


def replace(path, before, after):
    text = path.read_text(encoding="utf-8")
    if before not in text:
        raise RuntimeError(f"Unexpected pinned source: {path}")
    path.write_text(text.replace(before, after, 1), encoding="utf-8")


def prepare_idle_bridges(web_dir, native_dir):
    for source, target in (
        (SCRIPTS / "live2d-idle.ts", web_dir / "companion_idle.ts"),
        (SCRIPTS / "live2d-idle.hpp", native_dir / "companion_idle.hpp"),
    ):
        target.write_text(source.read_text(encoding="utf-8"), encoding="utf-8")

    web_channels = [
        [name, {"ids": ids, "min": low, "max": high, "neutral": neutral}]
        for name, (ids, low, high, neutral) in IDLE_MOOD_CHANNELS.items()
    ]
    (web_dir / "companion_idle_channels.ts").write_text(
        f"export const idleMoodChannels = new Map({json.dumps(web_channels, indent=2)});\n",
        encoding="utf-8",
    )
    native_channels = []
    for name, (ids, low, high, neutral) in IDLE_MOOD_CHANNELS.items():
        parameters = ", ".join(json.dumps(parameter) for parameter in ids)
        native_channels.append(
            f'    {{"{name}", {{{parameters}}}, {low}f, {high}f, {neutral}f}},'
        )
    (native_dir / "companion_idle_channels.inc").write_text(
        f"const Channel channels[{len(native_channels)}] = {{\n"
        + "\n".join(native_channels)
        + "\n};\n",
        encoding="utf-8",
    )


PLUGIN.mkdir(parents=True, exist_ok=True)
package = ROOT / ".cache/packages/live2d_flutter.tar.gz"
if (
    hashlib.sha256(package.read_bytes()).hexdigest()
    != "b16d5d861661427609a692e311f469941526d33a32912616191b8ca5efc84332"
):
    raise RuntimeError("Unexpected live2d_flutter 1.0.3 checksum")
with tarfile.open(package) as archive:
    archive.extractall(PLUGIN, filter="data")
web = PLUGIN / "web_runtime/src/lappmodel.ts"
native = PLUGIN / "android/src/main/cpp/Live2DModel.cpp"
prepare_idle_bridges(web.parent, native.parent)
replace(
    web,
    "import { CubismPhysicsUpdater } from '@framework/motion/cubismphysicsupdater';",
    "import { CubismPhysicsUpdater } from '@framework/motion/cubismphysicsupdater';\n"
    "import { CompanionIdle } from './companion_idle';",
)
replace(
    web,
    "    this._updateScheduler = new CubismUpdateScheduler();",
    "    this._updateScheduler = new CubismUpdateScheduler();\n"
    "    this._updateScheduler.addUpdatableList(this.companionIdle);",
)
replace(
    web, "() => this._motionUpdated,", "() => false,"
)  # Idle must not suppress blinking.
replace(
    web,
    "export class LAppModel extends CubismUserModel {",
    "export class LAppModel extends CubismUserModel {\n"
    "  private demoParameters = new Map<string, number>();\n"
    "  private readonly companionIdle = new CompanionIdle();",
)
replace(
    web,
    "    this._model.update();",
    "    for (const [name, value] of this.demoParameters) {\n"
    "      this._model.setParameterValueById(CubismFramework.getIdManager().getId(name), value);\n"
    "    }\n    this._model.update();",
)
replace(
    web,
    "    const id = CubismFramework.getIdManager().getId(parameterId);\n"
    "    this._model.setParameterValueById(id, value);",
    "    if (this.companionIdle.set(parameterId, value)) return;\n"
    "    const id = CubismFramework.getIdManager().getId(parameterId);\n"
    "    this.demoParameters.set(parameterId, value);\n"
    "    this._model.setParameterValueById(id, value);",
)
replace(
    web,
    "    this._updateScheduler.onLateUpdate(this._model, deltaTimeSeconds);",
    "    // Mouth opening drives the rig's cheek, lip and tongue physics.\n"
    "    const mouthOpen = this.demoParameters.get('ParamMouthOpenY');\n"
    "    if (mouthOpen !== undefined) {\n"
    "      const mouthId = CubismFramework.getIdManager().getId('ParamMouthOpenY');\n"
    "      this._model.setParameterValueById(mouthId, mouthOpen);\n"
    "    }\n"
    "    this._updateScheduler.onLateUpdate(this._model, deltaTimeSeconds);",
)
replace(
    PLUGIN / "web_runtime/vendor/framework/src/model/cubismusermodel.ts",
    "    this._renderer.initialize(this._model, maskBufferCount);",
    "    // Cubism packs 36 mask groups on one texture or 32 per texture when using several.\n"
    "    // Reserving too few lays independent masks over one another.\n"
    "    const countMaskGroups = (masks: Int32Array[]): number => {\n"
    "      const groups = new Set<string>();\n"
    "      for (const mask of masks) {\n"
    "        if (mask.length > 0) groups.add(Array.from(mask).sort((a, b) => a - b).join(','));\n"
    "      }\n"
    "      return groups.size;\n"
    "    };\n"
    "    const groups = Math.max(\n"
    "      countMaskGroups(this._model.getDrawableMasks()),\n"
    "      countMaskGroups(this._model.getOffscreenMasks())\n"
    "    );\n"
    "    const requiredTextures = groups <= 36 && maskBufferCount <= 1 ? 1 : Math.ceil(groups / 32);\n"
    "    this._renderer.initialize(this._model, Math.max(maskBufferCount, requiredTextures));",
)
replace(
    PLUGIN / "web_runtime/src/runtime.ts",
    "      if (model.getModel().getCanvasWidth() > 1.0 && this.canvas.width < this.canvas.height) {\n"
    "        model.getModelMatrix().setWidth(2.0);\n"
    "        projection.scale(1.0, this.canvas.width / this.canvas.height);\n"
    "      } else {\n"
    "        projection.scale(this.canvas.height / this.canvas.width, 1.0);\n"
    "      }",
    "      const {width, height} = this.canvas;\n"
    "      if (this.companionPortrait) {\n"
    "        // Full neutral render at 720px: hair starts at y=91, shoes end at y=666.\n"
    "        // The half-height frame ends at their midpoint and meets the caption.\n"
    "        const visible = (666 - 91) / 2;\n"
    "        const lowerEdge = (91 + visible) / 720;\n"
    "        // The upper-half silhouette is 218px wide. Leave room for idle motion.\n"
    "        const fit = Math.min(height * 720 / (visible + 22), width * 720 / 251);\n"
    "        model.getModelMatrix().setHeight(1.88);\n"
    "        projection.scale(fit / width, fit / height);\n"
    "        projection.translateY((fit / height) * (2 * lowerEdge - 1) - 1);\n"
    "      } else {\n"
    "        const aspect = width / height;\n"
    "        const modelAspect = model.getModel().getCanvasWidth() / model.getModel().getCanvasHeight();\n"
    "        model.getModelMatrix().setHeight(1.88 * Math.min(1.0, aspect / modelAspect));\n"
    "        projection.scale(1.0 / aspect, 1.0);\n"
    "      }",
)
runtime = PLUGIN / "web_runtime/src/runtime.ts"
replace(
    runtime,
    "  private renderedFrames = 0;",
    "  private renderedFrames = 0;\n  private companionPortrait = false;",
)
replace(
    runtime,
    "    const generation = ++this.loadGeneration;",
    "    const generation = ++this.loadGeneration;\n"
    "    this.companionPortrait = modelFileName === 'avatar.model3.json';",
)
replace(
    runtime,
    "  public constructor(",
    (ROOT / "scripts/live2d-probe.ts").read_text(encoding="utf-8")
    + "  public constructor(",
)
replace(
    runtime,
    "      this.renderedFrames++;",
    "      this.renderedFrames++;\n      this.captureDemoProbe(timestamp);",
)
header = PLUGIN / "android/src/main/cpp/Live2DModel.hpp"
replace(header, "#include <string>", "#include <string>\n#include <map>")
replace(
    header,
    '#include "Live2DTextureManager.hpp"',
    '#include "Live2DTextureManager.hpp"\n#include "companion_idle.hpp"',
)
replace(
    header,
    "    void SetupModel();",
    "    std::map<std::string, float> demoParameters;\n"
    "    CompanionIdle companionIdle;\n"
    "    void SetupModel();",
)
replace(
    native,
    "    // Physics\n    if (_physics)",
    "    companionIdle.Update(_model, deltaTime);\n\n    // Physics\n    if (_physics)",
)
replace(
    native,
    "    _model->Update();",
    "    for (const auto& entry : demoParameters) {\n"
    "        _model->SetParameterValue(CubismFramework::GetIdManager()->GetId(entry.first.c_str()), entry.second);\n"
    "    }\n    _model->Update();",
)
replace(
    native,
    "    const CubismId* id = CubismFramework::GetIdManager()->GetId(parameterId);\n"
    "    _model->SetParameterValue(id, value);",
    "    if (companionIdle.Set(parameterId, value)) return;\n"
    "    const CubismId* id = CubismFramework::GetIdManager()->GetId(parameterId);\n"
    "    demoParameters[parameterId] = value;\n    _model->SetParameterValue(id, value);",
)
# StartMotion loads a fresh motion each time; release it on completion.
replace(
    native,
    "_motionManager->StartMotionPriority(motion, false, priority);",
    "_motionManager->StartMotionPriority(motion, true, priority);",
)
bridge = PLUGIN / "android/src/main/cpp/live2d_flutter.cpp"
for prefix in ("    ", "        "):
    replace(
        bridge,
        prefix
        + "if (view->width > view->height)\n"
        + prefix
        + "    view->model->GetModelMatrix()->SetHeight(2.0f);\n"
        + prefix
        + "else\n"
        + prefix
        + "    view->model->GetModelMatrix()->SetWidth(2.0f);",
        prefix
        + "const float aspect = static_cast<float>(view->width) / view->height;\n"
        + prefix
        + "const float modelAspect = view->model->GetModel()->GetCanvasWidth() / view->model->GetModel()->GetCanvasHeight();\n"
        + prefix
        + "view->projection.LoadIdentity();\n"
        + prefix
        + "view->projection.Scale(1.0f / aspect, 1.0f);\n"
        + prefix
        + "view->model->GetModelMatrix()->SetHeight(1.88f * (aspect < modelAspect ? aspect / modelAspect : 1.0f));",
    )
# No model resources are distributed alongside the generated dependency.
print("Prepared pinned live2d_flutter 1.0.3; build web_runtime next.")
