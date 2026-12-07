import re
from ipaddress import ip_address
from pathlib import Path
from urllib.parse import urlsplit

from fastapi.responses import JSONResponse
from starlette.datastructures import Headers
from starlette.exceptions import HTTPException
from starlette.staticfiles import StaticFiles
from starlette.websockets import WebSocket

ADMIN_API = "/api/v1/admin"
_SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}
_SCRIPT_ROUTES = re.compile(
    r"/api/v1/(?:chat/(?:respond|cancel|intent)|realtime|speech/(?:transcribe|synthesize|render|cancel)"
    r"|personality|knowledge/(?:search|sources/status|scopes/validate|documents(?:/[^/]+"
    r"(?:/(?:retry|cleanup))?)?|organization/[^/]+/(?:jobs(?:/[^/]+/stop)?|suggestions/[^/]+))"
    r"|learning/(?:prepare|plan|plans/cancel|confirm|whole-documents|topics(?:/[^/]+)?"
    r"|recommendation/confirm|progress/[^/]+/mastery|records/[^/]+(?:/(?:actions|cancel"
    r"|opening/(?:resume|[^/]+/confirm)))?))"
)


def is_admin_api(path: str) -> bool:
    return path == ADMIN_API or path.startswith(f"{ADMIN_API}/")


def _is_loopback(host: str) -> bool:
    if host.lower() == "localhost":
        return True
    try:
        return ip_address(host).is_loopback
    except ValueError:
        return False


def _origin(value: str) -> tuple[str, str, int]:
    parsed = urlsplit(value)
    if (
        parsed.scheme not in {"http", "https"}
        or not parsed.hostname
        or parsed.username is not None
        or parsed.path
        or parsed.query
        or parsed.fragment
        or not _is_loopback(parsed.hostname)
    ):
        raise ValueError("本机服务地址须为不含路径的 HTTP(S) 回环地址")
    port = parsed.port if parsed.port is not None else (443 if parsed.scheme == "https" else 80)
    return parsed.scheme, parsed.hostname, port


class LocalAdminBoundary:
    def __init__(self, app, *, origin: str, release: bool, development_origins=()):
        self.app = app
        self.target = _origin(origin)
        self.release = release
        self.origins = {self.target}
        if not release:
            for value in development_origins:
                try:
                    self.origins.add(_origin(value))
                except ValueError:
                    continue

    def _host_allowed(self, headers):
        hosts = headers.getlist("host")
        if len(hosts) != 1 or not hosts[0]:
            return False
        try:
            return _origin(f"{self.target[0]}://{hosts[0]}") == self.target
        except ValueError:
            return False

    def _write_allowed(self, headers, scope, admin):
        origins = headers.getlist("origin")
        if origins:
            try:
                return len(origins) == 1 and _origin(origins[0]) in self.origins
            except ValueError:
                return False
        return (
            self.release
            and not admin
            and not any(name.startswith("sec-fetch-") for name in headers)
            and _is_loopback((scope.get("client") or ("", 0))[0])
            and _SCRIPT_ROUTES.fullmatch(scope["path"]) is not None
        )

    async def __call__(self, scope, receive, send):
        transport = scope["type"]
        if transport not in {"http", "websocket"}:
            await self.app(scope, receive, send)
            return
        path = scope["path"]
        admin = is_admin_api(path)
        if not admin and not self.release:
            await self.app(scope, receive, send)
            return
        headers = Headers(scope=scope)
        code, message = None, None
        if not self._host_allowed(headers):
            code, message = "HOST_FORBIDDEN", "请从配置的本机地址打开工作区"
        elif (
            path.startswith("/api/")
            and (transport == "websocket" or scope.get("method") not in _SAFE_METHODS)
            and not self._write_allowed(headers, scope, admin)
        ):
            code, message = "ORIGIN_FORBIDDEN", "当前来源不可执行此操作，请从本机站点重新打开"
        elif (
            admin and transport == "http" and scope.get("method") not in _SAFE_METHODS
            and headers.getlist("x-admin-request") != ["1"]
        ):
            code, message = "ADMIN_REQUEST_REQUIRED", "缺少管理请求标识，请从管理后台提交"
        if code is None:
            await self.app(scope, receive, send)
        elif transport == "websocket":
            await WebSocket(scope, receive, send).close(code=1008, reason=message)
        else:
            await JSONResponse(
                {"error": {"code": code, "message": message, "retryable": False}}, status_code=403
            )(scope, receive, send)


class ReleaseFiles(StaticFiles):
    def __init__(self, directory: Path):
        super().__init__(directory=directory, check_dir=False)

    async def check_config(self):
        try:
            await super().check_config()
        except RuntimeError as error:
            raise HTTPException(503, "发布构建尚未准备") from error

    async def get_response(self, path, scope):
        if path == "api" or path.startswith(("api/", "api\\")):
            raise HTTPException(404)
        try:
            response = await super().get_response(path if path != "." else "index.html", scope)
        except HTTPException as error:
            if (
                error.status_code != 404
                or Path(path).suffix
                or Path(path).parts[:1] in (("assets",), ("icons",), ("canvaskit",))
            ):
                raise
            response = await super().get_response("index.html", scope)
        response.headers["cross-origin-opener-policy"] = "same-origin"
        response.headers["cross-origin-embedder-policy"] = "credentialless"
        response.headers["cache-control"] = "no-cache"
        if path.endswith(".wasm"):
            response.headers["content-type"] = "application/wasm"
        return response
