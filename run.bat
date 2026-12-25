@echo off
setlocal
title Python Runner - localhost:8001
rem Copy only this BAT to Windows 10/11 x64. Internet is needed on first run.
rem Python and dependencies are kept in LOCALAPPDATA\PythonRunner.
set "PY_RUNNER_BAT=%~f0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$text = [IO.File]::ReadAllText($env:PY_RUNNER_BAT); $parts = $text -split '(?m)^# (?:POWERSHELL|PYTHON)\r?\n', 3; if ($parts.Length -ne 3) { throw 'The BAT file is incomplete.' }; & ([ScriptBlock]::Create($parts[1]))"
set "PY_RUNNER_EXIT=%ERRORLEVEL%"
echo.
if not "%PY_RUNNER_EXIT%"=="0" echo Python Runner could not start or stopped with an error. See the message above.
pause
exit /b %PY_RUNNER_EXIT%

# POWERSHELL
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Keep other Python installations and user packages out of the runner.
Remove-Item Env:PYTHONHOME, Env:PYTHONPATH, Env:PYLAUNCHER_ALLOW_INSTALL -ErrorAction SilentlyContinue
$env:PYTHONNOUSERSITE = '1'
$env:PYTHON_MANAGER_AUTOMATIC_INSTALL = 'false'

$python310Check = "import struct, sys; sys.exit(0 if sys.version_info[:2] == (3, 10) and struct.calcsize('P') == 8 else 1)"
$basePythonCheck = "import ensurepip, venv; $python310Check"
$venvCheck = "import pip._internal.cli.main; $python310Check"
$fastapiVersion = '0.162.0'
$uvicornVersion = '0.54.0'
$libraryCheck = "import fastapi, pydantic, uvicorn, sys; sys.exit(0 if fastapi.__version__ == '$fastapiVersion' and uvicorn.__version__ == '$uvicornVersion' else 1)"

function Test-PythonCommand($Executable, $Code) {
    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) {
        return $false
    }
    try {
        & $Executable -I -c $Code 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    catch {
        return $false
    }
}

function Find-Python310 {
    $launcher = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($launcher) {
        try {
            $candidate = & $launcher.Source -3.10 -I -c 'import sys; print(sys.executable)' 2>$null
            if ($LASTEXITCODE -eq 0 -and $candidate -is [string] -and (Test-PythonCommand $candidate $basePythonCheck)) {
                return $candidate
            }
        }
        catch {
            # Some versions of the launcher report missing Python on stderr.
        }
    }

    foreach ($name in @('python3.10.exe', 'python.exe')) {
        foreach ($command in (Get-Command $name -All -CommandType Application -ErrorAction SilentlyContinue)) {
            # Ignore the Microsoft Store stubs, which can open the Store.
            if ($command.Source -notlike "*\Microsoft\WindowsApps\*" -and (Test-PythonCommand $command.Source $basePythonCheck)) {
                return $command.Source
            }
        }
    }
}

function Install-Python310($RuntimeDir, $ManagedDir) {
    Write-Host 'Downloading Python 3.10.22 x64. Internet is required.'
    $url = 'https://github.com/astral-sh/python-build-standalone/releases/download/20261003/cpython-3.10.22%2B20261003-x86_64-pc-windows-msvc-install_only_stripped.tar.gz'
    $expectedHash = '0ce921091537e76b871333be49fe225940854c17a21be914b792470716abb2a0'
    $downloadDir = Join-Path $RuntimeDir ('download-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $downloadDir | Out-Null
    try {
        $archive = Join-Path $downloadDir 'python.tar.gz'
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $archive
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $expectedHash) {
            throw 'The Python download is incomplete or invalid. Run this BAT again.'
        }

        & tar.exe -xzf $archive -C $downloadDir
        $extractedDir = Join-Path $downloadDir 'python'
        $extractedPython = Join-Path $extractedDir 'python.exe'
        if ($LASTEXITCODE -ne 0 -or -not (Test-PythonCommand $extractedPython $basePythonCheck)) {
            throw 'Could not extract a working Python 3.10.22 x64 runtime.'
        }

        if (Test-Path -LiteralPath $ManagedDir) {
            Remove-Item -LiteralPath $ManagedDir -Recurse -Force
        }
        Move-Item -LiteralPath $extractedDir -Destination $ManagedDir
    }
    finally {
        Remove-Item -LiteralPath $downloadDir -Recurse -Force
    }
}

try {
    if (($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') -and ($env:PROCESSOR_ARCHITEW6432 -ne 'AMD64')) {
        throw 'This file requires Windows 10/11 x64.'
    }

    $runtimeDir = Join-Path $env:LOCALAPPDATA 'PythonRunner\python-3.10-x64'
    $venvDir = Join-Path $runtimeDir 'venv'
    $python = Join-Path $venvDir 'Scripts\python.exe'
    $serverPath = Join-Path $runtimeDir 'python_server.py'

    # A second launch must wait until runtime setup and file writes are complete.
    $setupMutex = New-Object System.Threading.Mutex($false, 'Local\UETPythonRunner310Setup')
    $hasLock = $false
    try {
        try {
            $hasLock = $setupMutex.WaitOne()
        }
        catch [System.Threading.AbandonedMutexException] {
            # The previous setup stopped early. This process now owns the mutex.
            $hasLock = $true
        }

        if (-not (Test-PythonCommand $python $venvCheck)) {
            New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null
            $basePython = Find-Python310
            if ($basePython) {
                Write-Host "Using Python 3.10 from $basePython"
            }
            else {
                $managedDir = Join-Path $runtimeDir 'python-3.10.22'
                $basePython = Join-Path $managedDir 'python.exe'
                if (-not (Test-PythonCommand $basePython $basePythonCheck)) {
                    Install-Python310 $runtimeDir $managedDir
                }
            }

            & $basePython -I -m venv --clear $venvDir
            if ($LASTEXITCODE -ne 0 -or -not (Test-PythonCommand $python $venvCheck)) {
                throw 'Could not create the Python 3.10 environment.'
            }
        }

        if (-not (Test-PythonCommand $python $libraryCheck)) {
            Write-Host 'Installing FastAPI and Uvicorn. Internet is required.'
            & $python -I -m pip --isolated install --force-reinstall --disable-pip-version-check --only-binary=:all: "fastapi==$fastapiVersion" "uvicorn==$uvicornVersion"
            if ($LASTEXITCODE -ne 0 -or -not (Test-PythonCommand $python $libraryCheck)) {
                throw 'Could not prepare the server libraries. Check the internet connection and run this BAT again.'
            }
        }

        # Keep the distributed Python source in UTF-8 with LF line endings.
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $serverSource = $parts[2].Replace("`r`n", "`n")
        if (-not (Test-Path -LiteralPath $serverPath) -or [IO.File]::ReadAllText($serverPath) -cne $serverSource) {
            [IO.File]::WriteAllText($serverPath, $serverSource, $utf8)
        }
    }
    finally {
        if ($hasLock) {
            $setupMutex.ReleaseMutex()
        }
        $setupMutex.Dispose()
    }

    Write-Host ''
    Write-Host 'Keep this window open. Press Ctrl+C to stop.'
    Write-Host ''
    & $python -X utf8 $serverPath
    exit $LASTEXITCODE
}
catch {
    Write-Host ''
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}

# PYTHON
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
