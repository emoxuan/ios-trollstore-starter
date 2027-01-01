#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ShareBridge — Windows 接收端

任意设备(浏览器) -> 本接收端，局域网直连或公网域名回传。
界面: 传输记录 / 进度 / 可改保存目录 / 令牌鉴权。
"""
from __future__ import annotations

import base64
import hmac
import json
import os
import platform
import queue
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import traceback
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlparse

APP_NAME = "ShareBridge"
APP_TITLE = "ShareBridge 接收端"
VERSION = "1.1.0"
DEFAULT_PORT = 8737
CHUNK = 1024 * 256
MAX_MULTIPART_BYTES = 256 * 1024 * 1024
CHUNK_TTL_SECONDS = 24 * 3600


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True


# --------------------------------------------------------------------------- 基础工具
def exe_dir() -> str:
    """onefile 打包后 sys.executable 指向临时解包目录，必须用 argv[0]。"""
    if getattr(sys, "frozen", False):
        return os.path.dirname(os.path.abspath(sys.argv[0] or sys.executable))
    return os.path.dirname(os.path.abspath(__file__))


def app_home() -> str:
    p = os.environ.get("SHAREBRIDGE_HOME")
    if p:
        os.makedirs(p, exist_ok=True)
        return p
    if getattr(sys, "frozen", False):
        d = os.path.join(exe_dir(), "ShareBridgeData")
        try:
            os.makedirs(d, exist_ok=True)
            probe = os.path.join(d, ".w")
            with open(probe, "w") as f:
                f.write("1")
            os.remove(probe)
            return d
        except OSError:
            pass
    for base in (os.environ.get("APPDATA"), os.environ.get("LOCALAPPDATA")):
        if base:
            d = os.path.join(base, APP_NAME)
            try:
                os.makedirs(d, exist_ok=True)
                return d
            except OSError:
                continue
    d = os.path.join(os.path.expanduser("~"), "." + APP_NAME)
    os.makedirs(d, exist_ok=True)
    return d


def _writable(d: str) -> bool:
    try:
        os.makedirs(d, exist_ok=True)
        probe = os.path.join(d, f".sbw_{os.getpid()}")
        with open(probe, "wb") as f:
            f.write(b"1")
        os.remove(probe)
        return True
    except OSError:
        return False


def _user_download_dir() -> str | None:
    """优先读注册表里用户真正设置的「下载」文件夹（可能被移到 D 盘）。"""
    if os.name != "nt":
        return None
    try:
        import winreg
        key = winreg.OpenKey(
            winreg.HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders")
        for name in ("{374DE290-123F-4565-9164-39C4925E467B}", "Downloads"):
            try:
                val, _ = winreg.QueryValueEx(key, name)
            except OSError:
                continue
            val = os.path.expandvars(val)
            if val and os.path.isdir(val):
                winreg.CloseKey(key)
                return val
        winreg.CloseKey(key)
    except OSError:
        pass
    return None


def default_download_dir() -> str:
    """收件目录：固定 D:\\Downloads，不回退到系统「下载」路径。"""
    fixed = r"D:\Downloads"
    try:
        os.makedirs(fixed, exist_ok=True)
        return fixed
    except OSError:
        pass
    # 极端情况：D 盘不可用才退而求其次
    for d in (r"D:\下载", os.path.join(exe_dir(), "收到的文件")):
        try:
            os.makedirs(d, exist_ok=True)
            return d
        except OSError:
            continue
    home = os.path.expanduser("~")
    d = os.path.join(home, "ShareBridge")
    os.makedirs(d, exist_ok=True)
    return d


def human_size(n: int | float) -> str:
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} GB"


def new_token() -> str:
    return base64.urlsafe_b64encode(os.urandom(18)).decode("ascii").rstrip("=")


def local_ips() -> list[str]:
    ips: list[str] = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("8.8.8.8", 80))
            ips.append(s.getsockname()[0])
        finally:
            s.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if ip not in ips and not ip.startswith("127."):
                ips.append(ip)
    except OSError:
        pass
    return ips


def is_tailscale(ip: str) -> bool:
    try:
        a, b = ip.split(".")[:2]
        return a == "100" and 64 <= int(b) <= 127
    except (ValueError, IndexError):
        return False


def safe_filename(name: str, fallback: str = "file") -> str:
    name = (name or "").replace("\\", "/").split("/")[-1].strip()
    name = re.sub(r'[\x00-\x1f<>:"|?*]', "_", name)
    name = name.strip(". ")
    if not name:
        name = fallback
    if len(name) > 180:
        stem, ext = os.path.splitext(name)
        name = stem[: 180 - len(ext)] + ext
    return name


def unique_path(folder: str, name: str) -> str:
    stem, ext = os.path.splitext(name)
    cand = os.path.join(folder, name)
    i = 1
    while os.path.exists(cand):
        cand = os.path.join(folder, f"{stem} ({i}){ext}")
        i += 1
    return cand


# --------------------------------------------------------------------------- 配置
class Config:
    def __init__(self, home: str):
        self.path = os.path.join(home, "config.json")
        self._lock = threading.RLock()
        self.port = DEFAULT_PORT
        self.token = new_token()
        self.save_dir = default_download_dir()
        self.domain = ""
        self.log: list[dict] = []
        self.load()

    def load(self) -> None:
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                data = json.load(f)
            self.port = int(data.get("port", self.port))
            self.token = data.get("token") or self.token
            saved = data.get("save_dir") or ""
            # 用户改过目录就尊重它；没有或不可用则固定用 D:\Downloads
            if saved:
                try:
                    os.makedirs(saved, exist_ok=True)
                    self.save_dir = saved
                except OSError:
                    self.save_dir = default_download_dir()
            self.domain = data.get("domain") or ""
            self.log = list(data.get("log", []))[:400]
        except (OSError, ValueError):
            pass
        try:
            os.makedirs(self.save_dir, exist_ok=True)
        except OSError:
            self.save_dir = default_download_dir()
            os.makedirs(self.save_dir, exist_ok=True)
        self.save()  # 首次运行立刻落盘，保证令牌稳定（重启后快捷指令仍可用）

    def save(self) -> None:
        with self._lock:
            data = {
                "port": self.port,
                "token": self.token,
                "save_dir": self.save_dir,
                "domain": self.domain,
                "log": list(self.log[:400]),
            }
            tmp = f"{self.path}.{threading.get_ident()}.{uuid.uuid4().hex[:6]}.tmp"
            try:
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(data, f, ensure_ascii=False, indent=2)
                for attempt in range(3):
                    try:
                        os.replace(tmp, self.path)
                        return
                    except PermissionError:
                        if attempt < 2:
                            time.sleep(0.05 * (attempt + 1))
                        else:
                            raise
            except OSError:
                try:
                    if os.path.exists(tmp):
                        os.remove(tmp)
                except OSError:
                    pass


# --------------------------------------------------------------------------- HTTP 服务
class ShareServer:
    def __init__(self, cfg: Config, events: queue.Queue):
        self.cfg = cfg
        self.events = events
        self.httpd: ThreadingHTTPServer | None = None
        self.thread: threading.Thread | None = None
        self.port = cfg.port
        self._active: dict[str, dict] = {}
        self._active_lock = threading.Lock()
        self.chunks = ChunkStore(cfg)

    # -- 生命周期
    def start(self) -> None:
        handler = make_handler(self)
        # 严格绑定配置端口，绝不静默漂移到其他端口，避免与 Cloudflare Tunnel / 手机端配置失配
        try:
            self.httpd = ReusableThreadingHTTPServer(("0.0.0.0", self.cfg.port), handler)
            self.port = self.cfg.port
        except OSError as exc:
            self.httpd = None
            raise RuntimeError(
                f"端口 {self.cfg.port} 已被占用，请先关闭占用该端口的程序或已有 ShareBridge 实例：{exc}"
            )
        self.httpd.daemon_threads = True
        self.thread = threading.Thread(target=self.httpd.serve_forever, name="http", daemon=True)
        self.thread.start()
        self.emit("log", f"服务已启动，端口 {self.port}")

    def stop(self) -> None:
        if self.httpd:
            try:
                self.httpd.shutdown()
                self.httpd.server_close()
            except OSError:
                pass
            self.httpd = None
        self.emit("log", "服务已停止")

    @property
    def running(self) -> bool:
        return self.httpd is not None

    def emit(self, kind: str, payload) -> None:
        self.events.put((kind, payload))

    # -- 传输统计
    def begin(self, tid: str, name: str, total: int, source: str) -> None:
        with self._active_lock:
            self._active[tid] = {"name": name, "total": total, "done": 0, "source": source,
                                 "started": time.time()}
        self.emit("progress", {"id": tid, "name": name, "total": total, "done": 0, "source": source})

    def advance(self, tid: str, n: int) -> None:
        payload = None
        with self._active_lock:
            rec = self._active.get(tid)
            if not rec:
                return
            rec["done"] += n
            done, total, name = rec["done"], rec["total"], rec["name"]
            now = time.time()
            if now - rec.get("last", 0) > 0.15 or done >= total:
                rec["last"] = now
                payload = {"id": tid, "name": name, "total": total, "done": done,
                           "source": rec["source"]}
        if payload is not None:
            self.emit("progress", payload)

    def finish(self, tid: str) -> None:
        with self._active_lock:
            self._active.pop(tid, None)
        self.emit("progress", None)

    def record(self, entry: dict) -> None:
        with self.cfg._lock:
            self.cfg.log.insert(0, entry)
            del self.cfg.log[400:]
            self.cfg.save()
        self.emit("record", entry)

    def record_error(self, name: str, size: int, source: str, reason: str) -> None:
        """失败也要留痕，否则界面看起来像什么都没发生。"""
        entry = {"id": uuid.uuid4().hex, "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                 "name": name or "未知文件", "path": "", "size": size or 0,
                 "source": source or "手机", "status": "失败", "error": reason}
        self.record(entry)
        self.emit("log", f"接收失败：{name} — {reason}")

    def find_entry(self, eid: str) -> dict | None:
        with self.cfg._lock:
            for e in self.cfg.log:
                if e.get("id") == eid:
                    return dict(e)
        return None

    def delete_entry(self, eid: str, remove_file: bool = True) -> tuple[bool, str]:
        with self.cfg._lock:
            entry = None
            for e in self.cfg.log:
                if e.get("id") == eid:
                    entry = e
                    break
            if not entry:
                return False, "记录不存在"
            fp = entry.get("path") or ""
            if remove_file and fp and os.path.isfile(fp):
                try:
                    os.remove(fp)
                except OSError as exc:
                    return False, f"删除文件失败：{exc}"
            self.cfg.log = [e for e in self.cfg.log if e.get("id") != eid]
            self.cfg.save()
        self.emit("deleted", eid)
        return True, "已删除"


class Handler(BaseHTTPRequestHandler):
    server_version = f"{APP_NAME}/{VERSION}"
    protocol_version = "HTTP/1.1"
    owner: ShareServer  # 由 make_handler 注入

    # -- 日志静音到文件
    def log_message(self, fmt: str, *args) -> None:
        self.owner.emit("log", f"{self.address_string()} {fmt % args}")

    # -- 响应工具
    def _send(self, code: int, body: bytes, ctype: str = "application/json; charset=utf-8",
              extra: dict | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Access-Control-Allow-Origin", "*")
        if extra:
            for k, v in extra.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def json(self, code: int, obj: dict) -> None:
        self._send(code, json.dumps(obj, ensure_ascii=False).encode("utf-8"))

    def authorized(self) -> bool:
        hdr = self.headers.get("X-Token") or ""
        q = parse_qs(urlparse(self.path).query)
        tok = hdr or (q.get("token", [None])[0] or "")
        return bool(tok) and hmac.compare_digest(tok, self.owner.cfg.token)

    def _content_length(self) -> int | None:
        raw = self.headers.get("Content-Length")
        if raw is None or raw.strip() == "":
            return 0
        try:
            val = int(raw.strip())
            return val if val >= 0 else None
        except ValueError:
            return None

    # -- GET
    def do_GET(self) -> None:
        path = urlparse(self.path).path
        if (path == "/" or path.startswith("/?")) and self.command in ("GET", "HEAD"):
            self._send(200, WEB_UI.encode("utf-8"), "text/html; charset=utf-8")
            return
        if path == "/health":
            self.json(200, {"ok": True, "app": APP_NAME, "version": VERSION})
            return
        if not self.authorized():
            self.json(401, {"ok": False, "error": "缺少或错误的访问令牌"})
            return
        if path == "/api/info":
            self.json(200, {"ok": True, "app": APP_NAME, "version": VERSION,
                            "host": platform.node(), "save_dir": self.owner.cfg.save_dir})
            return
        if path == "/api/ping":
            self.json(200, {"ok": True, "host": platform.node(), "version": VERSION,
                            "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S")})
            return
        if path == "/api/uploads":
            items = []
            with self.owner.cfg._lock:
                snapshot = list(self.owner.cfg.log[:200])
            for e in snapshot:
                d = dict(e)
                d["exists"] = bool(d.get("path")) and os.path.exists(d.get("path", ""))
                items.append(d)
            self.json(200, {"ok": True, "items": items,
                            "save_dir": self.owner.cfg.save_dir})
            return
        if path == "/api/file":
            q = parse_qs(urlparse(self.path).query)
            fid = (q.get("id", [None]) or [None])[0]
            entry = self.owner.find_entry(fid or "")
            if not entry:
                self.json(404, {"ok": False, "error": "记录不存在"})
                return
            fp = entry.get("path") or ""
            if not fp or not os.path.isfile(fp):
                self.json(404, {"ok": False, "error": "文件已被移动或删除"})
                return
            self._send_file(fp)
            return
        self.json(404, {"ok": False, "error": "not found"})

    def _send_file(self, fp: str) -> None:
        """把文件回传给手机（支持 Range 便于预览）。"""
        import mimetypes
        try:
            size = os.path.getsize(fp)
        except OSError:
            self.json(404, {"ok": False, "error": "读取失败"})
            return
        ctype = mimetypes.guess_type(fp)[0] or "application/octet-stream"
        name = os.path.basename(fp)
        quoted = quote(name)
        start, end = 0, size - 1
        status = 200
        rng = self.headers.get("Range")
        if rng:
            m = re.match(r"bytes=(\d*)-(\d*)", rng.strip())
            if m:
                if m.group(1):
                    start = int(m.group(1))
                if m.group(2):
                    end = min(int(m.group(2)), size - 1)
                if start > end or start >= size:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                status = 206
        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Content-Disposition",
                         f"inline; filename*=UTF-8''{quoted}")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if self.command == "HEAD":
            return
        try:
            with open(fp, "rb") as f:
                f.seek(start)
                left = length
                while left > 0:
                    chunk = f.read(min(CHUNK, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)
        except (OSError, ConnectionError):
            pass

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_OPTIONS(self) -> None:
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers",
                         "X-Token, X-Filename, X-Title, X-Device, Content-Type")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, HEAD, OPTIONS")
        self.send_header("Content-Length", "0")
        self.end_headers()

    # -- POST
    def do_POST(self) -> None:
        path = urlparse(self.path).path
        # 任何请求先记一笔，便于诊断「请求到底有没有到」
        peer = self.client_address[0]
        size = self.headers.get("Content-Length") or "?"
        self.owner.emit("log", f"收到请求 {peer} {self.command} {path} 长度={size}")
        if not self.authorized():
            self.owner.emit("log", f"  被拒绝：令牌不匹配（{peer}）")
            self.owner.record_error("(未授权请求)", 0, peer,
                                    f"令牌不匹配，来自 {peer}。请在接收端窗口用「不同网络」那行地址")
            self.json(401, {"ok": False, "error": "缺少或错误的访问令牌（X-Token）"})
            return
        if path == "/api/chunk":
            q = parse_qs(urlparse(self.path).query)
            uid = (q.get("uploadId", [""])[0] or "").strip()
            name = unquote((q.get("name", ["file"])[0] or "file"))
            try:
                idx = int(q.get("index", ["0"])[0])
                total = int(q.get("total", ["1"])[0])
            except ValueError:
                self.json(400, {"ok": False, "error": "index/total 非法"})
                return
            if not uid:
                self.json(400, {"ok": False, "error": "缺少 uploadId"})
                return
            if total <= 0 or idx < 0 or idx >= total:
                self.json(400, {"ok": False, "error": "index/total 越界"})
                return
            length = self._content_length()
            if length is None or length <= 0:
                self.json(400, {"ok": False, "error": "空分块或 Content-Length 非法"})
                return
            data = self._read_body(length)
            try:
                info = self.owner.chunks.add(uid, idx, total, name, data)
            except ValueError as exc:
                self.json(400, {"ok": False, "error": str(exc)})
                return
            self.owner.emit("log", "分块 %d/%d 已收 (%s)" % (idx + 1, total, name))
            self.json(200, {"ok": True, **info})
            return
        if path == "/api/chunk/complete":
            q = parse_qs(urlparse(self.path).query)
            uid = (q.get("uploadId", [""])[0] or "").strip()
            source = self.headers.get("X-Device") or "浏览器"
            ok, payload = self.owner.chunks.complete(uid)
            if ok:
                info = json.loads(payload)
                entry = {"id": uuid.uuid4().hex,
                         "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                         "name": info["saved"], "path": info["path"],
                         "size": info["bytes"], "source": source, "status": "已完成"}
                self.owner.record(entry)
                self.json(200, {"ok": True, "saved": info["saved"],
                                "bytes": info["bytes"]})
            else:
                self.owner.record_error("(分块合并)", 0, source, payload)
                self.json(400, {"ok": False, "error": payload})
            return
        if path in ("/", "/upload", "/api/upload"):
            ctype = self.headers.get("Content-Type", "")
            if "multipart/form-data" in ctype:
                self.handle_multipart()
            else:
                self.handle_raw_upload()
        elif path == "/api/delete":
            clen = self._content_length()
            if clen is None:
                self.json(400, {"ok": False, "error": "Content-Length 非法"})
                return
            body = self._read_body(clen)
            try:
                data = json.loads(body.decode("utf-8") or "{}")
            except ValueError:
                data = {}
            ok, msg = self.owner.delete_entry(str(data.get("id") or ""),
                                              bool(data.get("remove_file", True)))
            self.json(200 if ok else 400, {"ok": ok, "message": msg})
        else:
            self.owner.emit("log", f"  未知路径 {path}")
            self.owner.record_error("(未知路径)", 0, peer, f"路径 {path} 不存在")
            self.json(404, {"ok": False, "error": "not found"})

    # -- 原始字节上传（iOS 快捷指令主通道）
    def handle_raw_upload(self) -> None:
        q = parse_qs(urlparse(self.path).query)
        name = (q.get("name", [None]) or [None])[0]
        if not name:
            raw = self.headers.get("X-Filename") or ""
            try:
                name = raw.encode("latin-1").decode("utf-8")
            except (UnicodeEncodeError, UnicodeDecodeError):
                name = raw
            name = unquote(name)
        title = self.headers.get("X-Title") or name or "未命名"
        try:
            title = title.encode("latin-1").decode("utf-8")
        except (UnicodeEncodeError, UnicodeDecodeError):
            pass
        total = self._content_length()
        if total is None or total <= 0:
            self.json(411, {"ok": False, "error": "缺少或非法的 Content-Length"})
            return
        self.stream_to_disk(total, name, unquote(title or ""))

    def stream_to_disk(self, total: int, name: str, title: str) -> None:
        cfg = self.owner.cfg
        safe = safe_filename(name, fallback="shared")
        tid = uuid.uuid4().hex
        source = self.headers.get("X-Device") or title or "手机"
        self.owner.begin(tid, safe, total, source)
        got = 0
        dest = ""
        # 先确保目录可写，早失败早报错（不要等传完才炸）
        try:
            os.makedirs(cfg.save_dir, exist_ok=True)
            probe = os.path.join(cfg.save_dir, f".sbprobe_{tid}")
            with open(probe, "wb") as f:
                f.write(b"1")
            os.remove(probe)
        except OSError as exc:
            self.owner.finish(tid)
            msg = (f"保存目录不可写：{cfg.save_dir}。请在接收端换一个保存位置"
                   f"（如 D:\\接收到的文件）。原始错误：{exc}")
            self.owner.record_error(safe, total, source, msg)
            self.json(500, {"ok": False, "error": msg})
            return
        try:
            dest = unique_path(cfg.save_dir, safe)
            with open(dest, "wb") as out:
                while got < total:
                    chunk = self.rfile.read(min(CHUNK, total - got))
                    if not chunk:
                        break
                    out.write(chunk)
                    got += len(chunk)
                    self.owner.advance(tid, len(chunk))
        except OSError as exc:
            self._discard(dest)
            self.owner.finish(tid)
            msg = f"写入失败：{exc}"
            self.owner.record_error(safe, total, source, msg)
            self.json(500, {"ok": False, "error": msg})
            return
        if got < total:
            self._discard(dest)
            self.owner.finish(tid)
            msg = f"接收不完整（收到 {human_size(got)} / 共 {human_size(total)}），可能对方网络中断"
            self.owner.record_error(safe, total, source, msg)
            self.json(400, {"ok": False, "error": msg})
            return
        entry = {"id": tid, "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                 "name": os.path.basename(dest), "path": dest, "size": got,
                 "source": source, "status": "已完成"}
        self.owner.record(entry)
        self.owner.finish(tid)
        self.json(200, {"ok": True, "saved": os.path.basename(dest), "bytes": got, "id": tid})

    @staticmethod
    def _discard(path: str) -> None:
        if path:
            try:
                os.remove(path)
            except OSError:
                pass

    # -- multipart（浏览器网页上传）
    def handle_multipart(self) -> None:
        ctype = self.headers.get("Content-Type", "")
        m = re.search(r"boundary=(?:\"([^\"]+)\"|([^;]+))", ctype)
        if "multipart/form-data" not in ctype or not m:
            self.json(400, {"ok": False, "error": "需要 multipart/form-data"})
            return
        boundary = (m.group(1) or m.group(2)).strip()
        total = self._content_length()
        if total is None or total <= 0:
            self.json(400, {"ok": False, "error": "空请求体或 Content-Length 非法"})
            return
        if total > MAX_MULTIPART_BYTES:
            self.json(413, {"ok": False, "error": "单次表单上传过大，请改用分块上传"})
            return
        raw = self._read_body(total)
        delim = b"--" + boundary.encode("latin-1")
        saved: list[dict] = []
        for part in raw.split(delim):
            # 只剥离 multipart 边界紧邻的一个前导和尾随 CRLF，绝不破坏文件末尾本身的换行符
            if part.startswith(b"\r\n"):
                part = part[2:]
            if part.endswith(b"\r\n"):
                part = part[:-2]
            if not part or part.startswith(b"--"):
                continue
            if b"\r\n\r\n" not in part:
                continue
            head, body = part.split(b"\r\n\r\n", 1)
            hm_ext = re.search(rb"filename\*=(?:UTF-8|utf-8)''([^;\r\n]+)", head)
            hm = re.search(rb'filename="([^"]*)"', head)
            if hm_ext and hm_ext.group(1).strip():
                fname = safe_filename(unquote(hm_ext.group(1).decode("utf-8", "replace")),
                                      fallback="file")
            elif hm and hm.group(1).strip():
                fname = safe_filename(unquote(hm.group(1).decode("utf-8", "replace")),
                                      fallback="file")
            else:
                # 纯文本分享（没有文件名）——存成带时间戳的 txt
                try:
                    text = body.decode("utf-8")
                except UnicodeDecodeError:
                    try:
                        text = body.decode("gbk")
                    except UnicodeDecodeError:
                        text = body.decode("utf-8", "replace")
                if not text.strip():
                    continue
                fname = f"文本 {datetime.now():%Y%m%d-%H%M%S}.txt"
                body = text.encode("utf-8")
            dest = unique_path(self.owner.cfg.save_dir, fname)
            try:
                os.makedirs(self.owner.cfg.save_dir, exist_ok=True)
                with open(dest, "wb") as f:
                    f.write(body)
            except OSError as exc:
                msg = (f"保存目录不可写：{self.owner.cfg.save_dir}。请点「保存目录」换一个位置。"
                       f"原始错误：{exc}")
                self.owner.record_error(fname, len(body), "浏览器", msg)
                self.json(500, {"ok": False, "error": msg})
                return
            entry = {"id": uuid.uuid4().hex, "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                     "name": os.path.basename(dest), "path": dest, "size": len(body),
                     "source": "浏览器", "status": "已完成"}
            self.owner.record(entry)
            saved.append({"name": os.path.basename(dest), "bytes": len(body)})
        if not saved:
            self.json(400, {"ok": False, "error": "没有收到文件字段"})
            return
        self.json(200, {"ok": True, "saved": saved})

    def _read_body(self, total: int) -> bytes:
        buf = bytearray()
        while len(buf) < total:
            chunk = self.rfile.read(min(CHUNK, total - len(buf)))
            if not chunk:
                break
            buf += chunk
        return bytes(buf)


def make_handler(owner: ShareServer):
    return type("BoundHandler", (Handler,), {"owner": owner})


# --------------------------------------------------------------------------- 网页上传页
WEB_UI = """<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="theme-color" content="#f6821f">
<title>ShareBridge</title>
<style>
:root{
  --bg:#f5f6f8; --card:#fff; --border:#e3e6ea; --head:#fafbfc;
  --fg:#1f2429; --mut:#6b7480; --orange:#f6821f; --orange-d:#e07012;
  --blue:#0051c3; --ok:#00a86b; --err:#d32f2f; --warn:#8a4b00; --warn-bg:#fff8f0;
}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent;min-width:0}
html,body{overflow-x:hidden}
html,body{margin:0}
body{padding:0 0 40px;font:15px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC",
  "Microsoft YaHei",sans-serif;background:var(--bg);color:var(--fg);min-height:100vh;
  -webkit-font-smoothing:antialiased}

/* 顶栏 */
.top{background:var(--card);border-bottom:1px solid var(--border);
  padding:14px 16px;display:flex;align-items:center;gap:10px;width:100%;
  position:sticky;top:0;z-index:10}
.mark{width:34px;height:34px;border-radius:9px;background:var(--orange);
  display:flex;align-items:center;justify-content:center;flex:none}
.mark svg{width:20px;height:20px}
.tt{font-size:16px;font-weight:650;letter-spacing:-.2px;line-height:1.2}
.ts{font-size:11.5px;color:var(--mut);margin-top:1px}
.dot{margin-left:auto;display:flex;align-items:center;gap:5px;
  font-size:12px;color:var(--mut)}
.dot i{width:7px;height:7px;border-radius:50%;background:var(--ok);
  box-shadow:0 0 0 3px rgba(0,168,107,.12)}
.dot.off i{background:var(--err);box-shadow:0 0 0 3px rgba(211,47,47,.12)}

.page{padding:14px 12px 0;box-sizing:border-box;width:auto;max-width:none;margin:0}
.card{background:var(--card);border:1px solid var(--border);border-radius:10px;
  padding:16px;margin:0 0 12px;overflow-wrap:anywhere;max-width:100%}
.h{font-size:13.5px;font-weight:650;margin:0 0 3px}
.hs{font-size:11.5px;color:var(--mut);margin:0 0 14px}

label.f{display:block;font-size:11.5px;color:var(--mut);margin:0 0 5px}

.field{display:flex;gap:8px}
input[type=text],input[type=password]{flex:1;min-width:0;padding:9px 11px;
  border:1px solid var(--border);border-radius:7px;background:#fff;color:var(--fg);
  font-size:14px;font-family:ui-monospace,Consolas,monospace;outline:none;
  transition:border-color .12s,box-shadow .12s}
input:focus{border-color:var(--blue);box-shadow:0 0 0 3px rgba(0,81,195,.1)}

.btn{border:1px solid var(--border);background:#fff;color:var(--fg);
  padding:9px 15px;border-radius:7px;font-size:13.5px;font-weight:550;
  cursor:pointer;white-space:nowrap;transition:.12s;font-family:inherit}
.btn:hover{background:#f2f4f7}
.btn:active{transform:scale(.985)}
.btn.primary{background:var(--orange);border-color:var(--orange);color:#fff;font-weight:600}
.btn.primary:hover{background:var(--orange-d);border-color:var(--orange-d)}
.row2{display:flex;gap:8px;margin-top:12px}
.row2 .btn{flex:1;width:auto}
.btn.danger{color:var(--err);border-color:#f0d2d2}
.btn.danger:hover{background:#fff6f5}
.btn.sm{padding:6px 11px;font-size:12.5px}
.btn:disabled{opacity:.5;cursor:default;transform:none}

.drop{margin-top:12px;border:1.5px dashed #cfd5dd;border-radius:9px;
  padding:26px 14px;text-align:center;color:var(--mut);font-size:13.5px;
  cursor:pointer;transition:.15s;background:#fcfdfe}
.drop.hot{border-color:var(--orange);background:var(--warn-bg);color:var(--warn)}
.drop b{color:var(--fg);font-weight:600}

.bar{height:4px;background:#eef1f5;border-radius:99px;overflow:hidden;
  margin-top:12px;display:none}
.bar>i{display:block;height:100%;width:0;background:var(--orange);
  transition:width .18s;border-radius:99px}

.tip{font-size:12px;margin-top:10px;min-height:17px;color:var(--mut)}
.tip.ok{color:var(--ok)} .tip.err{color:var(--err)}

.hl{margin-top:14px;background:var(--warn-bg);border:1px solid #f6e3cd;
  border-radius:7px;padding:9px 11px;font-size:12px;color:var(--warn);
  display:none;line-height:1.55;word-break:break-word;overflow-wrap:anywhere}
.hl b{font-weight:600}
.hl code{display:block;margin-top:3px;font-family:ui-monospace,Consolas,monospace;
  font-size:12px;word-break:break-all;overflow-wrap:anywhere}

/* 列表头 */
.lhead{display:flex;align-items:baseline;gap:8px;margin-bottom:2px}
.lhead .h{margin:0}
.count{font-size:11.5px;color:var(--mut);font-weight:400}
.lhead .btn{margin-left:auto}

ul{list-style:none;margin:0;padding:0}
li.row{display:flex;gap:10px;align-items:center;padding:11px 0;
  border-bottom:1px solid #eff1f4}
li.row:last-child{border-bottom:0;padding-bottom:2px}
.ico{width:32px;height:32px;border-radius:7px;background:#f2f4f7;flex:none;
  display:flex;align-items:center;justify-content:center;font-size:13px}
.info{min-width:0;flex:1}
.nm{font-size:13.5px;font-weight:550;word-break:break-all;line-height:1.35}
.mt{font-size:11.5px;color:var(--mut);margin-top:2px}
.mt.err{color:var(--err)} .mt.warn{color:#b26a00}
.acts{display:flex;gap:6px;flex:none}
.empty{text-align:center;color:var(--mut);font-size:13px;padding:26px 0}
.spin{display:inline-block;width:13px;height:13px;border:2px solid #dde2e8;
  border-top-color:var(--orange);border-radius:50%;animation:sp .7s linear infinite;
  vertical-align:-2px;margin-right:7px}
@keyframes sp{to{transform:rotate(360deg)}}
</style></head><body>

<div class="top">
  <div class="mark">
    <svg viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="2"
         stroke-linecap="round"><path d="M4 9h11M4 9l3-3M4 9l3 3"/>
      <path d="M20 15H9M20 15l-3-3M20 15l-3 3"/></svg>
  </div>
  <div>
    <div class="tt">ShareBridge</div>
    <div class="ts">在设备之间传文件</div>
  </div>
  <div class="dot" id="dot"><i></i><span id="dotx">未连接</span></div>
</div>

<div class="page">

  <div class="card">
    <div class="h">连接令牌</div>
    <div class="hs">在接收端窗口点「令牌」旁的复制，粘贴到这里，只需一次</div>
    <div class="field">
      <input id="tok" type="password" placeholder="粘贴令牌">
      <button class="btn primary sm" id="save">保存</button>
    </div>
    <div class="hl" id="dom"></div>
  </div>

  <div class="card">
    <div class="h">发送文件</div>
    <div class="hs">点击选择文件，支持一次选多个</div>
    <div class="drop" id="drop"><b>选择文件</b>
      <div style="margin-top:6px;font-size:11.5px;color:var(--mut)">
        照片、视频、文档都可以
      </div>
    </div>
    <input id="pick" type="file" multiple hidden>
    <div class="bar" id="bar"><i></i></div>
    <div class="row2" id="sendrow">
      <button class="btn primary" id="send">发送到接收端</button>
    </div>
    <div class="row2" id="cancelrow" style="display:none">
      <button class="btn danger" id="cancelUp">取消上传</button>
      <button class="btn" id="clearSel">清空已选</button>
    </div>
    <div class="tip" id="tip"></div>
  </div>

  <div class="card">
    <div class="lhead">
      <div class="h">已收到的文件</div>
      <span class="count" id="cnt"></span>
      <button class="btn sm" id="refresh">刷新</button>
    </div>
    <ul id="list"><li class="empty"><span class="spin"></span>正在加载…</li></ul>
  </div>

</div>

<script>
const $=s=>document.querySelector(s);
const tok=$("#tok"),drop=$("#drop"),pick=$("#pick"),bar=$("#bar"),list=$("#list");
const tip=$("#tip"),cnt=$("#cnt");
let files=[], tipTimer=null, poll=null;

tok.value=localStorage.getItem("sb-token")||"";
tok.oninput=()=>localStorage.setItem("sb-token",tok.value.trim());

function esc(s){return String(s==null?"":s).replace(/[&<>"']/g,
  c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));}

function fmt(n){n=+n||0;const u=["B","KB","MB","GB"];let i=0;
  while(n>=1024&&i<3){n/=1024;i++} return (i?n.toFixed(1):n)+" "+u[i];}

function say(msg,kind){
  tip.textContent=msg||"";
  tip.className="tip"+(kind?" "+kind:"");
  clearTimeout(tipTimer);
  if(msg) tipTimer=setTimeout(()=>{tip.textContent="";tip.className="tip";},6000);
}

const T=()=>tok.value.trim();

async function ping(){
  if(!T()){$("#dot").className="dot";$("#dotx").textContent="未连接";return;}
  try{
    const r=await fetch("/api/ping",{headers:{"X-Token":T()}});
    $("#dot").className="dot"+(r.ok?"":" off");
    $("#dotx").textContent=r.ok?"已连接":"令牌无效";
  }catch(e){
    $("#dot").className="dot off";$("#dotx").textContent="连不上接收端";
  }
}

function fileUrl(id){
  return "/api/file?id="+encodeURIComponent(id)+"&token="+encodeURIComponent(T());
}

function iconFor(name){
  const e=(name||"").split(".").pop().toLowerCase();
  if(["jpg","jpeg","png","gif","webp","heic","bmp"].includes(e)) return "🖼";
  if(["pdf"].includes(e)) return "📕";
  if(["doc","docx"].includes(e)) return "📄";
  if(["xls","xlsx","csv"].includes(e)) return "📊";
  if(["ppt","pptx"].includes(e)) return "📽";
  if(["zip","rar","7z","tar","gz"].includes(e)) return "🗜";
  if(["mp4","mov","avi","mkv"].includes(e)) return "🎬";
  if(["mp3","wav","m4a","flac"].includes(e)) return "🎵";
  if(["txt","md","log"].includes(e)) return "📝";
  if(["apk","exe","msi"].includes(e)) return "📦";
  return "📄";
}

async function loadHistory(){
  if(!T()){
    list.innerHTML='<li class="empty">先在上面填写令牌，再点「保存」</li>';
    cnt.textContent="";return;
  }
  try{
    const ctl=new AbortController();
    const timer=setTimeout(()=>ctl.abort(),8000);
    let r;
    try{
      r=await fetch("/api/uploads",{headers:{"X-Token":T()},signal:ctl.signal});
    } finally { clearTimeout(timer); }
    if(!r.ok){
      list.innerHTML='<li class="empty">令牌不对，读不到记录</li>';
      cnt.textContent="";return;
    }
    const d=await r.json();
    const items=d.items||[];
    cnt.textContent=items.length?("· "+items.length):"";
    if(!items.length){
      list.innerHTML='<li class="empty">还没有收到过文件</li>';return;
    }
    list.innerHTML=items.map(it=>{
      const bad=it.status==="失败";
      const gone=!bad && it.exists===false;
      const acts=bad
        ? `<button class="btn sm danger" data-del="${it.id}">删除</button>`
        : `<a class="btn sm" href="${fileUrl(it.id)}" target="_blank" rel="noopener">查看</a>
           <button class="btn sm danger" data-del="${it.id}">删除</button>`;
      const sub=bad
        ? `<div class="mt err">${esc(it.error||"传输失败")}</div>`
        : (gone? `<div class="mt warn">接收端上已被移走</div>`
                : `<div class="mt">${esc(it.time)} · ${fmt(it.size)} · ${esc(it.source||"")}</div>`);
      return `<li class="row">
        <div class="ico">${iconFor(it.name)}</div>
        <div class="info"><div class="nm">${esc(it.name)}</div>${sub}</div>
        <div class="acts">${acts}</div>
      </li>`;
    }).join("");
    list.querySelectorAll("[data-del]").forEach(b=>{
      b.onclick=()=>delOne(b.getAttribute("data-del"),b);
    });
  }catch(e){
    const msg = (e && e.name === "AbortError")
      ? "请求超时，点「刷新」重试"
      : ("读取失败：" + (e && e.message ? e.message : "未知错误"));
    list.innerHTML='<li class="empty">'+esc(msg)+'</li>';
  }
}

async function delOne(id,btn){
  if(!confirm("删除？接收端的文件会一起删掉。"))return;
  btn.disabled=true;
  try{
    const r=await fetch("/api/delete",{method:"POST",
      headers:{"X-Token":T(),"Content-Type":"application/json"},
      body:JSON.stringify({id:id,remove_file:true})});
    const d=await r.json();
    if(d.ok){say("已删除","ok");loadHistory();}
    else{say(d.message||"删除失败","err");btn.disabled=false;}
  }catch(e){say("删除失败："+e.message,"err");btn.disabled=false;}
}

// ---------- 上传 ----------
drop.onclick=()=>pick.click();
pick.onchange=()=>{add([...pick.files],"picker");pick.value="";};
["dragenter","dragover"].forEach(e=>drop.addEventListener(e,ev=>{
  ev.preventDefault();drop.classList.add("hot");}));
["dragleave","drop"].forEach(e=>drop.addEventListener(e,ev=>{
  ev.preventDefault();drop.classList.remove("hot");}));
drop.addEventListener("drop",ev=>add([...ev.dataTransfer.files]));

function add(fs,source){
  const bad=[];
  fs.forEach(f=>{
    // size=0 或异常 → Safari 未能读取（常见于相册大视频）
    if(!f.size || f.size===0){
      bad.push(f.name||"未命名");
      return;
    }
    if(!files.some(x=>x.name===f.name&&x.size===f.size)) files.push(f);
  });
  renderPick();
  if(bad.length){
    say("有 "+bad.length+" 个文件读不到内容。"
      + "大视频建议先用「文件」App 打开后分享，或压缩后再传。","err");
  }
}
function renderPick(){
  if(!files.length){
    drop.innerHTML='<b>选择文件</b>'
      + '<div style="margin-top:6px;font-size:11.5px;color:var(--mut)">'
      + '照片、视频、文档都可以</div>';
    return;
  }
  const total=files.reduce((a,f)=>a+f.size,0);
  const big=total>90*1024*1024;
  drop.innerHTML=files.map(f=>`${esc(f.name)} <span style="color:var(--mut)">${fmt(f.size)}</span>`).join("<br>")
    + `<div style="margin-top:8px;font-size:12px">共 ${files.length} 个 · ${fmt(total)}　点此重新选择</div>`
        + (big?`<div style="margin-top:6px;font-size:12px;color:var(--warn)">
        文件较大，将自动分块上传（局域网 32MB/块），期间请勿关闭页面</div>`:"");
}

// ---------- 分块上传（突破 Cloudflare 100MB 限制）----------
// Cloudflare 单次请求 100 秒超时；实测上行约 30KB/s
// 1MB 块 ≈ 34 秒，留足余量；局域网用大块提速
// 实测（200MB，千兆局域网）：8MB=151MB/s, 16MB=210MB/s, 32MB=218MB/s, 64MB=210MB/s
// 32MB 最快；公网保持 1MB，确保在 Cloudflare 100 秒超时内完成
const CHUNK=1024*1024;        // 公网 1MB（30KB/s 上行约 34 秒，安全）
const CHUNK_LAN=32*1024*1024; // 局域网 32MB（实测最优）
const THRESHOLD=90*1024*1024; // 超过 90MB 走分块
const IS_LAN=/^(localhost|127[.]|192[.]168[.]|10[.])/.test(location.hostname);

// 全局取消标记与本轮所有 XHR
let cancelFlag=false;
const activeXHR=new Set();

function abortAll(){
  cancelFlag=true;
  activeXHR.forEach(x=>{ try{x.abort();}catch(e){} });
  activeXHR.clear();
}

function putChunk(url,blob,token,onProgress){
  return new Promise((res,rej)=>{
    if(cancelFlag){ rej(new Error("已取消")); return; }
    const x=new XMLHttpRequest();
    activeXHR.add(x);
    x.open("POST",url);
    x.setRequestHeader("X-Token",token);
    x.upload.onprogress=e=>{ if(e.lengthComputable) onProgress(e.loaded,e.total); };
    const fin=()=>{ activeXHR.delete(x); };
    x.onload=()=>{ fin(); let r={};try{r=JSON.parse(x.responseText);}catch(e){}
                   (x.status===200&&r.ok)?res(r):rej(new Error(r.error||("HTTP "+x.status))); };
    x.onerror=()=>{ fin(); rej(new Error(cancelFlag?"已取消":"网络错误")); };
    x.onabort=()=>{ fin(); rej(new Error("已取消")); };
    x.send(blob);
  });
}

function uid(){
  const a=new Uint8Array(12); crypto.getRandomValues(a);
  return Array.from(a).map(b=>b.toString(16).padStart(2,"0")).join("");
}

async function uploadChunked(file,token,onFileProgress){
  const chunkSize = IS_LAN ? CHUNK_LAN : CHUNK;
  const total=Math.ceil(file.size/chunkSize);
  const id=uid();
  const name=encodeURIComponent(file.name);
  const RETRY=3;
  for(let i=0;i<total;i++){
    const start=i*chunkSize;
    const blob=file.slice(start,Math.min(start+chunkSize,file.size));
    const url=`/api/chunk?uploadId=${id}&index=${i}&total=${total}&name=${name}`;
    let lastErr=null, ok=false;
    for(let attempt=1; attempt<=RETRY; attempt++){
      try{
        await putChunk(url,blob,token,(loaded)=>{
          onFileProgress(start+loaded,file.size);
        });
        ok=true; break;
      }catch(e){
        lastErr=e;
        if(cancelFlag) throw new Error("已取消");
        if(attempt<RETRY) await new Promise(r=>setTimeout(r,1500*attempt));
      }
    }
    if(!ok) throw new Error(`第 ${i+1}/${total} 块失败：${lastErr?lastErr.message:""}`);
  }
  const r=await fetch(`/api/chunk/complete?uploadId=${id}`,{
    method:"POST",headers:{"X-Token":token}});
  const d=await r.json();
  if(!d.ok) throw new Error(d.error||"合并失败");
  return d;
}

$("#send").onclick=async()=>{
  const token=T();
  if(!token){say("先填写上面的令牌","err");return;}
  if(!files.length){say("先选择要上传的文件","err");return;}
  const btn=$("#send");
  cancelFlag=false;
  btn.disabled=true;btn.textContent="上传中…";
  bar.style.display="block";bar.firstElementChild.style.width="0%";
  $("#sendrow").style.display="none";
  $("#cancelrow").style.display="flex";
  say("");

  const done=(msg,kind)=>{
    bar.style.display="none";
    btn.disabled=false;btn.textContent="发送到接收端";
    $("#sendrow").style.display="";
    $("#cancelrow").style.display="none";
    say(msg,kind);
  };

  const totalBytes=files.reduce((a,f)=>a+f.size,0);
  const setBar=(v)=>bar.firstElementChild.style.width=(v*100).toFixed(1)+"%";

  try{
    if(totalBytes>THRESHOLD){
      // ---- 分块模式 ----
      let doneBytes=0;
      for(const f of files){
        if(cancelFlag) throw new Error("已取消");
        btn.textContent=`上传中 ${files.indexOf(f)+1}/${files.length}`;
        const base=doneBytes;
        await uploadChunked(f,token,(loaded)=>{
          setBar((base+loaded)/totalBytes);
        });
        doneBytes+=f.size;
      }
      if(cancelFlag) throw new Error("已取消");
      done(`已保存 ${files.length} 个文件（分块上传）`,"ok");
      files=[];renderPick();loadHistory();
      return;
    }

    // ---- 普通模式（一次性）----
    const fd=new FormData();
    files.forEach((f,i)=>fd.append("file"+i,f,f.name));
    const xhr=new XMLHttpRequest();
    activeXHR.add(xhr);
    xhr.open("POST","/api/upload");
    xhr.setRequestHeader("X-Token",token);
    xhr.upload.onprogress=e=>{ if(e.lengthComputable) setBar(e.loaded/e.total); };
    xhr.onload=()=>{
      activeXHR.delete(xhr);
      if(cancelFlag){ done("已取消上传","err"); return; }
      let r={};try{r=JSON.parse(xhr.responseText);}catch(e){}
      if(r.ok){
        const names=(r.saved||[]).map(s=>s.name).join("、");
        done("已保存到接收端："+names,"ok");
        files=[];renderPick();loadHistory();
      }else{
        done("失败："+(r.error||("HTTP "+xhr.status)),"err");
      }
    };
    xhr.onerror=()=>{ activeXHR.delete(xhr);
      done(cancelFlag?"已取消上传":"网络错误，检查两台设备是否都联网","err"); };
    xhr.onabort=()=>{ activeXHR.delete(xhr); done("已取消上传","err"); };
    xhr.send(fd);
  }catch(e){
    done(e.message==="已取消"?"已取消上传":("失败："+e.message),"err");
  }
};

// 取消上传
$("#cancelUp").onclick=()=>{
  abortAll();
  say("正在取消…","err");
};

// 清空已选文件
$("#clearSel").onclick=()=>{
  if(!files.length){ say("没有已选文件"); return; }
  files=[]; renderPick();
  say("已清空选择");
};

$("#save").onclick=()=>{
  localStorage.setItem("sb-token",T());
  const dom=localStorage.getItem("sb-domain")||location.host;
  say("令牌已保存","ok");
  ping();loadHistory();
};
$("#refresh").onclick=()=>{loadHistory();say("已刷新","ok");};

// 显示当前访问地址，并说明它属于哪种网络
(function(){
  const host=location.host.split(":")[0];
  const el=$("#dom");
  el.style.display="block";
  const isLan=/^(localhost|127[.]|192[.]168[.]|10[.])/.test(host)
    || /^172[.](1[6-9]|2\d|3[01])[.]/.test(host);
  el.innerHTML=(isLan
    ? "你正通过局域网地址访问，只适合同一网络"
    : "你正通过公网域名访问，任何网络都能用")
    + `<code>${esc(location.protocol+"//"+location.host)}</code>`;
})();

// 启动：先立刻给出明确状态，避免停在"正在加载"
(function init(){
  const t=T();
  if(!t){
    list.innerHTML='<li class="empty">先在上面填写令牌，再点「保存」</li>';
    cnt.textContent="";
    setStatus("idle");
    return;
  }
  ping();
  loadHistory();
  setStatus("loading");
  // 8 秒兜底：无论网络如何都不再显示"正在加载"
  setTimeout(()=>{
    if(list.querySelector(".spin")){
      list.innerHTML='<li class="empty">读取较慢或失败，点「刷新」重试</li>';
    }
  }, 8000);
})();

function setStatus(s){
  const d=$("#dot"), x=$("#dotx");
  if(s==="idle"){ d.className="dot off"; x.textContent="未连接"; }
  else if(s==="loading"){ d.className="dot"; x.textContent="连接中"; }
}

poll=setInterval(()=>{if(T())ping();},15000);
document.addEventListener("visibilitychange",()=>{
  if(!document.hidden&&T()){ping();loadHistory();}
});
</script></body></html>
"""


# --------------------------------------------------------------------------- 公网隧道
# --------------------------------------------------------------------------- 图形界面
# 仪表台配色：墨底 + 琥珀读数 + 一股青色数据流。
BG = "#f5f6f8"
CARD = "#ffffff"
BORDER = "#e6e9ed"
HEAD = "#fafbfc"
HOVER = "#f2f4f7"
FG = "#1f2429"
MUT = "#6b7480"
ORANGE = "#f6821f"
ORANGE_H = "#e07012"
BLUE = "#0051c3"
OK = "#00a86b"
ERR = "#d32f2f"


class App:
    def __init__(self, cfg: Config, headless: bool = False, silent: bool = False):
        self.cfg = cfg
        self.events: queue.Queue = queue.Queue()
        self.server = ShareServer(cfg, self.events)
        self.headless = headless
        self.silent = silent
        self.rows: dict[str, str] = {}
        self.row_entries: dict[str, dict] = {}
        self.tray = None
        if not headless:
            self.build_ui()
            if silent:
                self._go_silent()
        self.server.start()
        self.pump()

    def _go_silent(self) -> None:
        """静默模式：隐藏主窗口，只在托盘留一个图标。

        托盘建不起来时必须把窗口放回来，否则进程还在跑但用户完全看不到，
        只能去任务管理器杀进程。
        """
        try:
            self.tray = TrayIcon(self)
            self.tray.start()
        except Exception as exc:
            self.append_log(f"托盘图标创建失败：{exc}")
            self.tray = None

        if self.tray is not None and getattr(self.tray, "ok", False):
            try:
                self.root.withdraw()
            except Exception:
                pass
        else:
            self.append_log("托盘不可用，改为显示窗口")
            try:
                self.root.deiconify()
            except Exception:
                pass

    # -- 界面
    def _rounded_rect(self, canvas, x1, y1, x2, y2, r, **kw):
        import tkinter as tk
        pts = [
            x1 + r, y1, x2 - r, y1, x2, y1, x2, y1 + r,
            x2, y2 - r, x2, y2, x2 - r, y2, x1 + r, y2,
            x1, y2, x1, y2 - r, x1, y1 + r, x1, y1,
        ]
        return canvas.create_polygon(pts, smooth=True, **kw)

    def _mkbtn(self, parent, text, command, kind="secondary", width=None, bg=None):
        """扁平按钮：primary=橙底白字，secondary=白底细边。"""
        import tkinter as tk
        cfg = {
            "primary": (ORANGE, "#ffffff", ORANGE_H),
            "secondary": (CARD, FG, HOVER),
            "ghost": (BG, FG, HOVER),
            "danger": (CARD, ERR, "#fff1f0"),
            "link": (CARD, BLUE, "#eef4ff"),
        }[kind]
        b = tk.Button(parent, text=text, command=command,
                      bg=cfg[0], fg=cfg[1], activebackground=cfg[2],
                      activeforeground=cfg[1], bd=0, relief="flat",
                      highlightthickness=0, cursor="hand2",
                      font=("Microsoft YaHei UI", 9),
                      padx=14, pady=6)
        if width:
            b.configure(width=width)
        return b

    def _bordered(self, parent, text, command, kind="secondary", width=None):
        """带 1px 边框的按钮（外面套一层边框色 Frame）。"""
        import tkinter as tk
        wrap = tk.Frame(parent, bg=BORDER)
        b = self._mkbtn(wrap, text, command, kind, width)
        b.pack(fill="both", expand=True, padx=1, pady=1)
        wrap.btn = b
        return wrap

    def build_ui(self) -> None:
        import tkinter as tk
        from tkinter import ttk

        self.tk = tk
        self.root = tk.Tk()
        self.root.title("ShareBridge")
        # 按系统 DPI 缩放界面，保证在缩放屏上既清晰又大小合适
        try:
            dpi = self.root.winfo_fpixels("1i")  # 每英寸像素
            self.scale = max(1.0, dpi / 96.0)
        except Exception:
            self.scale = 1.0
        if self.scale > 1.05:
            try:
                self.root.tk.call("tk", "scaling", dpi / 72.0)
            except Exception:
                pass
        base_w, base_h = 960, 700
        self.root.geometry(f"{int(base_w * self.scale)}x{int(base_h * self.scale)}")
        self.root.minsize(int(840 * self.scale), int(620 * self.scale))
        self.root.configure(bg=BG)

        F = "Microsoft YaHei UI"
        M = "Consolas"
        PX = 22

        style = ttk.Style(self.root)
        try:
            style.theme_use("clam")
        except tk.TclError:
            pass
        style.configure(".", background=BG, foreground=FG)
        style.configure("TFrame", background=BG)
        style.configure("Card.TFrame", background=CARD)
        style.configure("TLabel", background=CARD, foreground=FG, font=(F, 10))
        style.configure("Muted.TLabel", background=CARD, foreground=MUT, font=(F, 9))
        style.configure("Page.TLabel", background=BG, foreground=MUT, font=(F, 9))
        style.configure("H1.TLabel", background=CARD, foreground=FG, font=(F, 15, "bold"))
        style.configure("H2.TLabel", background=CARD, foreground=FG, font=(F, 10, "bold"))

        style.configure("TEntry", fieldbackground="#ffffff", background="#ffffff",
                        foreground=FG, bordercolor=BORDER, lightcolor=BORDER,
                        darkcolor=BORDER, insertcolor=FG, padding=6)
        style.map("TEntry", bordercolor=[("focus", BLUE)])

        style.configure("TButton", font=(F, 9), padding=(12, 6),
                        background=CARD, foreground=FG, borderwidth=1,
                        bordercolor=BORDER, relief="flat")
        style.map("TButton",
                  background=[("active", HOVER)],
                  bordercolor=[("active", "#c9ced6")])

        style.configure("Treeview", background=CARD, fieldbackground=CARD,
                        foreground=FG, rowheight=32, borderwidth=0, font=(F, 10))
        style.layout("Treeview", [("Treeview.treearea", {"sticky": "nswe"})])
        style.configure("Treeview.Heading", background=HEAD, foreground=MUT,
                        font=(F, 9), borderwidth=0, relief="flat", padding=(8, 9))
        style.map("Treeview.Heading", background=[("active", HEAD)])
        style.map("Treeview", background=[("selected", "#e8f0fe")],
                  foreground=[("selected", FG)])

        style.configure("TScrollbar", background="#d9dde3", troughcolor=CARD,
                        borderwidth=0, arrowsize=0, width=10)
        style.map("TScrollbar", background=[("active", "#c2c8d0")])

        style.configure("TProgressbar", background=ORANGE, troughcolor="#eef1f5",
                        bordercolor="#eef1f5", darkcolor=ORANGE, lightcolor=ORANGE,
                        borderwidth=0, thickness=4)

        root = self.root

        # ================= 顶栏 =================
        top = tk.Frame(root, bg=CARD)
        top.pack(fill="x")
        tk.Frame(root, bg=BORDER, height=1).pack(fill="x")

        logo = tk.Canvas(top, width=34, height=34, bg=CARD, highlightthickness=0)
        logo.pack(side="left", padx=(PX, 10), pady=14)
        self._rounded_rect(logo, 1, 1, 33, 33, 9, fill=ORANGE, outline="")
        logo.create_arc(9, 12, 25, 24, start=200, extent=140, style="arc",
                        outline="#ffffff", width=2)
        logo.create_arc(9, 16, 25, 28, start=20, extent=140, style="arc",
                        outline="#ffffff", width=2)

        tbox = tk.Frame(top, bg=CARD)
        tbox.pack(side="left", pady=14)
        tk.Label(tbox, text="ShareBridge", bg=CARD, fg=FG,
                 font=(F, 13, "bold")).pack(anchor="w")
        tk.Label(tbox, text="设备之间传文件", bg=CARD, fg=MUT,
                 font=(F, 9)).pack(anchor="w")

        right = tk.Frame(top, bg=CARD)
        right.pack(side="right", padx=PX, pady=14)
        self.btn_toggle = self._bordered(right, "停止服务", self.toggle_server, width=8)
        self.btn_toggle.pack(side="right")
        swrap = tk.Frame(right, bg=CARD)
        swrap.pack(side="right", padx=(0, 14))
        self.state_dot = tk.Label(swrap, text="●", bg=CARD, fg=OK, font=(F, 10))
        self.state_dot.pack(side="left")
        self.state_text = tk.Label(swrap, text="运行中", bg=CARD, fg=MUT, font=(F, 9))
        self.state_text.pack(side="left", padx=(4, 0))

        # ================= 页面 =================
        page = tk.Frame(root, bg=BG)
        page.pack(fill="both", expand=True, padx=PX, pady=(16, 0))

        def card(parent, padx=18, pady=16):
            wrap = tk.Frame(parent, bg=BORDER)
            inner = tk.Frame(wrap, bg=CARD)
            inner.pack(fill="both", expand=True, padx=1, pady=1)
            body = tk.Frame(inner, bg=CARD)
            body.pack(fill="both", expand=True, padx=padx, pady=pady)
            return wrap, body

        # ---- 连接卡片
        c1, b1 = card(page)
        c1.pack(fill="x")

        r1 = tk.Frame(b1, bg=CARD)
        r1.pack(fill="x")
        tk.Label(r1, text="接收地址", bg=CARD, fg=FG,
                 font=(F, 11, "bold")).pack(side="left")
        tk.Label(r1, text="在另一台设备的浏览器里打开即可", bg=CARD, fg=MUT,
                 font=(F, 9)).pack(side="left", padx=10)

        # 地址行一：同一网络（局域网）
        row = tk.Frame(b1, bg=CARD)
        row.pack(fill="x", pady=(12, 0))
        tk.Label(row, text="同一网络", bg=CARD, fg=MUT,
                 font=(F, 9), width=8, anchor="w").pack(side="left")
        self.url_var = tk.StringVar(value="—")
        abox = tk.Frame(row, bg=BORDER)
        abox.pack(side="left", fill="x", expand=True, padx=(6, 8))
        self.url_entry = tk.Entry(abox, textvariable=self.url_var, bd=0, relief="flat",
                                  bg="#fbfcfd", fg=FG, readonlybackground="#fbfcfd",
                                  font=(M, 12), insertbackground=FG)
        self.url_entry.pack(fill="x", padx=1, pady=1, ipady=6)
        self.url_entry.configure(state="readonly")
        self._bordered(row, "复制", lambda: self.copy(self.url_var.get()), width=6).pack(side="left")

        # 地址行二：不同网络（固定域名）
        row1b = tk.Frame(b1, bg=CARD)
        row1b.pack(fill="x", pady=(8, 0))
        tk.Label(row1b, text="不同网络", bg=CARD, fg=MUT,
                 font=(F, 9), width=8, anchor="w").pack(side="left")
        self.pub_url_var = tk.StringVar(value="—")
        pbox = tk.Frame(row1b, bg=BORDER)
        pbox.pack(side="left", fill="x", expand=True, padx=(6, 8))
        self.pub_entry = tk.Entry(pbox, textvariable=self.pub_url_var, bd=0, relief="flat",
                                  bg="#fbfcfd", fg=BLUE, readonlybackground="#fbfcfd",
                                  font=(M, 12), insertbackground=FG)
        self.pub_entry.pack(fill="x", padx=1, pady=1, ipady=6)
        self.pub_entry.configure(state="readonly")
        self._bordered(row1b, "复制",
                       lambda: self.copy(self.pub_url_var.get()), width=6).pack(side="left")

        # 固定域名说明条（紧贴「不同网络」这一行）
        self.public_var = tk.StringVar(value="")
        self.public_strip = tk.Frame(b1, bg="#fff8f0")
        self.public_lbl = tk.Label(self.public_strip, textvariable=self.public_var,
                                   bg="#fff8f0", fg="#8a4b00", font=(F, 9), anchor="w")
        self.public_lbl.pack(side="left", padx=10, pady=6)

        # 令牌行
        row2 = tk.Frame(b1, bg=CARD)
        row2.pack(fill="x", pady=(8, 0))
        tk.Label(row2, text="令牌", bg=CARD, fg=MUT,
                 font=(F, 9), width=8, anchor="w").pack(side="left")
        self.token_var = tk.StringVar(value="—")
        tbox2 = tk.Frame(row2, bg=BORDER)
        tbox2.pack(side="left", fill="x", expand=True, padx=(6, 8))
        self.tok_entry = tk.Entry(tbox2, textvariable=self.token_var, bd=0, relief="flat",
                                  bg="#fbfcfd", fg=FG, readonlybackground="#fbfcfd",
                                  font=(M, 11), insertbackground=FG)
        self.tok_entry.pack(fill="x", padx=1, pady=1, ipady=6)
        self.tok_entry.configure(state="readonly")
        self._bordered(row2, "复制", lambda: self.copy(self.cfg.token), width=6).pack(side="left")
        self._bordered(row2, "更换", self.reset_token, width=6).pack(side="left", padx=(6, 0))

        # ---- 两栏：收件位置 / 外网与维护
        two = tk.Frame(page, bg=BG)
        two.pack(fill="x", pady=(12, 0))

        c2, b2 = card(two)
        c2.pack(side="left", fill="both", expand=True)
        tk.Label(b2, text="文件保存到", bg=CARD, fg=FG, font=(F, 10, "bold")).pack(anchor="w")
        self.dir_lbl = tk.Label(b2, text=self.cfg.save_dir, bg=CARD, fg=MUT,
                                font=(F, 9), anchor="w", justify="left", wraplength=430)
        self.dir_lbl.pack(anchor="w", pady=(4, 10))
        drow = tk.Frame(b2, bg=CARD)
        drow.pack(anchor="w")
        self._bordered(drow, "更改", self.change_dir, width=7).pack(side="left")
        self._bordered(drow, "恢复默认", self.reset_dir, width=9).pack(side="left", padx=(8, 0))
        self._bordered(drow, "打开文件夹", self.open_dir, width=10).pack(side="left", padx=(8, 0))

        c3, b3 = card(two)
        c3.pack(side="left", fill="both", expand=True, padx=(12, 0))
        tk.Label(b3, text="连接检查", bg=CARD, fg=FG, font=(F, 10, "bold")).pack(anchor="w")
        tk.Label(b3, text="其他设备连不上时，先放行防火墙", bg=CARD, fg=MUT,
                 font=(F, 9)).pack(anchor="w", pady=(4, 10))
        self._bordered(b3, "放行防火墙", self.fix_firewall, width=12).pack(anchor="w")

        # ---- 记录卡片
        c4, b4 = card(page, padx=0, pady=0)
        c4.pack(fill="both", expand=True, pady=(12, 0))

        # 标签页行
        tabbar = tk.Frame(b4, bg=CARD)
        tabbar.pack(fill="x", padx=18, pady=(10, 0))
        self.count_var = tk.StringVar(value="传输记录")
        self.tab_rec = tk.Label(tabbar, textvariable=self.count_var, bg=CARD, fg=FG,
                                font=(F, 10, "bold"), cursor="hand2")
        self.tab_rec.pack(side="left", pady=(0, 8))
        self.tab_log = tk.Label(tabbar, text="运行日志", bg=CARD, fg=MUT,
                                font=(F, 10), cursor="hand2")
        self.tab_log.pack(side="left", padx=(20, 0), pady=(0, 8))
        self.tab_rec.bind("<Button-1>", lambda e: self.show_tab("rec"))
        self.tab_log.bind("<Button-1>", lambda e: self.show_tab("log"))

        # 右侧操作
        ops = tk.Frame(tabbar, bg=CARD)
        ops.pack(side="right", pady=(0, 6))
        self._bordered(ops, "全选", self.select_all, width=5).pack(side="left")
        self._bordered(ops, "清空选择", self.clear_selection, width=8).pack(side="left", padx=(8, 0))
        self._bordered(ops, "删除所选", self.delete_selected, kind="danger", width=8).pack(side="left", padx=(8, 0))

        # 选中态操作栏（选中后才显示）
        self.selbar = tk.Frame(b4, bg="#eef4ff")
        self.sel_label = tk.Label(self.selbar, text="", bg="#eef4ff", fg=BLUE,
                                  font=(F, 9, "bold"))
        self.sel_label.pack(side="left", padx=12, pady=7)
        self._bordered(self.selbar, "打开", self.open_selected, width=6).pack(side="right", padx=(6, 10), pady=5)
        self._bordered(self.selbar, "在文件夹中显示", self.reveal_selected, width=12).pack(side="right", padx=(6, 0), pady=5)
        self._bordered(self.selbar, "删除所选", self.delete_selected, kind="danger", width=8).pack(side="right", padx=(6, 0), pady=5)

        tk.Frame(b4, bg=BORDER, height=1).pack(fill="x")

        self.status_var = tk.StringVar(value="")
        self.tree = ttk.Treeview(b4, columns=("time", "source", "name", "size", "status"),
                                 show="headings", selectmode="extended")
        sc = getattr(self, "scale", 1.0)
        for c, t, w, a, stretch in (("time", "时间", 165, "w", False),
                                    ("source", "来源", 95, "w", False),
                                    ("name", "文件名", 300, "w", True),
                                    ("size", "大小", 95, "e", False),
                                    ("status", "状态", 85, "w", False)):
            self.tree.heading(c, text=t, anchor=a)
            self.tree.column(c, width=int(w * sc), anchor=a, stretch=stretch,
                             minwidth=int(56 * sc))
        self.tree.tag_configure("odd", background="#fbfcfd")
        self.tree.tag_configure("fail", foreground=ERR, background="#fff6f5")
        self.tree.tag_configure("done", foreground=FG)

        vsb = ttk.Scrollbar(b4, orient="vertical", command=self.tree.yview)
        self.tree.configure(yscrollcommand=vsb.set)
        vsb.pack(side="right", fill="y")
        self.tree.pack(side="left", fill="both", expand=True, padx=(0, 0))

        # 日志视图
        self.logbox = tk.Text(b4, bg=CARD, fg="#3b4048", bd=0, relief="flat",
                              wrap="word", font=(M, 9), padx=18, pady=10,
                              state="disabled")
        self.log_win = None

        self.tree.bind("<Double-1>", self.open_selected)
        self.tree.bind("<Button-3>", self._show_menu)
        self.tree.bind("<<TreeviewSelect>>", self._on_select)
        self.tree.bind("<Delete>", lambda e: self.delete_selected())
        self.tree.bind("<Control-a>", self._select_all)
        self.tree.bind("<Control-A>", self._select_all)

        # ---- 底栏
        foot = tk.Frame(root, bg=BG)
        foot.pack(fill="x", padx=PX, pady=(10, 14))
        self.prog = ttk.Progressbar(foot, mode="determinate", maximum=100)
        self.prog.pack_forget()
        self.prog_var = tk.StringVar(value="空闲")
        self.prog_label = tk.Label(foot, textvariable=self.prog_var, bg=BG, fg=MUT,
                                   font=(F, 9), anchor="e")
        self.prog_label.pack(side="right", padx=(10, 0))
        self.tab_state = "rec"

        for e in self.cfg.log:
            self.insert_row(e, count_it=False)
        self._update_count()
        self.refresh_endpoints()
        # 点窗口关闭按钮 → 收进托盘，而不是退出程序
        self.root.protocol("WM_DELETE_WINDOW", self.hide_to_tray)

    def show_tab(self, which: str) -> None:
        self.tab_state = which
        if which == "rec":
            self.logbox.pack_forget()
            self.tree.pack(side="left", fill="both", expand=True)
            self.tab_rec.config(fg=FG, font=("Microsoft YaHei UI", 10, "bold"))
            self.tab_log.config(fg=MUT, font=("Microsoft YaHei UI", 10))
        else:
            self.tree.pack_forget()
            self.logbox.pack(fill="both", expand=True)
            self.tab_rec.config(fg=MUT, font=("Microsoft YaHei UI", 10))
            self.tab_log.config(fg=FG, font=("Microsoft YaHei UI", 10, "bold"))
            lines = getattr(self, "_log_lines", [])
            self.logbox.configure(state="normal")
            self.logbox.delete("1.0", "end")
            self.logbox.insert("end", "\n".join(lines[-500:]))
            self.logbox.see("end")
            self.logbox.configure(state="disabled")

    def show_logs(self) -> None:
        self.show_tab("log")

    def _update_count(self) -> None:
        n = len(self.tree.get_children())
        self.count_var.set(f"传输记录 · {n}" if n else "传输记录")

    # -- 操作
    def copy(self, text: str) -> None:
        try:
            self.root.clipboard_clear()
            self.root.clipboard_append(text)
            self.status_var.set("已复制到剪贴板")
        except Exception:
            pass

    def _update_public_hint(self) -> None:
        """第二行：不在同一网络时用的固定域名。"""
        dom = getattr(self.cfg, "domain", "") or ""
        if dom:
            self.pub_url_var.set(f"https://{dom}")
            self.public_var.set(f"用这个域名，任何网络都能传")
            if not self.public_strip.winfo_ismapped():
                self.public_strip.pack(fill="x", pady=(10, 0))
        else:
            self.pub_url_var.set("—（未配置域名）")
            self.public_var.set("")
            self.public_strip.pack_forget()

    def refresh_endpoints(self) -> None:
        ips = [ip for ip in local_ips() if not ip.startswith("169.254.")]
        lan = [ip for ip in ips if not is_tailscale(ip)]
        ts = [ip for ip in ips if is_tailscale(ip)]
        ordered = lan + ts
        primary = ordered[0] if ordered else "127.0.0.1"
        self.url_var.set(f"http://{primary}:{self.server.port}")
        self.server.lan_url = self.url_var.get()
        extra = [f"http://{ip}:{self.server.port}" for ip in ordered[1:4] if ip]
        if ts and not extra:
            extra.append("已接入 Tailscale，异地可直接连")
        self.status_var.set("   ".join(extra) if extra else "")
        self.token_var.set(self.cfg.token)
        self.dir_lbl.config(text=self.cfg.save_dir)
        self._update_public_hint()

    def reset_token(self) -> None:
        if not self.headless:
            from tkinter import messagebox
            if not messagebox.askyesno("重置令牌", "重置后其他设备需要重新填入令牌，确定吗？"):
                return
        self.cfg.token = new_token()
        self.cfg.save()
        self.refresh_endpoints()
        self.append_log("访问令牌已重置")

    def change_dir(self) -> None:
        from tkinter import filedialog
        d = filedialog.askdirectory(initialdir=self.cfg.save_dir or r"D:\Downloads",
                                    title="选择收件目录")
        if d:
            self.cfg.save_dir = os.path.normpath(d)
            os.makedirs(self.cfg.save_dir, exist_ok=True)
            self.cfg.save()
            self.dir_lbl.config(text=self.cfg.save_dir)
            self.append_log(f"收件目录已改为 {self.cfg.save_dir}")

    def reset_dir(self) -> None:
        """恢复为固定的 D:\\Downloads。"""
        target = r"D:\Downloads"
        try:
            os.makedirs(target, exist_ok=True)
        except OSError as exc:
            self.append_log(f"无法创建 {target}：{exc}")
            return
        self.cfg.save_dir = target
        self.cfg.save()
        self.dir_lbl.config(text=self.cfg.save_dir)
        self.append_log("收件目录已恢复为 D:\\Downloads")

    def fix_firewall(self) -> None:
        """为端口加一条入站放行规则（需要管理员权限）。"""
        if not self.headless:
            from tkinter import messagebox
            if not messagebox.askyesno("放行防火墙",
                                       "将向 Windows 防火墙添加一条入站允许规则，"
                                       "用于手机访问本机端口。通常需要管理员权限，继续吗？"):
                return
        port = self.server.port
        ps = (
            f"New-NetFirewallRule -DisplayName 'ShareBridge ({port})' "
            f"-Direction Inbound -Action Allow -Protocol TCP -LocalPort {port} "
            f"-Profile Private,Domain -ErrorAction Stop | Out-Null"
        )
        try:
            proc = subprocess.run(
                ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
                 f"Start-Process powershell -Verb RunAs -Wait -WindowStyle Hidden "
                 f"-ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-Command',"
                 f"'{ps}'"],
                capture_output=True, timeout=180)
            ok = proc.returncode == 0
            self.append_log(f"防火墙规则: {'已添加' if ok else '未完成（可能被取消）'}")
            if not self.headless:
                from tkinter import messagebox
                messagebox.showinfo("放行防火墙",
                                    "已请求添加放行规则。" if ok else
                                    "未添加（可能取消或被系统拒绝）。\n也可以手动允许 ShareBridge 访问专用网络。")
        except Exception as exc:  # noqa: BLE001
            self.append_log(f"防火墙设置失败: {exc}")

    def open_dir(self) -> None:
        os.makedirs(self.cfg.save_dir, exist_ok=True)
        try:
            os.startfile(self.cfg.save_dir)  # type: ignore[attr-defined]
        except Exception:
            subprocess.Popen(["explorer", self.cfg.save_dir])

    def open_selected(self, _evt=None) -> None:
        sel = self.tree.selection()
        if not sel:
            self.status_var.set("先选中一条记录")
            return
        path = self.rows.get(sel[0], "")
        if not path:
            self.status_var.set("这条记录没有文件（失败或已删除）")
            return
        if not os.path.exists(path):
            self.status_var.set("文件已被移动或删除")
            return
        try:
            os.startfile(path)  # type: ignore[attr-defined]
        except Exception:
            self.reveal_path(path)

    def reveal_selected(self) -> None:
        sel = self.tree.selection()
        if not sel:
            self.status_var.set("先选中一条记录")
            return
        path = self.rows.get(sel[0], "")
        if path and os.path.exists(path):
            self.reveal_path(path)
        else:
            self.open_dir()

    def reveal_path(self, path: str) -> None:
        try:
            subprocess.Popen(["explorer", "/select,", os.path.normpath(path)])
        except Exception:
            self.open_dir()

    def delete_selected(self) -> None:
        sel = list(self.tree.selection())
        if not sel:
            self.status_var.set("先选中要删除的记录（可按住 Ctrl 或 Shift 多选）")
            return
        from tkinter import messagebox
        entries = [self.row_entries.get(i) for i in sel]
        entries = [e for e in entries if e]
        if not entries:
            return
        has_file = [e for e in entries
                    if e.get("path") and os.path.exists(e.get("path", ""))]
        if len(entries) == 1:
            name = entries[0].get("name", "")
            msg = f"删除「{name}」" + ("，文件也会从磁盘删除？" if has_file else "？")
        else:
            msg = (f"删除 {len(entries)} 条记录？"
                   + (f"其中 {len(has_file)} 个文件会从磁盘删除。" if has_file else ""))
        if not messagebox.askyesno("删除", msg):
            return
        done, failed = 0, []
        for iid, ent in zip(sel, entries):
            eid = ent.get("id", "")
            remove = bool(ent.get("path")) and os.path.exists(ent.get("path", ""))
            ok, text = self.server.delete_entry(eid, remove_file=remove)
            if ok:
                try:
                    self.tree.delete(iid)
                except Exception:
                    pass
                self.rows.pop(iid, None)
                self.row_entries.pop(iid, None)
                done += 1
            else:
                failed.append(f"{ent.get('name', '')}: {text}")
        self._update_count()
        if failed:
            messagebox.showwarning("部分删除失败", "\n".join(failed[:6]))
        self.status_var.set(f"已删除 {done} 条" + (f"，{len(failed)} 条失败" if failed else ""))

    def _select_all(self, _evt=None):
        self.tree.selection_set(self.tree.get_children())
        return "break"

    def select_all(self) -> None:
        """全选当前记录。"""
        self._select_all()

    def clear_selection(self) -> None:
        self.tree.selection_remove(*self.tree.selection())

    def _on_select(self, _evt=None) -> None:
        sel = self.tree.selection()
        n = len(sel)
        # 选中态操作栏
        if n == 0:
            self.selbar.pack_forget()
            self.status_var.set("")
            return
        self.sel_label.config(text=f"已选 {n} 项")
        if not self.selbar.winfo_ismapped():
            self.selbar.pack(fill="x", padx=0, pady=(0, 0), before=self.tree)
        if n > 1:
            self.status_var.set(f"已选 {n} 项")
            return
        ent = self.row_entries.get(sel[0], {})
        name = ent.get("name", "")
        if ent.get("error"):
            self.status_var.set(f"失败：{ent.get('error', '')[:50]}")
        elif name:
            self.status_var.set(f"已选：{name}")

    def _show_menu(self, evt) -> None:
        from tkinter import Menu
        iid = self.tree.identify_row(evt.y)
        if not iid:
            return
        # 右键点在已选中的行上时保留多选，否则只选该行
        if iid not in self.tree.selection():
            self.tree.selection_set(iid)
        m = Menu(self.root, tearoff=0)
        n = len(self.tree.selection())
        m.add_command(label="打开文件", command=self.open_selected)
        m.add_command(label="在文件夹中显示", command=self.reveal_selected)
        m.add_separator()
        m.add_command(label="删除…", command=self.delete_selected)
        if n > 1:
            m.add_separator()
            m.add_command(label=f"全选（共 {len(self.tree.get_children())} 项）",
                          command=self._select_all)
        try:
            m.tk_popup(evt.x_root, evt.y_root)
        finally:
            m.grab_release()

    def toggle_server(self) -> None:
        if self.server.running:
            self.server.stop()
            self.btn_toggle.btn.config(text="启动")
            self.state_dot.config(fg=ERR)
            self.state_text.config(text="已停止")
            self.status_var.set("服务已停止")
            self.prog_var.set("已停止")
        else:
            try:
                self.server.start()
            except RuntimeError as exc:
                self.append_log(str(exc))
                self.status_var.set(str(exc)[:60])
                return
            self.btn_toggle.btn.config(text="停止")
            self.state_dot.config(fg=OK)
            self.state_text.config(text="运行中")
            self.refresh_endpoints()
            self.prog_var.set("空闲")

    def _show_tray_menu(self) -> None:
        """托盘右键菜单（在主循环中执行，安全）。"""
        import tkinter as tk
        try:
            # 保证主窗口是"活"的，Tk 菜单需要有效的主窗口
            self.root.update_idletasks()
        except Exception:
            pass
        try:
            m = tk.Menu(self.root, tearoff=0)
            m.add_command(label="打开界面", command=self._tray_open)
            m.add_command(label="打开保存文件夹", command=self.open_dir)
            m.add_separator()
            m.add_command(label="复制访问地址",
                          command=lambda: self.copy(self.url_var.get()))
            m.add_command(label="复制令牌", command=lambda: self.copy(self.cfg.token))
            m.add_separator()
            m.add_command(label="重启服务", command=self._tray_restart)
            m.add_separator()
            m.add_command(label="退出", command=self._tray_quit)
            pos = self.root.winfo_pointerxy()
            try:
                m.tk_popup(pos[0], pos[1])
            finally:
                m.grab_release()
        except Exception as exc:
            self.append_log("托盘菜单失败：%s" % exc)

    def _tray_open(self) -> None:
        try:
            self.root.deiconify()
            self.root.lift()
            self.root.focus_force()
        except Exception:
            pass

    def _tray_restart(self) -> None:
        try:
            self.server.stop()
            self.server.start()
            self.refresh_endpoints()
            self.append_log("服务已重启")
        except Exception as exc:
            self.append_log("重启失败：%s" % exc)

    def _tray_quit(self) -> None:
        try:
            if getattr(self, "tray", None):
                self.tray.remove()
        except Exception:
            pass
        try:
            self.on_close()
        except Exception:
            os._exit(0)

    def hide_to_tray(self) -> None:
        """把窗口收进托盘（服务继续运行）。

        托盘是懒创建的：正常启动（不带 --silent）时 __init__ 不会建托盘，
        只有第一次点 X 才建。这样不点 X 的用户不会在托盘里多一个图标。

        以前这里直接判断 tray 是否可用，没建过就必然弹「无法最小化」——
        也就是说正常启动的用户永远收不进托盘（原版 bug，非图标改动引起）。
        """
        # 第一次收托盘时才创建，失败也只会失败一次
        if not getattr(self, "tray", None):
            try:
                self.tray = TrayIcon(self)
                self.tray.start()
            except Exception as exc:
                self.append_log(f"托盘图标创建失败：{exc}")
                self.tray = None

        if self.tray is not None and getattr(self.tray, "ok", False):
            try:
                self.root.withdraw()
            except Exception:
                pass
            return

        # 托盘真的不可用（例如系统禁止通知区域图标）时，不隐藏窗口，
        # 否则用户没法把窗口找回来
        try:
            self.root.deiconify()
        except Exception:
            pass
        try:
            from tkinter import messagebox
            messagebox.showwarning("无法最小化",
                                   "托盘图标不可用，窗口将保持显示。")
        except Exception:
            pass

    def on_close(self) -> None:
        try:
            if getattr(self, "tray", None):
                self.tray.remove()
        except Exception:
            pass
        self.cfg.log = self.cfg.log[:400]
        self.cfg.save()
        self.server.stop()
        self.root.destroy()

    # -- 事件泵
    def append_log(self, text: str) -> None:
        if self.headless:
            print(text, flush=True)
            return
        if not hasattr(self, "_log_lines"):
            self._log_lines: list[str] = []
        line = f"[{datetime.now():%H:%M:%S}] {text}"
        self._log_lines.append(line)
        del self._log_lines[:-600]
        if getattr(self, "logbox", None) and self.logbox.winfo_exists():
            self.logbox.configure(state="normal")
            self.logbox.insert("end", line + "\n")
            self.logbox.see("end")
            self.logbox.configure(state="disabled")

    def insert_row(self, e: dict, count_it: bool = True) -> None:
        failed = e.get("status") == "失败"
        iid = self.tree.insert("", 0, values=(e.get("time", ""), e.get("source", ""),
                                              e.get("name", ""), human_size(e.get("size", 0)),
                                              e.get("status", "")),
                               tags=("fail",) if failed else ("done",))
        self.rows[iid] = e.get("path", "")
        self.row_entries[iid] = e
        if failed:
            self.status_var.set(f"失败：{e.get('error', '')[:44]}")
        else:
            self.status_var.set(f"刚收到 {e.get('name', '')}")
        if count_it:
            self._update_count()

    def pump(self) -> None:
        try:
            while True:
                kind, payload = self.events.get_nowait()
                if kind == "log":
                    self.append_log(str(payload))
                elif kind == "record":
                    if not self.headless:
                        self.insert_row(payload)
                elif kind == "deleted":
                    if not self.headless:
                        for iid, ent in list(self.row_entries.items()):
                            if ent.get("id") == payload:
                                try:
                                    self.tree.delete(iid)
                                except Exception:
                                    pass
                                self.rows.pop(iid, None)
                                self.row_entries.pop(iid, None)
                                break
                elif kind == "progress":
                    if self.headless:
                        continue
                    if payload is None:
                        self.prog_var.set("空闲")
                        self.prog["value"] = 0
                        self.prog.pack_forget()
                    else:
                        tot = payload.get("total") or 1
                        pct = min(100.0, payload.get("done", 0) * 100.0 / tot)
                        if not self.prog.winfo_ismapped():
                            self.prog.pack(side="left", fill="x", expand=True,
                                           pady=(10, 0), before=self.prog_label)
                        self.prog["value"] = pct
                        self.prog_var.set(f"{payload.get('name','')[:16]} "
                                          f"{human_size(payload.get('done',0))}/{human_size(tot)}")
        except queue.Empty:
            pass
        if not self.headless:
            self.root.after(120, self.pump)



# --------------------------------------------------------------------------- 分块上传
class ChunkStore:
    """按 uploadId 累积分块，全部到齐后合并。"""

    def __init__(self, cfg):
        self.cfg = cfg
        self.root = os.path.join(app_home(), "chunks")
        os.makedirs(self.root, exist_ok=True)
        self._lock = threading.Lock()
        self._last_gc = 0.0
        self.cleanup_expired()

    def _dir(self, uid: str) -> str:
        safe = "".join(c for c in uid if c.isalnum() or c in "-_")[:64]
        if not safe:
            raise ValueError("uploadId 非法")
        return os.path.join(self.root, safe)

    def cleanup_expired(self) -> None:
        now = time.time()
        if now - self._last_gc < 600:
            return
        self._last_gc = now
        try:
            for name in os.listdir(self.root):
                p = os.path.join(self.root, name)
                if not os.path.isdir(p):
                    continue
                try:
                    if now - os.path.getmtime(p) > CHUNK_TTL_SECONDS:
                        shutil.rmtree(p, ignore_errors=True)
                except OSError:
                    pass
        except OSError:
            pass

    def add(self, uid: str, index: int, total: int, name: str, data: bytes) -> dict:
        if total <= 0 or index < 0 or index >= total:
            raise ValueError("index/total 越界")
        with self._lock:
            self.cleanup_expired()
            d = self._dir(uid)
            os.makedirs(d, exist_ok=True)
            # 记录元信息
            meta = os.path.join(d, "meta.json")
            if not os.path.isfile(meta):
                with open(meta, "w", encoding="utf-8") as f:
                    json.dump({"name": name, "total": total}, f, ensure_ascii=False)
            part = os.path.join(d, "part_%06d" % index)
            with open(part, "wb") as f:
                f.write(data)
            got = len([p for p in os.listdir(d) if p.startswith("part_")])
            return {"received": got, "total": total}

    def complete(self, uid: str) -> tuple[bool, str]:
        with self._lock:
            try:
                d = self._dir(uid)
            except ValueError as exc:
                return False, str(exc)
            if not os.path.isdir(d):
                return False, "找不到该上传任务"
            meta_path = os.path.join(d, "meta.json")
            if not os.path.isfile(meta_path):
                return False, "缺少元信息"
            with open(meta_path, encoding="utf-8") as f:
                meta = json.load(f)
            total = int(meta.get("total") or 0)
            name = meta.get("name") or "file"
            parts = sorted(p for p in os.listdir(d) if p.startswith("part_"))
            if total <= 0 or len(parts) < total:
                return False, "分块不完整：%d/%d" % (len(parts), total)
            os.makedirs(self.cfg.save_dir, exist_ok=True)
            safe = safe_filename(name, fallback="file")
            dest = unique_path(self.cfg.save_dir, safe)
            size = 0
            try:
                with open(dest, "wb") as out:
                    for p in parts:
                        with open(os.path.join(d, p), "rb") as src:
                            while True:
                                buf = src.read(1024 * 1024)
                                if not buf:
                                    break
                                out.write(buf)
                                size += len(buf)
            except OSError as exc:
                try:
                    os.remove(dest)
                except OSError:
                    pass
                return False, "合并失败：%s" % exc
            shutil.rmtree(d, ignore_errors=True)
            return True, json.dumps({"saved": os.path.basename(dest), "bytes": size,
                                     "path": dest}, ensure_ascii=False)

    def abort(self, uid: str) -> None:
        with self._lock:
            try:
                d = self._dir(uid)
            except ValueError:
                return
            shutil.rmtree(d, ignore_errors=True)


# --------------------------------------------------------------------------- 托盘（pystray）
class TrayIcon:
    """基于 pystray 的托盘图标，运行在独立线程，不干扰 Tk 消息循环。"""

    def __init__(self, app):
        self.app = app
        self.icon = None
        self.ok = False
        self._thread = None

    def _load_image(self):
        """载入托盘图片：优先用 app_tray.png，其次 ico，最后画一个。"""
        from PIL import Image, ImageDraw
        base = exe_dir()
        for name in ("app_tray.png", "app.png", "app_tray.ico", "app.ico"):
            p = os.path.join(base, name)
            if not os.path.isfile(p):
                continue
            try:
                im = Image.open(p)
                if getattr(im, "n_frames", 1) > 1:
                    im.seek(0)
                return im.convert("RGBA").resize((64, 64), Image.LANCZOS)
            except Exception:
                continue
        # 兜底：画一个蓝底双向箭头
        im = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
        d = ImageDraw.Draw(im)
        d.rounded_rectangle([0, 0, 63, 63], radius=10, fill=(64, 130, 255, 255))
        d.line([(12, 24), (44, 24)], fill=(255, 255, 255, 255), width=5)
        d.polygon([(54, 24), (42, 16), (42, 32)], fill=(255, 255, 255, 255))
        d.line([(20, 40), (52, 40)], fill=(200, 225, 255, 255), width=5)
        d.polygon([(10, 40), (22, 32), (22, 48)], fill=(200, 225, 255, 255))
        return im

    def _build_menu(self):
        import pystray
        return pystray.Menu(
            pystray.MenuItem("打开界面", self._on_open, default=True),
            pystray.MenuItem("打开保存文件夹", self._on_open_dir),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("复制访问地址", self._on_copy_url),
            pystray.MenuItem("复制令牌", self._on_copy_token),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("重启服务", self._on_restart),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("退出", self._on_quit),
        )

    # ---- 菜单回调（全部转交 Tk 主线程执行，避免跨线程操作 UI）
    def _ui_call(self, fn, *args):
        try:
            self.app.root.after(0, lambda: fn(*args))
        except Exception:
            pass

    def _on_open(self, icon=None, item=None):
        self._ui_call(self.app._tray_open)

    def _on_open_dir(self, icon=None, item=None):
        self._ui_call(self.app.open_dir)

    def _on_copy_url(self, icon=None, item=None):
        self._ui_call(lambda: self.app.copy(self.app.url_var.get()))

    def _on_copy_token(self, icon=None, item=None):
        self._ui_call(lambda: self.app.copy(self.app.cfg.token))

    def _on_restart(self, icon=None, item=None):
        self._ui_call(self.app._tray_restart)

    def _on_quit(self, icon=None, item=None):
        try:
            self.icon.stop()
        except Exception:
            pass
        self._ui_call(self.app._tray_quit)

    # ---- 生命周期
    def start(self) -> bool:
        try:
            import pystray
            import threading
            img = self._load_image()
            self.icon = pystray.Icon(
                "ShareBridge", img, "ShareBridge 运行中", self._build_menu())
            self._thread = threading.Thread(
                target=self._run, name="tray", daemon=True)
            self._thread.start()
            self.ok = True
            return True
        except Exception as exc:
            try:
                self.app.append_log("托盘启动失败：%s" % exc)
            except Exception:
                pass
            return False

    def _run(self):
        try:
            self.icon.run()
        except Exception as exc:
            try:
                self.app.append_log("托盘运行异常：%s" % exc)
            except Exception:
                pass
            self.ok = False

    def remove(self) -> None:
        try:
            if self.icon:
                self.icon.stop()
        except Exception:
            pass
        self.ok = False


# --------------------------------------------------------------------------- 入口
def enable_dpi_awareness() -> None:
    """让窗口按物理像素渲染，避免系统缩放把文字拉糊。必须在创建 Tk 之前调用。"""
    if os.name != "nt":
        return
    try:
        import ctypes
        # 每显示器 DPI 感知（Win10+），最清晰
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
            return
        except (AttributeError, OSError):
            pass
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(1)
            return
        except (AttributeError, OSError):
            pass
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass


_SINGLE_INSTANCE_MUTEX = None


def acquire_single_instance(port: int) -> bool:
    """Windows 单实例互斥锁，防止双开导致端口冲突或静默漂移。"""
    global _SINGLE_INSTANCE_MUTEX
    if os.name != "nt":
        return True
    try:
        import ctypes
        kernel32 = ctypes.windll.kernel32
        name = f"Local\\ShareBridge_SingleInstance_{port}"
        handle = kernel32.CreateMutexW(None, False, name)
        if not handle:
            return True
        if kernel32.GetLastError() == 183:  # ERROR_ALREADY_EXISTS
            kernel32.CloseHandle(handle)
            return False
        _SINGLE_INSTANCE_MUTEX = handle
        return True
    except Exception:
        return True


def main() -> int:
    args = sys.argv[1:]
    headless = "--headless" in args
    silent = ("--silent" in args) or ("--tray" in args) or ("--minimized" in args)
    if "--port" in args:
        try:
            os.environ["SHAREBRIDGE_PORT"] = args[args.index("--port") + 1]
        except IndexError:
            pass
    enable_dpi_awareness()
    cfg = Config(app_home())
    if os.environ.get("SHAREBRIDGE_PORT"):
        cfg.port = int(os.environ["SHAREBRIDGE_PORT"])
    if not acquire_single_instance(cfg.port):
        if not headless and not silent:
            try:
                import tkinter as tk
                from tkinter import messagebox
                r = tk.Tk()
                r.withdraw()
                messagebox.showinfo(APP_TITLE, f"ShareBridge 已在运行中（端口 {cfg.port}），无需重复启动。")
                r.destroy()
            except Exception:
                pass
        return 0
    app = App(cfg, headless=headless, silent=silent)
    if headless:
        print(f"ShareBridge {VERSION} listening on {cfg.save_dir}", flush=True)
        try:
            while True:
                time.sleep(1)
        except KeyboardInterrupt:
            app.server.stop()
        return 0
    app.root.mainloop()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        with open(os.path.join(app_home(), "crash.log"), "a", encoding="utf-8") as f:
            f.write(f"\n==== {datetime.now()} ====\n{traceback.format_exc()}")
        raise
