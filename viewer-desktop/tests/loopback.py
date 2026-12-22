"""模拟主机回环：登录、协商、画面、键鼠、丢包、断网、主机断开和重连。只用 127.0.0.1 和合成画面。

用法：loopback.py <media_host> <probe>
"""
import http.server
import json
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


class Host:
    """HTTP 信令端，每次 offer 启动一个媒体进程。"""

    def __init__(self, media, codec, loss=0.0):
        self.media, self.codec, self.loss = media, codec, loss
        self.cookie = secrets.token_hex(8)
        self.child = self.proxy = None
        self.messages, self.retired, self.offer = [], [], None
        self.logins = 0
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
                return json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or "{}")

            def allowed(self):
                assert self.headers["Origin"] == f"http://127.0.0.1:{host.port}"
                if self.headers.get("Cookie") == f"session={host.cookie}":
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
                    self.reply(200, {"sessionID": "mock_1-A", "sdp": host.start(body["sdp"])})
                elif self.path != "/api/offer":
                    raise AssertionError("意外请求 " + self.path)

            def do_GET(self):
                assert self.path == "/api/status"
                if self.allowed():
                    self.reply(200, {"name": "模拟主机", "platform": "macos", "inputFeatures": ["wheel-phase"],
                                     "displays": [{"id": "d1", "name": "屏幕", "pixelWidth": 640, "pixelHeight": 360, "primary": True}]})

            def do_DELETE(self):
                if self.allowed():
                    host.retired.append(self.path)
                    self.reply(200)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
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

    def hang_up(self):
        self.child.stdin.write(b"Q")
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

    def close(self):
        self.stop_media()
        self.server.shutdown()
        self.server.server_close()


def probe(program, host, frames, seconds, code=CODE):
    p = subprocess.Popen([program, f"127.0.0.1:{host.port}", str(frames), str(seconds)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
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


def result(p, seconds=60):
    try:
        code = p.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        p.kill()
        raise
    line = p.stdout.read()
    assert code in (0, 1), f"控制端异常退出：{code}"
    return json.loads(line)


def main():
    media, program = (str(Path(p).resolve(strict=True)) for p in sys.argv[1:3])

    for codec in ("H264", "H265"):
        host = Host(media, codec)
        r = result(probe(program, host, 60, 15))
        assert r["error"] == "" and r["frames"] == 60 and r["wrong"] == 0 and r["codec"] == codec, r
        # 相邻画面平均约 33 ms，明显更久说明在攒帧。
        assert r["maxGapMs"] < 400, r
        assert host.offer["displayID"] == "d1" and host.offer["showCursor"] is True and host.offer["preferredCodec"] == "H265"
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
        print(f"{codec} 画面、键鼠和结束会话通过，首帧 {r['firstMs']} ms，最长间隔 {r['maxGapMs']} ms")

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

    for codec in ("H264", "H265"):
        host = Host(media, codec, loss=0.03)
        r = result(probe(program, host, 150, 25))
        assert r["error"] == "" and r["frames"] >= 100 and r["wrong"] == 0 and r["nacks"] > 0, r
        host.close()
        print(f"{codec} 双向丢包 3%：{r['frames']} 帧无花屏，重传请求 {r['nacks']} 次，最长间隔 {r['maxGapMs']} ms")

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
    host.close()
    print("控制端回环测试通过")


if __name__ == "__main__":
    main()
