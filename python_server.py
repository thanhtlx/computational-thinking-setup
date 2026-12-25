#!/usr/bin/env python
"""
UET Coding - Python Runner (chạy code Python trên máy của sinh viên)
Phiên bản: 2.0.0

Cách dùng:
    pip install fastapi uvicorn
    python python_server.py

KHÔNG sửa file này. Trang thi kiểm tra phiên bản và mã băm (SHA-256) của file;
file bị sửa sẽ bị đánh dấu và bài làm được giảng viên chấm lại trên server.

Bảo mật:
  - Chỉ lắng nghe 127.0.0.1 (máy khác không gọi được).
  - Chỉ nhận yêu cầu từ trang coding.uet.edu.vn / codingtest.uet.edu.vn:
    website khác không thể dùng server này để chạy code trên máy bạn.
"""

import asyncio
import hashlib
import hmac
import inspect
import os
import shutil
import subprocess
import sys
import tempfile
from typing import Optional

import uvicorn
from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

VERSION = "2.1.0"
HOST, PORT = "127.0.0.1", 8001
ALLOWED_ORIGINS = [
    "https://coding.uet.edu.vn",
    "https://www.coding.uet.edu.vn",
    "https://codingtest.uet.edu.vn",
    "https://www.codingtest.uet.edu.vn",
]
# Chỉ nhận Host là chính máy này: chặn DNS rebinding (website lạ trỏ tên miền của nó về 127.0.0.1)
ALLOWED_HOSTS = {f"127.0.0.1:{PORT}", f"localhost:{PORT}", "127.0.0.1", "localhost"}
MAX_CODE = 20000
MAX_INPUT = 1_000_000
MAX_OUTPUT = 1_000_000

# Chuẩn hóa xuống dòng (\r\n -> \n) để file tải về trên Windows/Linux cho cùng mã băm
with open(os.path.abspath(__file__), "rb") as _f:
    SELF_BYTES = _f.read().replace(b"\r\n", b"\n")
SELF_SHA256 = hashlib.sha256(SELF_BYTES).hexdigest()

app = FastAPI(title="UET Python Runner", docs_url=None, redoc_url=None, openapi_url=None)


# CORS (xử lý preflight). origin_guard khai báo SAU nên là lớp ngoài cùng:
# kiểm tra Origin trước, và thêm header Private Network Access cho cả preflight.
_cors = dict(
    allow_origins=ALLOWED_ORIGINS,
    allow_credentials=False,
    allow_methods=["GET", "POST"],
    allow_headers=["Content-Type"],
)
# Starlette mới chặn preflight Private Network nếu không bật; Starlette cũ không có tùy chọn này
if "allow_private_network" in inspect.signature(CORSMiddleware.__init__).parameters:
    _cors["allow_private_network"] = True
app.add_middleware(CORSMiddleware, **_cors)


@app.middleware("http")
async def origin_guard(request: Request, call_next):
    """Chặn mọi yêu cầu không đến từ trang thi (kể cả khi trình duyệt không kiểm tra CORS)."""
    host = (request.headers.get("host") or "").lower()
    if host not in ALLOWED_HOSTS:
        return JSONResponse({"detail": "Host not allowed"}, status_code=403)
    origin = request.headers.get("origin")
    if origin not in ALLOWED_ORIGINS:
        return JSONResponse({"detail": "Origin not allowed"}, status_code=403)
    response = await call_next(request)
    # Chrome/Edge: cho phép trang HTTPS gọi vào 127.0.0.1 (Private Network Access)
    response.headers["Access-Control-Allow-Private-Network"] = "true"
    return response


class RunRequest(BaseModel):
    code: str = Field(..., min_length=1, max_length=MAX_CODE)
    input: Optional[str] = Field("", max_length=MAX_INPUT)
    timeout: Optional[int] = Field(5, ge=1, le=10)


class RunResult(BaseModel):
    stdout: str
    stderr: str
    exit_code: Optional[int]
    timed_out: bool = False
    error: Optional[str] = None


def _kill_tree(proc) -> None:
    try:
        if os.name == "nt":
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            proc.kill()
    except Exception:
        pass


async def run_python(code: str, input_data: str = "", timeout: int = 5) -> RunResult:
    tmpdir = tempfile.mkdtemp(prefix="uet-run-")
    script_path = os.path.join(tmpdir, "main.py")
    try:
        with open(script_path, "w", encoding="utf-8") as f:
            f.write(code)
        env = dict(os.environ, PYTHONIOENCODING="utf-8", PYTHONUTF8="1")
        proc = await asyncio.create_subprocess_exec(
            sys.executable, script_path,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            cwd=tmpdir,
            env=env,
        )
        try:
            stdout, stderr = await asyncio.wait_for(
                proc.communicate(input=(input_data or "").encode("utf-8")), timeout=timeout)
        except asyncio.TimeoutError:
            _kill_tree(proc)
            return RunResult(stdout="", stderr="Process killed due to timeout", exit_code=None, timed_out=True)
        return RunResult(
            stdout=stdout[:MAX_OUTPUT].decode("utf-8", errors="replace"),
            stderr=stderr[:MAX_OUTPUT].decode("utf-8", errors="replace"),
            exit_code=proc.returncode,
            timed_out=False,
        )
    except Exception as e:
        return RunResult(stdout="", stderr="", exit_code=None, timed_out=False, error=str(e))
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


@app.post("/run", response_model=RunResult)
async def run_code(req: RunRequest):
    return await run_python(req.code, req.input or "", req.timeout or 5)


@app.get("/health")
def health():
    return {"status": "ok", "version": VERSION, "sha256": SELF_SHA256,
            "python": sys.version.split()[0]}


@app.get("/attest")
def attest(nonce: str):
    """Thử thách–phản hồi: HMAC-SHA256(khóa = nội dung file này, thông điệp = nonce)."""
    if not (16 <= len(nonce) <= 128) or not all(c in "0123456789abcdef" for c in nonce):
        raise HTTPException(status_code=400, detail="bad nonce")
    mac = hmac.new(SELF_BYTES, nonce.encode("ascii"), hashlib.sha256).hexdigest()
    return {"version": VERSION, "sha256": SELF_SHA256, "mac": mac}


if __name__ == "__main__":
    print(f"UET Python Runner {VERSION}")
    print(f"SHA-256: {SELF_SHA256}")
    print(f"Running at http://{HOST}:{PORT} (only accepts requests from the UET exam site)")
    uvicorn.run(app, host=HOST, port=PORT, reload=False, log_level="warning")
