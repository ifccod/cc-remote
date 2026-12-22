#!/usr/bin/env python3
"""用真实画面检查桌面端浮条和自动切屏。

页面内用浏览器自带的 WebRTC 自连，合成画面冒充主机，不连接任何真实设备。
用法：python3 tests/web_toolbar.py [截图目录]
"""

from __future__ import annotations

import base64
import functools
import http.server
import sys
import tempfile
import threading
import time
from pathlib import Path

if __package__:
    from .e2e.smoke.cdp import CDPClient
    from .e2e.smoke.web_harness import Diagnostics, SmokeHTTPHandler, find_chrome, launch_chrome
else:
    from e2e.smoke.cdp import CDPClient
    from e2e.smoke.web_harness import Diagnostics, SmokeHTTPHandler, find_chrome, launch_chrome

WEB_DIR = Path(__file__).resolve().parent.parent / "web"


def display(key: str, name: str, primary: bool) -> dict:
    return {"id": key, "name": name, "width": 1280, "height": 720, "pixelWidth": 1280, "pixelHeight": 720,
            "refreshRate": 60, "primary": primary, "isVirtual": False, "canRestore": False}


STATUS = {
    "name": "模拟主机", "platform": "macos", "screenRecording": True, "accessibility": True, "sameDevice": False,
    "displays": [display("disp-a", "内建显示器", True), display("disp-b", "外接显示器", False)],
    "codecs": ["H264"], "inputFeatures": ["input-source"], "update": None,
}

# 拦截信令：在页面里另建一个 PeerConnection 充当主机，发送合成画面并记录收到的输入。
FAKE_HOST = """
// window.toolbar 是浏览器自带属性，另取一个名字。
Object.defineProperty(window, 'bar', { get: () => document.getElementById('toolbar') });
window.fake = { input: [], switches: [], channel: null };
// 取得（虚拟）麦克风授权后浏览器才枚举回环地址；只走 127.0.0.1，不受本机代理或 VPN 影响。
const loopback = navigator.mediaDevices.getUserMedia({ audio: true });
const realFetch = window.fetch;
window.fetch = async (url, options = {}) => {
  const path = new URL(url, location.href).pathname;
  const json = (body) => new Response(JSON.stringify(body), { headers: { 'Content-Type': 'application/json' } });
  if (path === '/api/status') await loopback;
  if (path === '/api/offer') {
    const canvas = Object.assign(document.createElement('canvas'), { width: 1280, height: 720 });
    const g = canvas.getContext('2d');
    let n = 0;
    setInterval(() => {
      g.fillStyle = '#3b5b7a'; g.fillRect(0, 0, 1280, 720);
      g.fillStyle = '#f4f4f5'; g.fillRect(200 + (n++ % 200), 200, 500, 300);
    }, 33);
    const pc = new RTCPeerConnection();
    pc.ondatachannel = ({ channel }) => {
      if (channel.label === 'input') fake.channel = channel;
      channel.binaryType = 'arraybuffer';
      channel.onmessage = ({ data }) => fake.input.push(typeof data === 'string' ? data : new TextDecoder().decode(data));
    };
    await pc.setRemoteDescription({ type: 'offer', sdp: JSON.parse(options.body).sdp });
    const track = canvas.captureStream(30).getVideoTracks()[0];
    const video = pc.getTransceivers().find((item) => item.receiver.track.kind === 'video');
    video.direction = 'sendonly';
    await video.sender.replaceTrack(track);
    await pc.setLocalDescription(await pc.createAnswer());
    while (pc.iceGatheringState !== 'complete') await new Promise((done) => setTimeout(done, 20));
    const local = (line) => !line.startsWith('a=candidate:') || line.includes(' 127.0.0.1 ');
    return json({ sessionID: 'fake', sdp: pc.localDescription.sdp.split('\\r\\n').filter(local).join('\\r\\n') });
  }
  if (path === '/api/sessions/fake/display') { fake.switches.push(JSON.parse(options.body).displayId); return json({}); }
  if (path.startsWith('/api/sessions/')) return json({ networkPath: 'direct' });
  return realFetch(url, options);
};
"""


def main() -> int:
    shots = Path(sys.argv[1]) if len(sys.argv) > 1 else None
    handler_cls = type("Handler", (SmokeHTTPHandler,), {
        "status_state": STATUS, "mode_requests": [], "offer_requests": [], "win_modes": [],
        "race_hooks": {"lock": threading.Lock(), "stale_held": 0, "stale_sent": 0}})
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(handler_cls, directory=str(WEB_DIR)))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="cc-web-toolbar-", ignore_cleanup_errors=True) as profile:
        proc, ws_url = launch_chrome(find_chrome(), Path(profile), "--disable-features=WebRtcHideLocalIpsWithMdns",
                                     "--allow-loopback-in-peer-connection", "--use-fake-device-for-media-stream",
                                     "--use-fake-ui-for-media-stream")
        try:
            cdp = CDPClient(ws_url, timeout=15.0, handshake_timeout=15.0)
            diag = Diagnostics()
            cdp.on_event(diag.handle_event)
            target = cdp.call("Target.createTarget", {"url": "about:blank"})["targetId"]
            sid = cdp.call("Target.attachToTarget", {"targetId": target, "flatten": True})["sessionId"]
            for domain in ("Page", "Runtime", "Network"):
                cdp.call(f"{domain}.enable", session_id=sid)
            cdp.call("Emulation.setFocusEmulationEnabled", {"enabled": True}, session_id=sid)
            cdp.call("Page.addScriptToEvaluateOnNewDocument", {"source": FAKE_HOST}, session_id=sid)

            def resize(width: int, height: int) -> None:
                cdp.call("Emulation.setDeviceMetricsOverride", {"width": width, "height": height, "deviceScaleFactor": 2,
                         "mobile": False, "screenWidth": 1920, "screenHeight": 1200}, session_id=sid)

            resize(1280, 800)

            def js(code: str):
                return cdp.evaluate(code, sid)

            def wait(code: str, what: str, timeout: float = 10.0) -> None:
                end = time.monotonic() + timeout
                while time.monotonic() < end:
                    if js(code):
                        return
                    time.sleep(0.05)
                raise AssertionError(f"{what}：{js(STATE)}")

            def mouse(kind: str, x: float, y: float, clicks: int = 0) -> None:
                held = kind == "mousePressed" or (kind == "mouseMoved" and clicks)
                cdp.call("Input.dispatchMouseEvent", {"type": kind, "x": x, "y": y, "clickCount": clicks,
                         "button": "left" if clicks else "none", "buttons": 1 if held else 0}, session_id=sid)

            def click(x: float, y: float, clicks: int = 1) -> None:
                mouse("mouseMoved", x, y)
                for n in range(1, clicks + 1):
                    mouse("mousePressed", x, y, n)
                    mouse("mouseReleased", x, y, n)

            def center(css: str) -> tuple[float, float]:
                box = js(f"(() => {{ const b = document.querySelector({css!r}).getBoundingClientRect(); return [b.x + b.width / 2, b.y + b.height / 2]; }})()")
                return box[0], box[1]

            def shot(name: str) -> None:
                if shots:
                    time.sleep(0.3)
                    shots.mkdir(parents=True, exist_ok=True)
                    data = cdp.call("Page.captureScreenshot", {"format": "png"}, session_id=sid)["data"]
                    (shots / f"{name}.png").write_bytes(base64.b64decode(data))

            STATE = """JSON.stringify({ path: location.pathname, state: barState.textContent, stats: barStats.textContent,
              bar: bar.className, focus: document.activeElement?.id, connection: connection.hidden,
              title: connectionTitle.textContent, switches: fake.switches, input: fake.input.slice(-6) })"""
            hidden = "bar.classList.contains('collapsed')"

            cdp.call("Page.navigate", {"url": f"http://127.0.0.1:{server.server_address[1]}/"}, session_id=sid)
            wait("document.readyState === 'complete' && connection.hidden && fake.channel?.readyState === 'open' && / fps/.test(barStats.textContent)", "未出现画面", 20)

            # 顺序、名称和图标数量与 Mac 应用一致。
            order = js("[...bar.children].filter((n) => getComputedStyle(n).display !== 'none').map((n) => n.id || 'divider')")
            assert order == ["barGrip", "barDot", "barState", "barStats", "desktopActions", "releaseButton", "displayButton",
                             "cropButton", "full", "divider", "sound", "statsButton", "moreButton", "divider", "disconnectButton"], order
            assert js("barState.textContent") == "远程控制", js(STATE)
            assert js("[...bar.querySelectorAll('button')].every((b) => !b.offsetWidth || b.title && (b.getAttribute('aria-label') || b.textContent.trim()))")
            js("window.mainHeight = bar.offsetHeight")
            shot("1-bar")

            # 接管时移开就隐藏，回到顶部 65pt 内出现。
            mouse("mouseMoved", 640, 500)
            wait(hidden, "移开后浮条未隐藏")
            mouse("mouseMoved", 300, 40)
            wait(f"!{hidden}", "靠近顶部时浮条未出现")

            # 菜单发送的按键与 Mac 应用一致。
            click(*center("#desktopActions"))
            wait("panel.open && panel.dataset.kind === 'menu'", "桌面操作菜单未打开")
            shot("2-actions")
            labels = js("[...document.querySelectorAll('#panel [role=menuitem]')].map((b) => b.textContent)")
            assert labels == ["上一个桌面", "下一个桌面", "调度中心", "应用窗口", "显示桌面", "切换中/英输入法"], labels
            js("fake.input.length = 0")
            js("document.querySelectorAll('#panel [role=menuitem]')[1].click()")
            wait("fake.input.some((s) => s.includes('ControlLeft')) && fake.input.some((s) => s.includes('ArrowRight'))", "未发出切换桌面按键")
            click(*center("#desktopActions"))
            js("document.querySelectorAll('#panel [role=menuitem]')[5].click()")
            wait("fake.input.includes('switch-input-source')", "未发出切换输入法指令")

            # 更多菜单与性能面板。
            click(*center("#moreButton"))
            shot("3-more")
            js("document.querySelectorAll('#panel [role=menuitem]')[1].click()")
            wait("panel.open && Boolean(document.querySelector('#panel .segmented'))", "画质设置未打开")
            shot("4-quality")
            click(*center("#statsButton"))
            wait("panel.dataset.kind === 'stats' && /1280/.test(document.querySelector('#panel .readings').textContent)", "性能读数未出现")
            shot("5-stats")
            click(*center("#statsButton"))
            wait("!panel.open", "再次点击未关闭性能面板")

            # 裁剪铺满来回切换。
            click(*center("#cropButton"))
            assert js("cropButton.title") == "保持比例"
            click(*center("#cropButton"))
            assert js("cropButton.title") == "裁剪铺满"

            # 释放后鼠标键盘都不再发给远端，点击画面恢复且这一下不发送。
            click(*center("#releaseButton"))
            wait("barState.textContent === '本机控制 · 点击画面恢复'", "未进入本机控制")
            js("fake.input.length = 0")
            mouse("mouseMoved", 500, 450)
            cdp.call("Input.dispatchKeyEvent", {"type": "keyDown", "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65}, session_id=sid)
            cdp.call("Input.dispatchKeyEvent", {"type": "keyUp", "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65}, session_id=sid)
            time.sleep(0.2)
            assert js("fake.input.length") == 0 and not js(hidden), js(STATE)
            shot("6-released")
            click(500, 450)
            wait("barState.textContent === '远程控制'", "点击画面后未恢复控制")
            js("window.combo = new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', ctrlKey: true, altKey: true, bubbles: true, cancelable: true }); stage.dispatchEvent(combo)")
            assert js("barState.textContent") == "本机控制 · 点击画面恢复", js(STATE)
            click(500, 450)

            # 拖动：放到右下角被夹在窗口内，缩小窗口保持相对位置，双击复位。
            mouse("mouseMoved", 640, 30)
            wait(f"!{hidden}", "拖动前浮条未出现")
            x, y = center("#barGrip")
            mouse("mousePressed", x, y, 1)
            for px, py in ((x + 60, y + 60), (900, 600), (3000, 3000)):
                mouse("mouseMoved", px, py, 1)
            mouse("mouseReleased", 1200, 800, 1)
            edge = js("(() => { const b = bar.getBoundingClientRect(); return [innerWidth - b.right, innerHeight - b.bottom]; })()")
            assert all(7 <= gap <= 9 for gap in edge), edge
            click(*center("#moreButton"))
            assert js("panel.getBoundingClientRect().bottom < bar.getBoundingClientRect().top && panel.getBoundingClientRect().right <= innerWidth"), "底部菜单应向上展开"
            shot("7-dragged")
            click(*center("#moreButton"))
            click(*center("#barGrip"), clicks=2)
            assert js("bar.getBoundingClientRect().top") == 9, js(STATE)

            # 主机报告窗口在另一块屏：原地切过去，不改用户记住的显示器；未知屏幕忽略。
            js("fake.channel.send(JSON.stringify({ type: 'window-display', id: 'missing' }))")
            js("fake.channel.send(JSON.stringify({ type: 'window-display', id: 'disp-b' }))")
            wait("fake.switches.length === 1 && location.pathname === '/display/disp-b'", "未自动切到窗口所在的屏")
            assert js("localStorage.getItem('tailremote.lastDisplay')") == "disp-a", "自动切屏不应改变记住的显示器"
            assert js("connection.hidden && displayButton.textContent.trim()") == "外接显示器", js(STATE)

            # 窄窗口按钮仍完整可见。
            resize(560, 600)
            mouse("mouseMoved", 280, 20)
            time.sleep(0.3)
            assert js("(() => { const b = disconnectButton.getBoundingClientRect(); return b.right <= innerWidth - 8 && bar.offsetHeight === mainHeight; })()"), js(STATE)
            shot("8-narrow")
            resize(1280, 800)

            # 断开后停在可重连界面，不自动重连。
            mouse("mouseMoved", 640, 20)
            click(*center("#disconnectButton"))
            wait("!connection.hidden && !reconnect.hidden && connectionTitle.textContent === '已断开。'", "断开后未显示重连入口")
            time.sleep(1.5)
            assert js("!connection.hidden"), "断开后不应自动重连"
            shot("9-disconnected")
            assert not diag.console_errors and not diag.page_errors, (diag.console_errors, diag.page_errors)
        finally:
            proc.terminate()
            proc.wait(timeout=10)
            server.shutdown()
    print("web_toolbar.py: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
