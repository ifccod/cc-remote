#include "cc_pairing.h"
#include "monocypher-ed25519.h"
#include "monocypher.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------- SHA-256 (FIPS 180-4) ---------- */

typedef struct {
    uint32_t h[8];
    uint8_t block[64];
    uint64_t total;
} sha_t;

static uint32_t ror(uint32_t x, unsigned n) { return (x >> n) | (x << (32 - n)); }

static void sha_block(sha_t *s, const uint8_t *p)
{
    static const uint32_t K[64] = {
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};
    uint32_t w[64], v[8];
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
    for (int i = 16; i < 64; i++)
        w[i] = w[i - 16] + (ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3)) + w[i - 7] +
               (ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10));
    memcpy(v, s->h, sizeof(v));
    for (int i = 0; i < 64; i++) {
        uint32_t a = v[7] + (ror(v[4], 6) ^ ror(v[4], 11) ^ ror(v[4], 25)) + ((v[4] & v[5]) ^ (~v[4] & v[6])) + K[i] + w[i];
        uint32_t b = (ror(v[0], 2) ^ ror(v[0], 13) ^ ror(v[0], 22)) + ((v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]));
        memmove(v + 1, v, 7 * sizeof(v[0]));
        v[4] += a;
        v[0] = a + b;
    }
    for (int i = 0; i < 8; i++) s->h[i] += v[i];
}

static void sha_init(sha_t *s)
{
    static const uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    memcpy(s->h, h, sizeof(h));
    s->total = 0;
}

static void sha_add(sha_t *s, const void *data, size_t len)
{
    const uint8_t *p = data;
    while (len) {
        size_t used = (size_t)(s->total & 63), n = 64 - used < len ? 64 - used : len;
        memcpy(s->block + used, p, n);
        s->total += n;
        p += n;
        len -= n;
        if (used + n == 64) sha_block(s, s->block);
    }
}

static void sha_end(sha_t *s, uint8_t out[32])
{
    uint64_t bits = s->total * 8;
    uint8_t len[8];
    sha_add(s, "\x80", 1);
    while ((s->total & 63) != 56) sha_add(s, "", 1);
    for (int i = 0; i < 8; i++) len[i] = (uint8_t)(bits >> (56 - 8 * i));
    sha_add(s, len, 8);
    for (int i = 0; i < 32; i++) out[i] = (uint8_t)(s->h[i / 4] >> (24 - 8 * (i % 4)));
}

void cc_sha256(const void *data, size_t len, uint8_t out[32])
{
    sha_t s;
    sha_init(&s);
    sha_add(&s, data, len);
    sha_end(&s, out);
}

/* ---------- encoding ---------- */

void cc_hex32(const uint8_t in[32], char out[CC_HEX_32])
{
    for (int i = 0; i < 32; i++) {
        out[2 * i] = "0123456789abcdef"[in[i] >> 4];
        out[2 * i + 1] = "0123456789abcdef"[in[i] & 15];
    }
    out[64] = 0;
}

static bool hex32_decode(const char *in, uint8_t out[32])
{
    if (!in || strlen(in) != 64) return false;
    for (int i = 0; i < 64; i++) {
        char c = in[i];
        int v = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
        if (v < 0) return false;
        out[i / 2] = (uint8_t)(i & 1 ? out[i / 2] | v : v << 4);
    }
    return true;
}

static const char B64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

void cc_b64_encode(const uint8_t *in, size_t len, char *out)
{
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = (uint32_t)in[i] << 16 | (i + 1 < len ? (uint32_t)in[i + 1] << 8 : 0) | (i + 2 < len ? in[i + 2] : 0);
        *out++ = B64[v >> 18];
        *out++ = B64[v >> 12 & 63];
        *out++ = i + 1 < len ? B64[v >> 6 & 63] : '=';
        *out++ = i + 2 < len ? B64[v & 63] : '=';
    }
    *out = 0;
}

bool cc_b64_decode(const char *in, uint8_t *out, size_t len)
{
    size_t chars = (len + 2) / 3 * 4, pad = (3 - len % 3) % 3, n = 0;
    if (!in || strlen(in) != chars) return false;
    uint32_t v = 0;
    for (size_t i = 0; i < chars; i++) {
        const char *at = i < chars - pad ? strchr(B64, in[i]) : NULL;
        if (i >= chars - pad ? in[i] != '=' : !at) return false;
        v = v << 6 | (at ? (uint32_t)(at - B64) : 0);
        if (i % 4 == 3) {
            for (int s = 16; s >= 0; s -= 8) {
                if (n < len) out[n++] = (uint8_t)(v >> s);
                else if (v >> s & 255) return false; /* stray bits */
            }
            v = 0;
        }
    }
    return true;
}

void cc_iso8601(int64_t t, char out[21])
{
    /* Days-to-civil, Howard Hinnant's public-domain algorithm. */
    if (t < 0 || t > 253402300799) t = 0;
    int64_t days = t / 86400, z = days + 719468, era = z / 146097;
    unsigned s = (unsigned)(t % 86400), doe = (unsigned)(z - era * 146097);
    unsigned yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
    unsigned m = mp < 10 ? mp + 3 : mp - 9;
    unsigned y = (unsigned)(yoe + era * 400) + (m <= 2);
    char text[64]; /* wide enough for any unsigned, so the compiler can see it fits */
    snprintf(text, sizeof(text), "%04u-%02u-%02uT%02u:%02u:%02uZ", y % 10000, m, (doy - (153 * mp + 2) / 5 + 1) % 100,
             s / 3600, s / 60 % 60, s % 60);
    memcpy(out, text, 20);
    out[20] = 0;
}

/* ---------- messages ---------- */

static void add_text(sha_t *s, const char *t) { sha_add(s, t, strlen(t)); }

static void commitment_of(const char *client_key, const uint8_t nonce[32], uint8_t out[32])
{
    sha_t s;
    sha_init(&s);
    add_text(&s, "cc-pair-commit-v1\n");
    add_text(&s, client_key);
    sha_add(&s, nonce, 32);
    sha_end(&s, out);
}

void cc_pair_commitment(const char *client_key, const uint8_t nonce[32], char out[CC_HEX_32])
{
    uint8_t digest[32];
    commitment_of(client_key, nonce, digest);
    cc_hex32(digest, out);
}

void cc_pair_code(const char *host_key, const char *client_key, const uint8_t host_nonce[32],
                  const uint8_t client_nonce[32], char out[7])
{
    uint8_t d[32];
    sha_t s;
    sha_init(&s);
    add_text(&s, "cc-pair-sas-v2\n");
    add_text(&s, host_key);
    add_text(&s, client_key);
    sha_add(&s, host_nonce, 32);
    sha_add(&s, client_nonce, 32);
    sha_end(&s, d);
    uint32_t v = ((uint32_t)d[0] << 24 | (uint32_t)d[1] << 16 | (uint32_t)d[2] << 8 | d[3]) % 1000000u;
    for (int i = 5; i >= 0; i--, v /= 10) out[i] = (char)('0' + v % 10);
    out[6] = 0;
}

/* "timestamp\nnonce\nMETHOD\npath\nbodyhash"; malloc'd because paths carry queries. */
static char *join(size_t *len, size_t count, ...)
{
    va_list args;
    size_t total = 0;
    va_start(args, count);
    for (size_t i = 0; i < count; i++) total += strlen(va_arg(args, const char *)) + 1;
    va_end(args);
    char *text = malloc(total ? total : 1), *at = text;
    if (!text) return NULL;
    va_start(args, count);
    for (size_t i = 0; i < count; i++) {
        const char *part = va_arg(args, const char *);
        size_t n = strlen(part);
        memcpy(at, part, n);
        at += n;
        *at++ = i + 1 < count ? '\n' : 0;
    }
    va_end(args);
    *len = total - 1;
    return text;
}

static char *request_message(const char *timestamp, const char *nonce, const char *method, const char *path,
                             const void *body, size_t body_len, size_t *len)
{
    uint8_t digest[32];
    char hash[CC_HEX_32], upper[16];
    size_t n = strlen(method);
    if (n >= sizeof(upper)) return NULL;
    for (size_t i = 0; i <= n; i++) upper[i] = (char)(method[i] >= 'a' && method[i] <= 'z' ? method[i] - 32 : method[i]);
    cc_sha256(body_len ? body : "", body_len, digest);
    cc_hex32(digest, hash);
    return join(len, 5, timestamp, nonce, upper, path, hash);
}

static char *answer_message(const char *session_id, const char *offer, const char *answer, const char *nonce, size_t *len)
{
    uint8_t digest[32];
    char a[CC_HEX_32], b[CC_HEX_32];
    cc_sha256(offer, strlen(offer), digest);
    cc_hex32(digest, a);
    cc_sha256(answer, strlen(answer), digest);
    cc_hex32(digest, b);
    return join(len, 5, "cc-offer-answer-v1", session_id, a, b, nonce);
}

static bool sign(const uint8_t secret[64], char *message, size_t len, char out[CC_B64_64])
{
    uint8_t sig[64];
    if (!message) return false;
    crypto_ed25519_sign(sig, secret, (const uint8_t *)message, len);
    free(message);
    cc_b64_encode(sig, 64, out);
    return true;
}

static bool check(const uint8_t key[32], char *message, size_t len, const char *signature)
{
    uint8_t sig[64];
    bool ok = message && cc_b64_decode(signature, sig, 64) &&
              crypto_ed25519_check(sig, key, (const uint8_t *)message, len) == 0;
    free(message);
    return ok;
}

static void expand(const uint8_t seed[32], uint8_t secret[64], uint8_t key[32])
{
    uint8_t copy[32]; /* crypto_ed25519_key_pair wipes its seed */
    memcpy(copy, seed, 32);
    crypto_ed25519_key_pair(secret, key, copy);
}

void cc_pair_public_key(const uint8_t seed[32], uint8_t key[32])
{
    uint8_t secret[64];
    expand(seed, secret, key);
    crypto_wipe(secret, sizeof(secret));
}

bool cc_pair_sign_request(const uint8_t seed[32], const char *timestamp, const char *nonce, const char *method,
                          const char *path, const void *body, size_t body_len, char out[CC_B64_64])
{
    uint8_t secret[64], key[32];
    size_t len = 0;
    expand(seed, secret, key);
    char *message = request_message(timestamp, nonce, method, path, body, body_len, &len);
    bool ok = sign(secret, message, len, out);
    crypto_wipe(secret, sizeof(secret));
    return ok;
}

bool cc_pair_check_answer(const uint8_t host_key[32], const char *session_id, const char *offer, const char *answer,
                          const char *request_nonce, const char *signature)
{
    size_t len = 0;
    if (!request_nonce || !request_nonce[0]) return false;
    /* Exactly one distinct DTLS fingerprint, as the macOS viewer requires. */
    const char *first = NULL;
    size_t first_len = 0;
    for (const char *line = answer; *line;) {
        size_t n = strcspn(line, "\r\n");
        if (n > 14 && !memcmp(line, "a=fingerprint:", 14)) {
            if (first && (n != first_len || memcmp(first, line, n))) return false;
            first = line;
            first_len = n;
        }
        line += n;
        line += strspn(line, "\r\n");
    }
    if (!first) return false;
    char *message = answer_message(session_id, offer, answer, request_nonce, &len);
    return check(host_key, message, len, signature);
}

/* ---------- host state ---------- */

static bool id_ok(const char *id, size_t min)
{
    size_t n = id ? strlen(id) : 0;
    if (n < min || n > 128) return false;
    for (size_t i = 0; i < n; i++) {
        char c = id[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '_')) return false;
    }
    return true;
}

/* Drop control characters and U+202E, keep 80 code points, reject malformed UTF-8. */
static bool clean_name(const char *in, char out[CC_PAIR_NAME_CAP])
{
    size_t used = 0, count = 0;
    if (!in || !in[0]) return false;
    for (const uint8_t *p = (const uint8_t *)in; *p;) {
        size_t n = *p < 0x80 ? 1 : *p >= 0xC2 && *p < 0xE0 ? 2 : (*p & 0xF0) == 0xE0 ? 3 : *p >= 0xF0 && *p < 0xF5 ? 4 : 0;
        if (!n) return false;
        uint32_t c = n == 1 ? *p : *p & (0x7Fu >> n);
        for (size_t i = 1; i < n; i++) {
            if ((p[i] & 0xC0) != 0x80) return false;
            c = c << 6 | (p[i] & 0x3F);
        }
        if ((n == 3 && (c < 0x800 || (c >= 0xD800 && c < 0xE000))) || (n == 4 && (c < 0x10000 || c > 0x10FFFF))) return false;
        bool drop = c < 0x20 || (c >= 0x7F && c < 0xA0) || c == 0x202E;
        if (!drop && count < 80) {
            memcpy(out + used, p, n);
            used += n;
            count++;
        }
        p += n;
    }
    out[used] = 0;
    return true;
}

/* Text state, one record per line. Names are hex so they cannot break a line. */
static char *serialize(const cc_pairing_t *p, const cc_pair_device_t *devices, size_t count, size_t *len)
{
    size_t cap = 128 + count * (CC_PAIR_ID_CAP + 2 * CC_PAIR_NAME_CAP + CC_B64_32 + 40);
    char *text = malloc(cap), key[CC_B64_32];
    if (!text) return NULL;
    cc_b64_encode(p->seed, 32, key);
    int n = snprintf(text, cap, "cc-pairing 1\nkey %s\n", key);
    for (size_t i = 0; i < count; i++) {
        cc_b64_encode(devices[i].key, 32, key);
        n += snprintf(text + n, cap - (size_t)n, "device %s %s %lld ", devices[i].id, key, (long long)devices[i].paired_at);
        for (const uint8_t *c = (const uint8_t *)devices[i].name; *c; c++) n += snprintf(text + n, cap - (size_t)n, "%02x", *c);
        n += snprintf(text + n, cap - (size_t)n, ".\n");
    }
    n += snprintf(text + n, cap - (size_t)n, "end\n"); /* a truncated file must not parse */
    crypto_wipe(key, sizeof(key));
    *len = (size_t)n;
    return text;
}

static bool store(cc_pairing_t *p, const cc_pair_device_t *devices, size_t count)
{
    size_t len = 0;
    char *text = serialize(p, devices, count, &len);
    bool ok = text && p->save && p->save(p->save_ctx, text, len);
    if (text) crypto_wipe(text, len);
    free(text);
    return ok;
}

static bool parse(cc_pairing_t *p, char *text)
{
    bool ended = false, keyed = false;
    char *line = text, *next;
    if (strncmp(line, "cc-pairing 1\n", 13)) return false;
    for (line += 13; *line; line = next) {
        next = strchr(line, '\n');
        if (!next || ended) return false;
        *next++ = 0;
        if (!strcmp(line, "end")) {
            ended = true;
        } else if (!strncmp(line, "key ", 4)) {
            if (keyed || !cc_b64_decode(line + 4, p->seed, 32)) return false;
            keyed = true;
        } else if (!strncmp(line, "device ", 7)) {
            if (p->ndevices == CC_PAIR_MAX_DEVICES) return false;
            cc_pair_device_t *d = &p->devices[p->ndevices];
            char *f[4];
            f[0] = line + 7;
            for (int i = 1; i < 4; i++) {
                f[i] = strchr(f[i - 1], ' ');
                if (!f[i]) return false;
                *f[i]++ = 0;
            }
            size_t n = strlen(f[3]);
            char *stop = NULL;
            if (!id_ok(f[0], 8) || !cc_b64_decode(f[1], d->key, 32) || !n || f[3][n - 1] != '.' || !(n & 1) ||
                n / 2 >= CC_PAIR_NAME_CAP || cc_pair_find(p, f[0])) return false;
            snprintf(d->id, sizeof(d->id), "%s", f[0]);
            d->paired_at = strtoll(f[2], &stop, 10);
            if (!stop || *stop) return false;
            for (size_t i = 0; i < n / 2; i++) {
                char byte[3] = {f[3][2 * i], f[3][2 * i + 1], 0};
                if (strspn(byte, "0123456789abcdef") != 2) return false;
                d->name[i] = (char)strtoul(byte, NULL, 16);
            }
            d->name[n / 2] = 0;
            p->ndevices++;
        } else {
            return false;
        }
    }
    return ended && keyed;
}

bool cc_pair_load(cc_pairing_t *p, const char *text, size_t len, cc_pair_random_fn random, cc_pair_save_fn save, void *ctx)
{
    memset(p, 0, sizeof(*p));
    p->random = random;
    p->save = save;
    p->save_ctx = ctx;
    if (!random) return false;
    if (text) {
        char *copy = malloc(len + 1);
        if (!copy) return false;
        memcpy(copy, text, len);
        copy[len] = 0;
        bool ok = strlen(copy) == len && parse(p, copy);
        crypto_wipe(copy, len);
        free(copy);
        if (!ok) {
            cc_pair_wipe(p);
            return false;
        }
    } else if (!random(p->seed, 32) || !store(p, NULL, 0)) {
        cc_pair_wipe(p);
        return false;
    }
    expand(p->seed, p->secret, p->key);
    p->ready = true;
    return true;
}

void cc_pair_wipe(cc_pairing_t *p) { crypto_wipe(p, sizeof(*p)); }

static void drop_pending(cc_pairing_t *p, size_t i)
{
    memmove(p->pending + i, p->pending + i + 1, (--p->npending - i) * sizeof(p->pending[0]));
}

void cc_pair_prune(cc_pairing_t *p, cc_pair_time_t now)
{
    for (size_t i = 0; i < p->npending;) {
        if (p->pending[i].deadline_s <= now.mono_s) drop_pending(p, i);
        else i++;
    }
}

static cc_pair_pending_t *find_pending(cc_pairing_t *p, const char *id)
{
    for (size_t i = 0; id && i < p->npending; i++)
        if (!strcmp(p->pending[i].id, id)) return &p->pending[i];
    return NULL;
}

const cc_pair_device_t *cc_pair_find(const cc_pairing_t *p, const char *id)
{
    for (size_t i = 0; id && i < p->ndevices; i++)
        if (!strcmp(p->devices[i].id, id)) return &p->devices[i];
    return NULL;
}

int cc_pair_request(cc_pairing_t *p, cc_pair_time_t now, const char *device_id, const char *name, const char *key,
                    const char *commitment, const cc_pair_pending_t **out)
{
    cc_pair_pending_t next;
    uint8_t r[16];
    memset(&next, 0, sizeof(next));
    if (!p->ready) return 503;
    cc_pair_prune(p, now);
    if (!id_ok(device_id, 8) || !clean_name(name, next.name) || !cc_b64_decode(key, next.key, 32) ||
        !hex32_decode(commitment, next.commitment)) return 400;
    if (!p->random(r, sizeof(r)) || !p->random(next.host_nonce, 32)) return 503;
    r[6] = (uint8_t)((r[6] & 0x0F) | 0x40);
    r[8] = (uint8_t)((r[8] & 0x3F) | 0x80);
    for (int i = 0, n = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) next.id[n++] = '-';
        n += snprintf(next.id + n, 3, "%02X", r[i]);
    }
    snprintf(next.device_id, sizeof(next.device_id), "%s", device_id);
    next.deadline_s = now.mono_s + CC_PAIR_PENDING_TTL_S;
    next.expires_at = now.unix_s + CC_PAIR_PENDING_TTL_S;
    for (size_t i = 0; i < p->npending;) {
        if (!strcmp(p->pending[i].device_id, device_id)) drop_pending(p, i);
        else i++;
    }
    /* Requests are kept oldest first, and all share one lifetime. */
    if (p->npending == CC_PAIR_MAX_PENDING) drop_pending(p, 0);
    p->pending[p->npending] = next;
    *out = &p->pending[p->npending++];
    return 200;
}

int cc_pair_reveal(cc_pairing_t *p, cc_pair_time_t now, const char *id, const char *nonce_b64, const cc_pair_pending_t **out)
{
    uint8_t nonce[32], digest[32];
    char host[CC_B64_32], client[CC_B64_32];
    if (!p->ready) return 503;
    cc_pair_prune(p, now);
    cc_pair_pending_t *item = find_pending(p, id);
    if (!item || !cc_b64_decode(nonce_b64, nonce, 32)) return 404;
    if (item->revealed) return 409;
    cc_b64_encode(p->key, 32, host);
    cc_b64_encode(item->key, 32, client);
    commitment_of(client, nonce, digest);
    if (crypto_verify32(digest, item->commitment)) {
        drop_pending(p, (size_t)(item - p->pending));
        return 403;
    }
    cc_pair_code(host, client, item->host_nonce, nonce, item->code);
    item->revealed = true;
    *out = item;
    return 200;
}

int cc_pair_confirm(cc_pairing_t *p, cc_pair_time_t now, const char *id, const char *code, const cc_pair_device_t **out)
{
    if (!p->ready) return 503;
    cc_pair_prune(p, now);
    cc_pair_pending_t *item = find_pending(p, id);
    if (!item) return 404;
    if (!item->revealed || (code && strcmp(code, item->code))) return 403;
    cc_pair_device_t *next = calloc(CC_PAIR_MAX_DEVICES + 1, sizeof(*next));
    if (!next) return 503;
    size_t n = 0;
    for (size_t i = 0; i < p->ndevices; i++)
        if (strcmp(p->devices[i].id, item->device_id)) next[n++] = p->devices[i];
    memcpy(next[n].id, item->device_id, sizeof(next[n].id));
    memcpy(next[n].name, item->name, sizeof(next[n].name));
    memcpy(next[n].key, item->key, 32);
    next[n++].paired_at = now.unix_s;
    int status = n > CC_PAIR_MAX_DEVICES ? 409 : store(p, next, n) ? 200 : 503;
    if (status == 200) {
        memcpy(p->devices, next, n * sizeof(*next));
        p->ndevices = n;
        *out = &p->devices[n - 1];
        drop_pending(p, (size_t)(item - p->pending));
    }
    free(next);
    return status;
}

const char *cc_pair_remember(cc_pairing_t *p, cc_pair_time_t now, const char *id, double timestamp, const cc_pair_device_t **fresh)
{
    const char *why = NULL;
    const cc_pair_device_t *device = NULL;
    double skew = (double)now.unix_s - timestamp;
    *fresh = NULL;
    cc_pair_pending_t *item = find_pending(p, id);
    if (!item || !item->revealed) return "unavailable";
    const cc_pair_device_t *known = cc_pair_find(p, item->device_id);
    bool is_new = !known;
    /* With the clocks this far apart every signed request would be refused; NaN fails too. */
    if (!(skew >= -CC_PAIR_CLOCK_SKEW_S && skew <= CC_PAIR_CLOCK_SKEW_S)) why = "clock";
    /* Device IDs travel in clear on the LAN: another key must not take over a remembered device. */
    else if (known && crypto_verify32(known->key, item->key)) why = "device";
    else if (cc_pair_confirm(p, now, id, NULL, &device) != 200) why = "storage";
    if (why) cc_pair_reject(p, id);
    else if (is_new) *fresh = device;
    return why;
}

bool cc_pair_reject(cc_pairing_t *p, const char *id)
{
    cc_pair_pending_t *item = find_pending(p, id);
    if (item) drop_pending(p, (size_t)(item - p->pending));
    return item != NULL;
}

int cc_pair_revoke(cc_pairing_t *p, const char *id)
{
    if (!p->ready) return 503;
    const cc_pair_device_t *found = cc_pair_find(p, id);
    if (!found) return 404;
    size_t at = (size_t)(found - p->devices), n = p->ndevices - 1;
    cc_pair_device_t *next = malloc((n ? n : 1) * sizeof(*next));
    if (!next) return 503;
    memcpy(next, p->devices, at * sizeof(*next));
    memcpy(next + at, p->devices + at + 1, (n - at) * sizeof(*next));
    bool ok = store(p, next, n);
    if (ok) {
        memcpy(p->devices, next, n * sizeof(*next));
        p->ndevices = n;
    }
    free(next);
    return ok ? 200 : 503;
}

cc_pair_proof_t cc_pair_verify(cc_pairing_t *p, cc_pair_time_t now, const char *device_id, const char *timestamp,
                               const char *nonce, const char *method, const char *path, const void *body,
                               size_t body_len, const char *signature, bool consume)
{
    size_t len = 0;
    uint8_t seen[32];
    if (!p->ready || !id_ok(device_id, 8) || !id_ok(nonce, 16) || !timestamp || strlen(timestamp) > 32) return CC_PROOF_INVALID;
    const cc_pair_device_t *device = cc_pair_find(p, device_id);
    if (!device) return CC_PROOF_REVOKED;
    /* "seconds" or "seconds.fraction". strtod would follow the locale's decimal separator. */
    size_t digits = strspn(timestamp, "0123456789");
    const char *rest = timestamp + digits;
    if (!digits || digits > 12 || (*rest && (*rest != '.' || rest[1 + strspn(rest + 1, "0123456789")]))) return CC_PROOF_INVALID;
    int64_t skew = strtoll(timestamp, NULL, 10) - now.unix_s;
    if (skew < -CC_PAIR_CLOCK_SKEW_S || skew > CC_PAIR_CLOCK_SKEW_S) return CC_PROOF_INVALID;
    char *message = request_message(timestamp, nonce, method, path, body, body_len, &len);
    if (!check(device->key, message, len, signature)) return CC_PROOF_INVALID;
    if (!consume) return CC_PROOF_VALID;

    size_t keep = 0;
    bool replay = false;
    sha_t s;
    sha_init(&s);
    add_text(&s, device_id);
    add_text(&s, ":");
    add_text(&s, nonce);
    sha_end(&s, seen);
    for (size_t i = 0; i < p->nnonces; i++) {
        if (now.mono_s - p->nonces[i].seen_s > CC_PAIR_NONCE_TTL_S) continue;
        replay |= !memcmp(p->nonces[i].digest, seen, 32);
        p->nonces[keep++] = p->nonces[i];
    }
    p->nnonces = keep;
    /* Only a trusted device can fill this; refuse rather than forget a nonce. */
    if (replay || keep == CC_PAIR_MAX_NONCES) return CC_PROOF_INVALID;
    memcpy(p->nonces[keep].digest, seen, 32);
    p->nonces[keep].seen_s = now.mono_s;
    p->nnonces++;
    return CC_PROOF_VALID;
}

bool cc_pair_sign_answer(const cc_pairing_t *p, const char *session_id, const char *offer, const char *answer,
                         const char *request_nonce, char out[CC_B64_64])
{
    size_t len = 0;
    if (!p->ready) return false;
    char *message = answer_message(session_id, offer, answer, request_nonce ? request_nonce : "", &len);
    return sign(p->secret, message, len, out);
}
