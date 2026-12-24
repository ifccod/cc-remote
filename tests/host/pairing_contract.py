#!/usr/bin/env python3
"""Pairing contract for the Windows and Linux hosts, checked with an independent Ed25519.

  pairing_contract.py --launch build/tailremote          start a private Linux host and test it
  pairing_contract.py --fixture tailremote-http-test.exe start the Windows route fixture and test it
  pairing_contract.py --base URL --local-key KEY --direct URL --token TOKEN   test a running host

Against a running host it trusts one device and removes it again.
"""
import argparse
import base64
import hashlib
import json
import os
import secrets
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
b64 = lambda b: base64.b64encode(b).decode()
sha = lambda b: hashlib.sha256(b).hexdigest()


def call(base, method, path, body=None, headers=None):
    data = body if isinstance(body, bytes) else None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + path, data=data, method=method, headers={'Origin': base, **(headers or {})})
    if data is not None:
        req.add_header('Content-Type', 'application/json')
    try:
        with OPENER.open(req, timeout=20) as r:
            raw, status, hdrs = r.read(), r.status, r.headers
    except urllib.error.HTTPError as e:
        raw, status, hdrs = e.read(), e.code, e.headers
    try:
        return status, json.loads(raw or b'null'), hdrs
    except ValueError:
        return status, raw, hdrs


class Device:
    def __init__(self, name='测试机 <b>&'):
        self.key, self.id, self.name = Ed25519PrivateKey.generate(), 'test-' + secrets.token_hex(8), name
        self.public = b64(self.key.public_key().public_bytes_raw())
        self.nonce = secrets.token_bytes(32)

    def request(self, base, headers=None):
        commitment = sha(b'cc-pair-commit-v1\n' + self.public.encode() + self.nonce)
        return call(base, 'POST', '/api/pairing/request',
                    {'deviceID': self.id, 'name': self.name, 'publicKey': self.public, 'commitment': commitment}, headers)

    def code(self, answer):
        digest = hashlib.sha256(b'cc-pair-sas-v2\n' + answer['hostPublicKey'].encode() + self.public.encode() +
                                base64.b64decode(answer['hostNonce']) + self.nonce).digest()
        return '%06d' % (int.from_bytes(digest[:4], 'big') % 1000000)

    def proof(self, method, path, body=b'', at=None, nonce=None):
        stamp, nonce = str(at or time.time()), nonce or secrets.token_hex(16)
        message = f'{stamp}\n{nonce}\n{method}\n{path}\n{sha(body)}'.encode()
        return {'X-TailRemote-Device-ID': self.id, 'X-TailRemote-Device-Timestamp': stamp,
                'X-TailRemote-Device-Nonce': nonce, 'X-TailRemote-Device-Signature': b64(self.key.sign(message))}


def check(label, got, want):
    if got != want:
        raise SystemExit(f'FAIL {label}: got {got!r}, want {want!r}')
    print('ok  ', label)


def login(direct, token):
    status, _, headers = call(direct, 'POST', '/api/auth', {'token': token})
    check('passcode', status, 200)
    return {'Cookie': headers['Set-Cookie'].split(';')[0]}


def run(base, local, direct, token, offer=None):
    cookie = login(direct, token)
    status = call(base, 'GET', '/api/status', headers=local)[1]
    check('status fields', (status['pairingSupported'], status['pairingState']), (True, 'ready'))

    dev = Device()
    check('direct needs auth', call(direct, 'GET', '/api/pairing')[0], 401)
    s, answer, _ = dev.request(direct, cookie)
    check('request', s, 200)
    check('host fingerprint', sha(base64.b64decode(answer['hostPublicKey'])), status['pairingHostFingerprint'])
    rid = answer['requestID']
    pending = [p for p in call(base, 'GET', '/api/pairing', headers=local)[1]['pending'] if p['id'] == rid]
    check('pending is listed without a code', [p['code'] for p in pending], [''])
    check('confirm before reveal', call(base, 'POST', f'/api/pairing/{rid}/confirm', {}, local)[0], 403)
    check('reveal', call(direct, 'POST', f'/api/pairing/{rid}/reveal', {'nonce': b64(dev.nonce)}, cookie)[0], 200)
    check('reveal twice', call(direct, 'POST', f'/api/pairing/{rid}/reveal', {'nonce': b64(dev.nonce)}, cookie)[0], 409)
    pending = [p for p in call(base, 'GET', '/api/pairing', headers=local)[1]['pending'] if p['id'] == rid]
    check('both sides show one code', pending[0]['code'], dev.code(answer))
    check('remote cannot confirm', call(direct, 'POST', f'/api/pairing/{rid}/confirm', {}, cookie)[0], 403)
    remote = call(direct, 'GET', '/api/pairing', headers={**cookie, 'X-TailRemote-Pairing-Device-ID': dev.id})[1]
    check('remote sees no pending list', ('pending' in remote, remote['trusted'], remote['devices']), (False, False, []))
    wrong = '%06d' % ((int(dev.code(answer)) + 1) % 1000000)
    check('wrong code', call(base, 'POST', f'/api/pairing/{rid}/confirm', {'code': wrong}, local)[0], 403)
    s, r, _ = call(base, 'POST', f'/api/pairing/{rid}/confirm', {'code': dev.code(answer)}, local)
    check('confirm', (s, r['device']['id'], r['device']['name']), (200, dev.id, dev.name))
    remote = call(direct, 'GET', '/api/pairing', headers={**cookie, 'X-TailRemote-Pairing-Device-ID': dev.id})[1]
    check('remote sees itself', (remote['trusted'], [d['id'] for d in remote['devices']], 'publicKey' in remote['devices'][0]),
          (True, [dev.id], False))

    check('proof signs in', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[0], 200)
    check('query is signed', call(direct, 'GET', '/api/status?a=1%202', headers=dev.proof('GET', '/api/status?a=1%202'))[0], 200)
    replay = dev.proof('GET', '/api/status')
    check('first use', call(direct, 'GET', '/api/status', headers=replay)[0], 200)
    s, r, _ = call(direct, 'GET', '/api/status', headers=replay)
    check('replay', (s, r['code'], r['authRequired']), (401, 'pairing_invalid', True))
    body = b'{"x":1}'
    check('changed body', call(direct, 'POST', '/api/control-state', b'{"x":2}', dev.proof('POST', '/api/control-state', body))[0], 401)
    check('good proof clears failures', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[0], 200)
    check('old timestamp', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status', at=time.time() - 90))[0], 401)
    check('changed path', call(direct, 'GET', '/api/status?b=1', headers=dev.proof('GET', '/api/status'))[0], 401)
    check('uploads take no proof', call(direct, 'POST', '/api/files/upload', b'x', dev.proof('POST', '/api/files/upload', b'x'))[0], 401)
    check('clears again', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[0], 200)
    codes = [call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/nope'))[0] for _ in range(6)]
    check('five failures lock the address', codes[-1], 429)
    check('the lock also covers good proofs', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[0], 429)
    call(base, 'POST', '/api/direct', {'enabled': False}, local)
    s, r, _ = call(base, 'POST', '/api/direct', {'enabled': True}, local)
    check('restart direct access', (s, r['enabled']), (200, True))
    token = r['token']
    cookie = login(direct, token)

    if offer:
        display = call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[1]['displays'][0]['id']
        body = json.dumps({'sdp': offer, 'displayID': display, 'fps': 60, 'clientId': 'contract'}).encode()
        headers = dev.proof('POST', '/api/offer', body)
        s, r, hdrs = call(direct, 'POST', '/api/offer', body, headers)
        check('offer', s, 200)
        message = (f"cc-offer-answer-v1\n{r['sessionID']}\n{sha(offer.encode())}\n{sha(r['sdp'].encode())}\n"
                   f"{headers['X-TailRemote-Device-Nonce']}").encode()
        try:
            Ed25519PublicKey.from_public_bytes(base64.b64decode(answer['hostPublicKey'])).verify(
                base64.b64decode(hdrs['X-TailRemote-Host-Signature']), message)
        except InvalidSignature:
            raise SystemExit('FAIL host signature')
        print('ok   host signature')
        check('one session', call(base, 'GET', '/api/status', headers=local)[1]['connections'], 1)

    check('remote cannot revoke', call(direct, 'DELETE', f'/api/pairing/{dev.id}/revoke', headers=cookie)[0], 403)
    check('revoke', call(base, 'DELETE', f'/api/pairing/{dev.id}/revoke', headers=local)[0], 200)
    check('revoke closes its sessions', call(base, 'GET', '/api/status', headers=local)[1]['connections'], 0)
    s, r, _ = call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))
    check('revoked', (s, r['code']), (401, 'pairing_revoked'))
    check('revoke twice', call(base, 'DELETE', f'/api/pairing/{dev.id}/revoke', headers=local)[0], 404)

    liar = Device()
    s, answer, _ = liar.request(direct, cookie)
    path = f"/api/pairing/{answer['requestID']}/reveal"
    check('commitment mismatch', call(direct, 'POST', path, {'nonce': b64(secrets.token_bytes(32))}, cookie)[0], 403)
    check('and the request is gone', call(direct, 'POST', path, {'nonce': b64(liar.nonce)}, cookie)[0], 404)
    bad = Device()
    bad.id = 'a/b'
    check('bad identity', bad.request(direct, cookie)[0], 400)
    check('unknown route', call(base, 'POST', '/api/pairing/x/y', {}, local)[0], 404)

    # One passcode: a device that sends it again with the reveal is trusted without comparing codes.
    check('only direct access offers it', [call(b, 'GET', '/api/status', headers=h)[1].get('pairingByPasscode')
                                           for b, h in ((direct, cookie), (base, local))], [True, None])

    def remember(who, to=direct, headers=cookie, **extra):
        rid = who.request(to, headers)[1]['requestID']
        body = {'nonce': b64(who.nonce), 'passcode': token, 'timestamp': time.time(), **extra}
        s, r, _ = call(to, 'POST', f'/api/pairing/{rid}/reveal', body, headers)
        left = [p for p in call(base, 'GET', '/api/pairing', headers=local)[1]['pending'] if p['id'] == rid]
        return s, r.get('trusted'), r.get('reason'), len(left)

    # Same Tailscale account: neither of these came through Tailscale, so neither may use it.
    check('no account sign-in here', [call(b, 'GET', '/api/status', headers=h)[1].get('pairingByAccount')
                                      for b, h in ((direct, cookie), (base, local))], [None, None])
    for to, headers in ((direct, cookie), (base, local)):
        for body, want in (({'account': True}, (200, False, 'unavailable')), ({'account': False}, (400, None, None)),
                           ({'account': 'yes'}, (400, None, None)), ({'account': True, 'passcode': token}, (400, None, None))):
            who = Device()
            rid = who.request(to, headers)[1]['requestID']
            s, r, _ = call(to, 'POST', f'/api/pairing/{rid}/reveal', {'nonce': b64(who.nonce), 'timestamp': time.time(), **body}, headers)
            check(f'account outside Tailscale {sorted(body)}', (s, r.get('trusted'), r.get('reason')), want)

    dev = Device('记住我')
    check('wrong passcode', remember(dev, passcode='ZZZZZZ'), (200, False, 'passcode', 0))
    check('empty passcode', remember(dev, passcode=''), (200, False, 'passcode', 0))
    check('clock too far off', remember(dev, timestamp=time.time() - 90), (200, False, 'clock', 0))
    check('no clock', remember(dev, timestamp=None), (200, False, 'clock', 0))
    check('no guessing outside direct access', remember(dev, base, local), (200, False, 'unavailable', 0))
    check('passcode must be text', remember(dev, passcode=123456)[0], 400)
    check('still a stranger', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[1]['code'], 'pairing_revoked')
    check('remembered', remember(dev, passcode=f'{token[:3]}-{token[3:]}'.lower()), (200, True, None, 0))
    check('no passcode needed', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[0], 200)
    check('again is fine', remember(dev), (200, True, None, 0))
    thief = Device()
    thief.id = dev.id
    check('another key cannot take over', remember(thief), (200, False, 'device', 0))
    check('the device is unharmed', call(direct, 'GET', '/api/status', headers=dev.proof('GET', '/api/status'))[0], 200)
    check('forget it', call(base, 'DELETE', f'/api/pairing/{dev.id}/revoke', headers=local)[0], 200)


def forget(base, local, direct):
    """Resets the passcode and removes every device: only for the private hosts started here."""
    token = call(base, 'GET', '/api/status', headers=local)[1]['direct']['token']
    cookie, devices = login(direct, token), [Device(str(i)) for i in range(3)]
    for dev in devices:
        rid = dev.request(direct, cookie)[1]['requestID']
        body = {'nonce': b64(dev.nonce), 'passcode': token, 'timestamp': time.time()}
        check('remember ' + dev.name, call(direct, 'POST', f'/api/pairing/{rid}/reveal', body, cookie)[1]['trusted'], True)
    r = call(base, 'POST', '/api/direct', {'rotateToken': True}, local)[1]
    check('a new passcode keeps devices', ('devicesForgotten' in r, len(call(base, 'GET', '/api/pairing', headers=local)[1]['devices'])), (False, 3))
    r = call(base, 'POST', '/api/direct', {'rotateToken': True, 'forgetDevices': True}, local)[1]
    check('unless asked to forget them', (r['devicesForgotten'], call(base, 'GET', '/api/pairing', headers=local)[1]['devices']), (True, []))
    check('the old passcode is dead', call(direct, 'POST', '/api/auth', {'token': token})[0], 401)
    check('and so is the device', call(direct, 'GET', '/api/status', headers=devices[0].proof('GET', '/api/status'))[1]['code'], 'pairing_revoked')


class Host:
    def __init__(self, binary, home, port):
        self.home, self.base = home, f'http://127.0.0.1:{port}'
        env = {**os.environ, 'HOME': home, 'XDG_CONFIG_HOME': home, 'LANG': 'zh_CN.UTF-8', 'TAILREMOTE_UPDATE_URL': 'http://127.0.0.1:9/'}
        self.log = open(os.path.join(home, 'log'), 'ab')
        self.binary, self.env, self.port = binary, env, port
        self.proc = subprocess.Popen([binary, 'up', '--no-serve', '--port', str(port)], env=env, stdout=self.log, stderr=self.log)
        for _ in range(100):
            try:
                self.local = {'X-TailRemote-Local': open(os.path.join(home, 'tailremote', 'local.key')).read().strip()}
                if call(self.base, 'GET', '/api/status', headers=self.local)[1].get('localSettings'):
                    return
            except (OSError, AttributeError):
                pass
            if self.proc.poll() is not None:
                break
            time.sleep(0.1)
        raise SystemExit('host did not start:\n' + open(os.path.join(home, 'log')).read())

    def cli(self, *args):
        r = subprocess.run([self.binary, 'pair', *args, '--port', str(self.port)], env=self.env, capture_output=True, text=True, timeout=20)
        return r.returncode, r.stdout + r.stderr

    def stop(self):
        self.proc.send_signal(signal.SIGTERM)
        check('clean exit', self.proc.wait(timeout=20), 0)


def launch(binary, offer):
    with tempfile.TemporaryDirectory() as home:
        state = os.path.join(home, 'tailremote', 'pairing.txt')
        host = Host(binary, home, 27442)
        direct = call(host.base, 'POST', '/api/direct', {'enabled': True, 'port': 27444}, host.local)[1]
        run(host.base, host.local, 'http://127.0.0.1:27444', direct['token'], offer)
        forget(host.base, host.local, 'http://127.0.0.1:27444')

        dev = Device('命令行')
        check('other processes on this machine are not local', dev.request(host.base)[0], 403)
        answer = dev.request(host.base, host.local)[1]
        call(host.base, 'POST', f"/api/pairing/{answer['requestID']}/reveal", {'nonce': b64(dev.nonce)}, host.local)
        listed = host.cli()
        check('command line shows the code', (listed[0], dev.code(answer) in listed[1], '命令行' in listed[1]), (0, True, True))
        check('command line allows', host.cli('allow', answer['requestID'])[0], 0)
        check('command line rejects a bad id', host.cli('allow', '../x')[0], 1)
        fingerprint = call(host.base, 'GET', '/api/status', headers=host.local)[1]['pairingHostFingerprint']
        host.stop()
        check('state file is private', oct(os.stat(state).st_mode & 0o777), '0o600')

        host = Host(binary, home, 27442)
        r = call(host.base, 'GET', '/api/pairing', headers=host.local)[1]
        check('survives a restart', (r['hostFingerprint'], [d['name'] for d in r['devices']]), (fingerprint, ['命令行']))
        check('command line revokes', host.cli('revoke', dev.id)[0], 0)
        host.stop()

        good = open(state, 'rb').read()
        open(state, 'wb').write(good[:-4])
        host = Host(binary, home, 27442)
        status = call(host.base, 'GET', '/api/status', headers=host.local)[1]
        check('damaged state disables pairing', (status['pairingSupported'], 'pairingHostFingerprint' in status), (False, False))
        s, r, _ = Device().request(host.base, host.local)
        check('and says so', (s, r['code']), (503, 'pairing_unavailable'))
        host.stop()
        check('and is never overwritten', open(state, 'rb').read(), good[:-4])


def fixture(binary, offer):
    with tempfile.TemporaryDirectory() as home:
        web, state = os.path.join(home, 'Web'), os.path.join(home, 'pairing.txt')
        os.mkdir(web)
        open(os.path.join(web, 'index.html'), 'w').close()

        def start():
            proc = subprocess.Popen([binary, web, home, os.path.join(home, 'local.key')], stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, text=True)
            base = 'http://127.0.0.1:' + proc.stdout.readline().strip()
            local = {'X-TailRemote-Local': open(os.path.join(home, 'local.key')).read().strip()}
            return proc, base, local

        def stop(proc):
            proc.communicate('stop\n', timeout=20)
            check('clean exit', proc.returncode, 0)

        proc, base, local = start()
        direct = call(base, 'POST', '/api/direct', {'enabled': True, 'port': 27444}, local)[1]
        run(base, local, 'http://127.0.0.1:27444', direct['token'], offer)
        forget(base, local, 'http://127.0.0.1:27444')
        dev = Device()
        answer = dev.request(base, local)[1]
        call(base, 'POST', f"/api/pairing/{answer['requestID']}/reveal", {'nonce': b64(dev.nonce)}, local)
        check('confirm by request', call(base, 'POST', f"/api/pairing/{answer['requestID']}/confirm", {}, local)[0], 200)
        stop(proc)

        proc, base, local = start()
        r = call(base, 'GET', '/api/pairing', headers=local)[1]
        check('survives a restart', (r['hostPublicKey'], [d['id'] for d in r['devices']]), (answer['hostPublicKey'], [dev.id]))
        stop(proc)

        good = open(state, 'rb').read()
        open(state, 'wb').write(good[:-4])
        proc, base, local = start()
        check('damaged state disables pairing', call(base, 'GET', '/api/status', headers=local)[1]['pairingSupported'], False)
        s, r, _ = Device().request(base, local)
        check('and says so', (s, r['code']), (503, 'pairing_unavailable'))
        stop(proc)
        check('and is never overwritten', open(state, 'rb').read(), good[:-4])


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    for name in ('launch', 'fixture', 'base', 'local-key', 'direct', 'token', 'offer'):
        p.add_argument('--' + name)
    a = p.parse_args()
    sdp = open(a.offer, newline='').read() if a.offer else None
    if a.launch:
        launch(os.path.abspath(a.launch), sdp)
    elif a.fixture:
        fixture(os.path.abspath(a.fixture), sdp)
    else:
        run(a.base, {'X-TailRemote-Local': a.local_key}, a.direct, a.token, sdp)
    print('PASS')
