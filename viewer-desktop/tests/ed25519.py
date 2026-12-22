"""按 RFC 8032 写的 Ed25519，只供测试：与 C 实现互相独立，不防旁路攻击。"""
import hashlib

P = 2**255 - 19
L = 2**252 + 27742317777372353535851937790883648493
D = -121665 * pow(121666, P - 2, P) % P


def _recover(y, sign):
    x2 = (y * y - 1) * pow(D * y * y + 1, P - 2, P) % P
    x = pow(x2, (P + 3) // 8, P)
    if (x * x - x2) % P:
        x = x * pow(2, (P - 1) // 4, P) % P
    if y >= P or (x * x - x2) % P or (not x and sign):
        raise ValueError("不在曲线上")
    return (P - x if x & 1 != sign else x), y, 1, None


def _add(a, b):
    (x1, y1, z1, _), (x2, y2, z2, _) = a, b
    c, d = x1 * x2 % P, y1 * y2 % P
    z = z1 * z2 % P
    e, zz = D * c * d % P, z * z % P
    f, g = (zz - e) % P, (zz + e) % P
    return z * f * ((x1 + y1) * (x2 + y2) - c - d) % P, z * g * (d + c) % P, f * g % P, None


def _mul(n, point):
    out = (0, 1, 1, None)
    while n:
        if n & 1:
            out = _add(out, point)
        point = _add(point, point)
        n >>= 1
    return out


BASE = _recover(4 * pow(5, P - 2, P) % P, 0)


def _pack(point):
    x, y, z, _ = point
    i = pow(z, P - 2, P)
    return (y * i % P | (x * i % P & 1) << 255).to_bytes(32, "little")


def _unpack(data):
    n = int.from_bytes(data, "little")
    return _recover(n & (1 << 255) - 1, n >> 255)


def _hash(*parts):
    return int.from_bytes(hashlib.sha512(b"".join(parts)).digest(), "little")


def _expand(seed):
    h = hashlib.sha512(seed).digest()
    return int.from_bytes(h[:32], "little") & (1 << 254) - 8 | 1 << 254, h[32:]


def public(seed):
    return _pack(_mul(_expand(seed)[0], BASE))


def sign(seed, message):
    a, prefix = _expand(seed)
    r = _hash(prefix, message) % L
    head = _pack(_mul(r, BASE))
    return head + ((r + _hash(head, public(seed), message) * a) % L).to_bytes(32, "little")


def verify(key, signature, message):
    try:
        a, r = _unpack(key), _unpack(signature[:32])
    except ValueError:
        return False
    s = int.from_bytes(signature[32:], "little")
    return len(signature) == 64 and s < L and _pack(_mul(s, BASE)) == _pack(_add(r, _mul(_hash(signature[:32], key, message) % L, a)))


if __name__ == "__main__":
    # RFC 8032 7.1 的第 3 组向量
    seed = bytes.fromhex("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7")
    assert public(seed).hex() == "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"
    good = sign(seed, b"\xaf\x82")
    assert good.hex() == ("6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac"
                          "18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a")
    assert verify(public(seed), good, b"\xaf\x82") and not verify(public(seed), good, b"\xaf\x83")
    print("Ed25519 向量通过")
