"""Local fault-injection server for the conversation browser probe only."""

import argparse
from functools import partial
from http.server import ThreadingHTTPServer
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

spec = spec_from_file_location("serve_web", Path(__file__).with_name("serve-web.py"))
module = module_from_spec(spec)
spec.loader.exec_module(module)

# Apply in dedicated/shared workers as well as the window. Never use this
# server for the application: it deliberately disables two storage APIs.
DISABLE_APIS = b"""
Object.defineProperty(navigator, 'locks', {value: undefined});
if (navigator.storage) navigator.storage.getDirectory = async () => {
  throw new Error('OPFS disabled by storage fallback probe');
};
"""


class FaultHandler(module.WebHandler):
    def do_GET(self):
        if self.path.split("?")[0] in ("/drift_worker.js", "/main.dart.js"):
            source = Path(self.translate_path(self.path)).read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "application/javascript")
            self.send_header("Content-Length", str(len(DISABLE_APIS) + len(source)))
            self.end_headers()
            self.wfile.write(DISABLE_APIS + source)
            return
        super().do_GET()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=3012)
    args = parser.parse_args()
    build = Path(__file__).resolve().parents[1] / "digital-client" / "build" / "web"
    print(f"FAULT INJECTION ONLY: http://127.0.0.1:{args.port}", flush=True)
    ThreadingHTTPServer(
        ("127.0.0.1", args.port), partial(FaultHandler, directory=build)
    ).serve_forever()
