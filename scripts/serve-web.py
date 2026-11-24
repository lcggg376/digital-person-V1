"""Serve the local release build with SQLite WASM-compatible headers."""

import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import ClassVar


class WebHandler(SimpleHTTPRequestHandler):
    extensions_map: ClassVar[dict[str, str]] = {
        **SimpleHTTPRequestHandler.extensions_map,
        ".wasm": "application/wasm",
        ".webp": "image/webp",
    }

    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "credentialless")
        self.send_header("Cache-Control", "no-cache")
        super().end_headers()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=3000)
    args = parser.parse_args()
    build = Path(__file__).resolve().parents[1] / "digital-client" / "build" / "web"
    if not (build / "index.html").is_file():
        parser.error("Run flutter build web --no-web-resources-cdn first")
    server = ThreadingHTTPServer(
        ("127.0.0.1", args.port), partial(WebHandler, directory=build)
    )
    print(f"Serving {build} at http://127.0.0.1:{args.port}", flush=True)
    server.serve_forever()
