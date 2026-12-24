"""模拟主机回环：登录、协商、画面、键鼠、丢包、断网、主机断开和重连。只用 127.0.0.1 和合成画面。

用法：loopback.py <media_host> <probe>
"""
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import random
import re
import secrets
import select
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import traceback

import ed25519

HERE = Path(__file__).resolve().parent
CODE = "ABC234"


class Proxy(threading.Thread):
    """在两端之间转发 UDP，可丢包或断网。"""

    def __init__(self, target, loss):
        super().__init__(daemon=True)
        self.target, self.loss = ("127.0.0.1", target), loss
        self.front, self.back = (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(2))
        for s in (self.front, self.back):
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
            s.bind(("127.0.0.1", 0))
        self.port = self.front.getsockname()[1]
        self.client, self.down, self.stopped = None, False, False
        self.random = random.Random(7)

    def run(self):
        while not self.stopped:
            for s in select.select([self.front, self.back], [], [], 0.1)[0]:
                try:
                    data, source = s.recvfrom(65536)
                except OSError:
                    continue
                if s is self.front:
                    self.client = source
                if self.down or self.random.random() < self.loss:
                    continue
                if s is self.front:
                    self.back.sendto(data, self.target)
                elif self.client:
                    self.front.sendto(data, self.client)
        self.front.close()
        self.back.close()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def b64(data):
    return base64.b64encode(data).decode()


class Identity:
    """主机的配对身份和它允许的设备，按 docs/cc-remote-pairing.md 独立实现。"""

    def __init__(self):
        self.seed = secrets.token_bytes(32)
        self.key = ed25519.public(self.seed)
        self.devices, self.pending = {}, None
        self.allow = True         # 核对一次后自动允许
        self.tamper = None        # 冒充或改动的方式
        self.offers = {}          # status 里多带的字段：支持哪种自动记住
        self.reason = ""          # 不肯记住的原因
        self.hang = False         # 记住了，但应答丢失
        self.vague = False        # 拒绝时不说原因
        self.reveals = []         # 收到的自动记住请求
        self.leave = False        # 协商完就把设备移除
        self.rejected = 0         # 拒绝过几次签名请求

    def names(self):
        return {"hostPublicKey": b64(self.key), "hostFingerprint": sha(self.key)}

    def request(self, body):
        assert body["name"] and len(base64.b64decode(body["publicKey"])) == 32
        self.pending = {**body, "id": "R-" + secrets.token_hex(4), "nonce": secrets.token_bytes(32), "polls": 0}
        return {"requestID": self.pending["id"], "hostNonce": b64(self.pending["nonce"]), **self.names()}

    def reveal(self, body):
        p, nonce = self.pending, base64.b64decode(body["nonce"])
        assert p["commitment"] == sha(b"cc-pair-commit-v1\n" + p["publicKey"].encode() + nonce)
        digest = hashlib.sha256(b"cc-pair-sas-v2\n" + b64(self.key).encode() + p["publicKey"].encode() + p["nonce"] + nonce).digest()
        p["code"] = "%06d" % (int.from_bytes(digest[:4], "big") % 1000000)
        if "passcode" not in body and "account" not in body:
            return {}
        self.reveals.append(body)
        assert abs(body["timestamp"] - time.time()) < 5
        assert body.get("passcode") == CODE if "passcode" in body else body["account"] is True
        if self.reason:
            return {"trusted": False, "reason": self.reason}
        self.devices[p["deviceID"]] = base64.b64decode(p["publicKey"])
        if self.hang:
            time.sleep(3)
        return {"trusted": True}

    def poll(self, device):
        p = self.pending
        if p and p["deviceID"] == device and "code" in p:
            p["polls"] += 1
            if self.allow and p["polls"] > 1:
                self.devices[device] = base64.b64decode(p["publicKey"])
        return {"trusted": device in self.devices, "devices": [], **self.names()}

    def proof(self, method, path, body, headers):
        """None 表示没带签名，否则返回 (是否认得, nonce)。"""
        name = "X-TailRemote-Device-"
        if name + "ID" not in headers:
            return None
        stamp, nonce = headers[name + "Timestamp"], headers[name + "Nonce"]
        key = self.devices.get(headers[name + "ID"])
        if not key:
            return False, nonce
        assert abs(float(stamp) - time.time()) < 5 and len(nonce) >= 16
        message = f"{stamp}\n{nonce}\n{method}\n{path}\n{sha(body)}".encode()
        assert ed25519.verify(key, base64.b64decode(headers[name + "Signature"]), message), "请求签名不对"
        return True, nonce

    def sign(self, session, offer, answer, nonce):
        if self.tamper == "nonce":
            nonce = "0" * 32
        return b64(ed25519.sign(self.seed, f"cc-offer-answer-v1\n{session}\n{sha(offer.encode())}\n{sha(answer.encode())}\n{nonce}".encode()))


class Host:
    """HTTP 信令端，每次 offer 启动一个媒体进程。"""

    def __init__(self, media, codec, loss=0.0, identity=None):
        self.media, self.codec, self.loss, self.identity = media, codec, loss, identity
        self.cookie = secrets.token_hex(8)
        self.child = self.proxy = None
        self.messages, self.retired, self.offer = [], [], None
        self.logins = self.proofs = 0
        self.tailnet = False  # 像 Tailscale 那样按账号放行，不要口令
        host = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def reply(self, status, body=None, **headers):
                data = json.dumps(body or {}).encode()
                self.send_response(status)
                for k, v in {"Content-Type": "application/json", "Content-Length": str(len(data)), **headers}.items():
                    self.send_header(k, v)
                self.end_headers()
                self.wfile.write(data)

            def body(self):
                self.raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                self.nonce = None
                return json.loads(self.raw or "{}")

            def allowed(self):
                assert self.headers["Origin"] == f"http://127.0.0.1:{host.port}"
                proof = host.identity and host.identity.proof(self.command, self.path, self.raw, self.headers)
                if proof:
                    host.proofs += 1
                    self.nonce = proof[1]
                    if not proof[0]:
                        host.identity.rejected += 1
                        self.reply(401, {} if host.identity.vague else {"code": "pairing_revoked"})
                    return proof[0]
                if host.tailnet or self.headers.get("Cookie") == f"session={host.cookie}":
                    return True
                self.reply(401)
                return False

            def do_POST(self):
                body = self.body()
                assert "Authorization" not in self.headers, "控制端回应了身份质询"
                if self.path == "/api/auth":
                    host.logins += 1
                    if body.get("token") == "REDIRECT":
                        self.reply(307, Location="/api/leak")
                    elif body.get("token") == "NTLM":
                        self.reply(401, **{"WWW-Authenticate": "NTLM"})
                    elif body.get("token") == CODE:
                        self.reply(200, **{"Set-Cookie": f"session={host.cookie}; HttpOnly; Path=/"})
                    else:
                        self.reply(401)
                elif self.path == "/api/offer" and self.allowed():
                    host.offer = body
                    answer, extra, tamper = host.start(body["sdp"]), {}, host.identity and host.identity.tamper
                    if host.identity and tamper != "unsigned" and self.nonce:
                        extra["X-TailRemote-Host-Signature"] = host.identity.sign("mock_1-A", body["sdp"], answer, self.nonce)
                    if tamper in ("answer", "nul"):
                        answer += ("\0" if tamper == "nul" else "") + "a=x-injected\r\n"
                    if host.identity and host.identity.leave:
                        host.identity.devices = {}
                    self.reply(200, {"sessionID": "mock_1-A", "sdp": answer}, **extra)
                elif self.path == "/api/clipboard" and self.allowed():
                    host.clip = body["text"] + "!"
                    self.reply(200)
                elif self.path == "/api/sessions/mock_1-A/display" and self.allowed():
                    host.switched = body["displayId"]
                    self.reply(200)
                elif self.path == "/api/pairing/request" and self.allowed():
                    self.reply(200, host.identity.request(body))
                elif self.path.endswith("/reveal") and self.allowed():
                    assert self.path == f"/api/pairing/{host.identity.pending['id']}/reveal"
                    self.reply(200, host.identity.reveal(body))
                elif not self.path.startswith(("/api/offer", "/api/pairing/", "/api/clipboard", "/api/sessions/")):
                    raise AssertionError("意外请求 " + self.path)

            def do_GET(self):
                self.body()  # 连接会复用，清掉上一个请求留下的内容
                if self.path == "/api/pairing" and self.allowed():
                    self.reply(200, host.identity.poll(self.headers["X-TailRemote-Pairing-Device-ID"]))
                elif self.path == "/api/clipboard" and self.allowed():
                    self.reply(200, {"text": host.clip})
                elif self.path == "/api/status" and self.allowed():
                    pairing = {}
                    if host.identity and host.identity.tamper != "silent":
                        pairing = {"pairingSupported": True, "pairingHostFingerprint": sha(host.identity.key), **host.identity.offers}
                    self.reply(200, {**pairing, "name": "模拟主机", "platform": "macos", "inputFeatures": ["wheel-phase"],
                                     "displays": [{"id": "d1", "name": "屏幕", "pixelWidth": 640, "pixelHeight": 360, "primary": True},
                                                  {"id": "d2", "name": "副屏", "pixelWidth": 640, "pixelHeight": 360}]})

            def do_DELETE(self):
                self.body()
                if self.allowed():
                    host.retired.append(self.path)
                    self.reply(200)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.handle_error = self.failed
        self.failures = []
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def start(self, sdp):
        self.stop_media()
        self.messages = []
        offer = sdp.encode()
        self.child = subprocess.Popen([self.media, self.codec, HERE / "media" / f"pattern.{self.codec.lower()}"],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.child.stdin.write(len(offer).to_bytes(2, "big") + offer)
        self.child.stdin.flush()
        answer = self.child.stdout.read(int.from_bytes(self.child.stdout.read(2), "big")).decode()
        port = int(re.search(r"a=candidate:\S+ 1 udp \d+ 127\.0\.0\.1 (\d+) typ host", answer, re.I)[1])
        self.proxy = Proxy(port, self.loss)
        self.proxy.start()
        threading.Thread(target=self.read, args=(self.child, self.messages), daemon=True).start()
        return answer.replace(f"127.0.0.1 {port} typ", f"127.0.0.1 {self.proxy.port} typ")

    @staticmethod
    def read(child, messages):
        for line in child.stdout:
            messages.append(line.decode().strip()[2:])

    def hang_up(self, how=b"Q"):
        self.child.stdin.write(how)
        self.child.stdin.flush()

    def stop_media(self):
        if self.child:
            try:
                self.child.communicate(timeout=5)
            except (subprocess.TimeoutExpired, ValueError):
                self.child.kill()
                self.child.wait()
            self.proxy.stopped = True
            self.child = None

    def failed(self, *_):
        if isinstance(sys.exc_info()[1], (AssertionError, KeyError, AttributeError)):
            self.failures.append(traceback.format_exc())

    def close(self):
        self.stop_media()
        self.server.shutdown()
        self.server.server_close()
        assert not self.failures, "".join(self.failures)


def probe(program, host, frames, seconds, code=CODE, *extra):
    p = subprocess.Popen([program, f"127.0.0.1:{host.port}", str(frames), str(seconds), *extra], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
    p.stdin.write(code + "\n")
    p.stdin.close()
    return p


def untrusted_certificate(program):
    """自签名证书的 HTTPS 主机必须在发送口令之前被拒绝。"""
    openssl = shutil.which("openssl")
    assert openssl, "测试需要 openssl 命令"
    seen = []
    with tempfile.TemporaryDirectory() as d:
        subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=127.0.0.1",
                        "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", f"{d}/key.pem", "-out", f"{d}/cert.pem"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(f"{d}/cert.pem", f"{d}/key.pem")
    listener = socket.create_server(("127.0.0.1", 0))

    def serve():
        while True:
            try:
                raw, _ = listener.accept()
            except OSError:
                return
            try:
                with context.wrap_socket(raw, server_side=True) as tls:
                    seen.append(tls.recv(4096))
            except OSError:
                pass

    threading.Thread(target=serve, daemon=True).start()
    p = subprocess.Popen([program, f"https://127.0.0.1:{listener.getsockname()[1]}", "1", "5"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
    p.stdin.write(CODE + "\n")
    p.stdin.close()
    r = result(p)
    listener.close()
    assert "证书" in r["error"] and not any(seen), (r, seen)
    print("自签名 HTTPS 证书被拒绝，口令没有发出")


def pairing(media, program, state):
    """配对、免口令重连、换地址，以及主机被冒充、撤销和记录损坏时都要停下。"""
    def failed(code="", logins=0):
        host.offer, host.logins, host.retired = None, 0, []
        r = result(probe(program, host, 1, 5, code))
        assert r["frames"] == 0 and r["error"] and host.logins == logins, (r, host.logins)
        return r["error"]

    def works(code="", logins=0):
        host.logins = host.proofs = 0
        r = result(probe(program, host, 10, 15, code))
        assert r["error"] == "" and r["frames"] == 10 and r["paired"] and host.logins == logins and host.proofs >= 2, (r, host.logins, host.proofs)

    host = Host(media, "H264", identity=Identity())
    host.identity.allow = False
    r = result(probe(program, host, 1, 1, CODE, "pair"))
    assert "没有允许" in r["error"] and not any(state.rglob("pairings.*")), r
    host.identity.allow = True
    p = probe(program, host, 1, 10, CODE, "pair")
    code = p.stdout.readline().strip()
    assert result(p)["error"] == "" and code == host.identity.pending["code"], code
    (saved,) = state.rglob("pairings.*")
    if os.name == "nt":
        assert b"privateKey" not in saved.read_bytes(), "配对记录没有加密"
    else:
        assert (saved.stat().st_mode & 0o777, saved.parent.stat().st_mode & 0o777) == (0o600, 0o700)
    works()
    works("WRONG1")  # 已配对就不发口令
    print("配对码两边一致，之后免口令连接，请求和响应都有签名")

    moved = Host(media, "H264", identity=host.identity)
    host.close()
    host = moved
    works(CODE, logins=1)
    works()
    print("主机换地址后仍认得，核实身份后新地址也免口令")

    before = saved.read_bytes()
    for host.identity.tamper in ("unsigned", "nonce", "answer"):
        assert "身份与上次不一致" in failed(CODE) and host.retired == ["/api/sessions/mock_1-A"], host.retired
    host.identity.tamper = "nul"
    assert "响应无效" in failed()
    real, host.identity.tamper = host.identity, None
    host.identity = Identity()
    host.identity.devices = real.devices
    assert "身份与上次不一致" in failed(CODE) and host.offer is None
    host.identity.tamper = "silent"
    assert "身份与上次不一致" in failed(CODE)
    host.identity.devices = {}
    assert "不再记得" in failed()
    host.identity = real
    assert saved.read_bytes() == before
    works()
    print("冒充、改动协商内容和撤销都会停下，不发口令，也不动配对记录")

    saved.write_bytes(before[:-9])
    assert "无法读取" in failed(CODE) and saved.read_bytes() == before[:-9]
    saved.write_bytes(before)
    host.close()
    print("配对记录损坏时停止连接，不覆盖原文件")


def remembering(media, program, state):
    """输一次口令、或同一个 Tailscale 账号，连上就记住；移除后不自动记回；地址换了主机不误删。"""
    def fresh():
        identity = Identity()
        identity.offers = {"pairingByPasscode": True, "pairingByAccount": True}
        return Host(media, "H264", identity=identity)

    def run(code="", *mode):
        host.logins, host.identity.reveals, host.identity.pending = 0, [], None
        host.tailnet = "account" in mode
        r = result(probe(program, host, 10, 15, code, *mode))
        return r, host.identity.reveals

    def connected(code="", *mode):
        r, sent = run(code, *mode)
        assert r["error"] == "" and r["frames"] == 10, r
        return r, sent

    (saved,) = state.rglob("pairings.*")
    host = fresh()
    r, sent = connected(CODE)
    assert r["paired"] and r["note"] == "" and [set(s) for s in sent] == [{"nonce", "timestamp", "passcode"}] and host.logins == 1, (r, sent)
    assert CODE.encode() not in saved.read_bytes()
    r, sent = connected()
    assert r["paired"] and not sent and host.logins == 0, (r, sent)
    r, sent = connected("WRONG1")
    assert r["paired"] and host.logins == 0, "记住后又发了口令"
    print("输一次口令就记住，之后免口令，口令不落盘")

    host.identity.devices = {}
    r, sent = run()
    assert "不再记得" in r["error"] and not sent and host.logins == 0, r
    r, sent = connected("", "account")
    assert not r["paired"] and not sent and r["canPair"], (r, "被移除后又自动记回来了")
    r, sent = connected("", "account")
    assert not r["paired"] and not sent, (r, "被移除后再连又记回来了")
    r, sent = connected(CODE)
    assert r["paired"] and len(sent) == 1 and len(host.identity.devices) == 1, r
    host.identity.devices = {}
    r, sent = connected(CODE)
    assert r["paired"] and host.logins == 1, (r, "移除后输一次口令没有重新记住")
    host.identity.leave, host.identity.rejected = True, 0
    r, sent = run()
    assert "不再记得" in r["error"] and host.identity.rejected == 1, (r, host.identity.rejected, "被移除后还在发请求")
    host.identity.leave = False
    r, sent = connected(CODE)
    assert r["paired"], r
    print("被移除后停下，不自动记回；重新输一次口令就恢复；连着时被移除，也只被拒一次")

    first = host.identity
    host.identity = fresh().identity
    r, sent = connected(CODE)
    assert r["paired"] and len(sent) == 1, r
    host.identity = first
    r, sent = connected(CODE)
    assert r["paired"] and not sent, (r, "地址换过主机，原来那台的记录却没了")
    host.close()
    print("地址换成另一台主机时，两台的记录都留着")

    host = fresh()
    r, sent = connected("", "account")
    assert r["paired"] and [set(s) for s in sent] == [{"nonce", "timestamp", "account"}] and host.logins == 0, (r, sent)
    host.identity.devices, host.identity.vague = {}, True
    r, sent = connected("", "account")
    assert not r["paired"] and not sent, (r, "验证没通过却换了新身份")
    host.close()
    for reason, word in (("account", ""), ("device", ""), ("unavailable", ""), ("clock", "时间"), ("storage", "没能保存")):
        host = fresh()
        host.identity.reason = reason
        r, sent = connected("", "account")
        assert not r["paired"] and len(sent) == 1 and (word in r["note"] if word else r["note"] == ""), r
        host.close()
    print("同一个 Tailscale 账号自动记住，不发口令；不是同一账号时不打扰")

    host = fresh()
    host.identity.hang = True
    r, sent = connected(CODE)
    assert r["paired"] and r["rememberMs"] < 3500, r
    host.close()
    print(f"应答丢失时查到结果，用了 {r['rememberMs']} ms")


def result(p, seconds=60):
    try:
        code = p.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        p.kill()
        raise
    line = p.stdout.read()
    assert code in (0, 1), f"控制端异常退出：{code}"
    return json.loads(line.splitlines()[-1])


def main():
    media, program = (str(Path(p).resolve(strict=True)) for p in sys.argv[1:3])
    home = tempfile.TemporaryDirectory()  # 测试不碰真实的配对记录
    os.environ["XDG_CONFIG_HOME"] = os.environ["LOCALAPPDATA"] = home.name

    for codec in ("H264", "H265"):
        host = Host(media, codec)
        r = result(probe(program, host, 60, 15))
        assert r["error"] == "" and r["frames"] == 60 and r["wrong"] == 0 and r["codec"] == codec, r
        sound = r["audio"]
        assert sound["chunks"] >= 60 and sound["audible"] >= sound["chunks"] * 0.8 and sound["tones"] >= sound["chunks"] * 0.6, r  # 留出整机卡顿的余量
        assert host.offer["audio"] is True
        # 相邻画面平均约 33 ms，明显更久说明在攒帧。
        assert r["maxGapMs"] < 400, r
        assert host.offer["displayID"] == "d1" and host.offer["showCursor"] is False and r["cursor"] == "text"
        assert host.switched == "d2" and host.offer["preferredCodec"] == "H265"
        text = {s.encode().hex() for s in ("request-keyframe", "video-ready")}
        assert text <= set(host.messages), host.messages
        keys = [m for m in host.messages if m not in text]
        a, shift = b"KeyA".hex(), b"ShiftLeft".hex()
        assert keys[:2] == ["05000004" + a, "06000004" + a], keys
        assert [k[:6] for k in keys if k[:2] in ("02", "03")] == ["020000", "030000"], keys
        assert any(k.startswith("0100") for k in keys) and "05010009" + shift in keys and "06000009" + shift in keys, keys
        assert any(k.startswith("0700020000") for k in keys), keys
        assert host.retired == ["/api/sessions/mock_1-A"]
        host.close()
        print(f"{codec} 画面、声音、键鼠、剪贴板和结束会话通过，首帧 {r['firstMs']} ms，最长间隔 {r['maxGapMs']} ms")

    host = Host(media, "H264")
    for code, word in (("WRONG1", "口令"), ("REDIRECT", "307"), ("", "需要验证")):
        r = result(probe(program, host, 1, 5, code))
        assert word in r["error"] and r["frames"] == 0 and host.offer is None, r
    host.logins = 0
    r = result(probe(program, host, 1, 5, "NTLM"))
    assert "口令" in r["error"] and host.logins == 1, (r, host.logins)
    host.close()
    print("错误口令、重定向和缺少口令均被拒绝，不回应 NTLM 质询")
    untrusted_certificate(program)
    pairing(media, program, Path(home.name))
    remembering(media, program, Path(home.name))

    for codec in ("H264", "H265"):
        host = Host(media, codec, loss=0.03)
        r = result(probe(program, host, 150, 25))
        assert r["error"] == "" and r["frames"] >= 100 and r["wrong"] == 0 and r["nacks"] > 0, r
        assert r["audio"]["audible"] >= r["audio"]["chunks"] * 0.85, r
        host.close()
        print(f"{codec} 双向丢包 3%：{r['frames']} 帧无花屏，重传请求 {r['nacks']} 次，最长间隔 {r['maxGapMs']} ms，"
              f"声音 {r['audio']['audible']}/{r['audio']['chunks']} 段")

    host = Host(media, "H265")
    p = probe(program, host, 240, 25)
    time.sleep(3)
    host.proxy.down = True
    time.sleep(4)
    host.proxy.down = False
    r = result(p)
    assert r["error"] == "" and r["frames"] == 240 and r["wrong"] == 0 and r["maxGapMs"] >= 3500, r
    print(f"断网 4 秒后同一会话恢复，最长间隔 {r['maxGapMs']} ms")

    p = probe(program, host, 100000, 60)
    time.sleep(3)
    host.proxy.down = True
    began = time.monotonic()
    r = result(p)
    assert "连接已断开" in r["error"] and r["frames"] > 30, r
    print(f"持续断网 {time.monotonic() - began:.0f} 秒后提示断开")
    r = result(probe(program, host, 30, 15))
    assert r["error"] == "" and r["frames"] == 30 and r["wrong"] == 0, r
    print("断开后重新连接成功")

    p = probe(program, host, 100000, 60)
    time.sleep(3)
    host.hang_up()
    began = time.monotonic()
    r = result(p)
    assert "连接已断开" in r["error"], r
    print(f"主机主动断开后 {time.monotonic() - began:.1f} 秒提示断开")

    p = probe(program, host, 100000, 60)
    time.sleep(3)
    host.hang_up(b"R")
    began = time.monotonic()
    r = result(p)
    took = time.monotonic() - began
    assert "不再记得" in r["error"] and took < 3, (r, took)
    print(f"主机通知已移除后 {took:.1f} 秒提示重新输口令")
    host.close()
    home.cleanup()
    print("控制端回环测试通过")


if __name__ == "__main__":
    main()
