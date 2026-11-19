"""Local patch of pinned plugin; apply parameter overrides after motion/physics."""

import hashlib
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / ".tools/live2d_flutter"


def replace(path, before, after):
    text = path.read_text(encoding="utf-8")
    if before not in text:
        raise RuntimeError(f"Unexpected pinned source: {path}")
    path.write_text(text.replace(before, after, 1), encoding="utf-8")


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
replace(
    web, "() => this._motionUpdated,", "() => false,"
)  # Idle must not suppress blinking.
replace(
    web,
    "export class LAppModel extends CubismUserModel {",
    "export class LAppModel extends CubismUserModel {\n"
    "  private demoParameters = new Map<string, number>();",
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
    "    this._model.setParameterValueById(id, value);",
    "    this.demoParameters.set(parameterId, value);\n"
    "    this._model.setParameterValueById(id, value);",
)
replace(
    PLUGIN / "web_runtime/src/runtime.ts",
    "      if (model.getModel().getCanvasWidth() > 1.0 && this.canvas.width < this.canvas.height) {\n"
    "        model.getModelMatrix().setWidth(2.0);\n"
    "        projection.scale(1.0, this.canvas.width / this.canvas.height);\n"
    "      } else {\n"
    "        projection.scale(this.canvas.height / this.canvas.width, 1.0);\n"
    "      }",
    "      const aspect = this.canvas.width / this.canvas.height;\n"
    "      const modelAspect = model.getModel().getCanvasWidth() / model.getModel().getCanvasHeight();\n"
    "      model.getModelMatrix().setHeight(1.88 * Math.min(1.0, aspect / modelAspect));\n"
    "      projection.scale(1.0 / aspect, 1.0);",
)
native = PLUGIN / "android/src/main/cpp/Live2DModel.cpp"
runtime = PLUGIN / "web_runtime/src/runtime.ts"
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
    "    void SetupModel();",
    "    std::map<std::string, float> demoParameters;\n    void SetupModel();",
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
    "    _model->SetParameterValue(id, value);",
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
