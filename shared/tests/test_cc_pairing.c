/* Vectors below were produced by CryptoKit with the same inputs, so a pass
 * means the C hosts and viewer interoperate with the macOS app. */
#include "../cc_pairing.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "CHECK failed at line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define HOST_KEY "A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg="
#define CLIENT_KEY "J07WsmgF0v6NBgUp7povKHY7aXbZxf0d7jj/NrO3aTk="
#define COMMIT "0a98c5ae4e0540db0203585cd58cb6791aa143162b5b7ed192b4e5296dda34a0"
#define REQ_SIG "JWYVOd8HZMnopBt5iQcZwOasWCK9e23wOIQ2gCLsOPhc4pxAHoM0ymMgXoz/f04uyG1KydYqLSMiWgRCoJOUAA=="
#define ANS_SIG "SgeMnszOjT/h8dQ4IueotH9YmBc4AYKgdNGEqxmLERh/wURuhb2/pJVyzT62D3/IveZnrauI98f7fQcDwFCKBg=="
#define NONCE "abcdefghij-ABCDEF_0123"
#define OFFER "v=0\r\no=offer\r\n"
#define ANSWER "v=0\r\na=fingerprint:sha-256 AA:BB\r\nm=video\r\na=fingerprint:sha-256 AA:BB\r\n"

static cc_pairing_t p, q;
static uint8_t next_byte;
static bool save_ok = true;
static char saved[65536];
static size_t saved_len;

static bool counting(uint8_t *out, size_t len)
{
    for (size_t i = 0; i < len; i++) out[i] = next_byte++;
    return true;
}
static bool save(void *ctx, const char *text, size_t len)
{
    (void)ctx;
    if (!save_ok || len >= sizeof(saved)) return false;
    memcpy(saved, text, len);
    saved[saved_len = len] = 0;
    return true;
}
static cc_pair_time_t at(int64_t s) { return (cc_pair_time_t){1766400000 + s, (uint64_t)(1000 + s)}; }

static void test_vectors(void)
{
    uint8_t seed[32], client[32], key[32], hn[32], cn[32], d[32];
    char text[CC_B64_64], hex[CC_HEX_32], code[7], iso[21];
    for (int i = 0; i < 32; i++) { seed[i] = (uint8_t)i; client[i] = (uint8_t)(200 - i); }
    memset(hn, 0xA5, 32); memset(cn, 0x5A, 32);
    cc_pair_public_key(seed, key); cc_b64_encode(key, 32, text); CHECK(!strcmp(text, HOST_KEY));
    CHECK(cc_pair_check_answer(key, "session-1", OFFER, ANSWER, NONCE, ANS_SIG));
    CHECK(!cc_pair_check_answer(key, "session-2", OFFER, ANSWER, NONCE, ANS_SIG));
    CHECK(!cc_pair_check_answer(key, "session-1", OFFER, ANSWER, "", ANS_SIG));
    CHECK(!cc_pair_check_answer(key, "session-1", OFFER, "v=0\r\n", NONCE, ANS_SIG));
    CHECK(!cc_pair_check_answer(key, "session-1", OFFER, ANSWER "a=fingerprint:sha-256 CC\r\n", NONCE, ANS_SIG));
    cc_pair_public_key(client, key); cc_b64_encode(key, 32, text); CHECK(!strcmp(text, CLIENT_KEY));
    cc_pair_commitment(CLIENT_KEY, cn, hex); CHECK(!strcmp(hex, COMMIT));
    cc_pair_code(HOST_KEY, CLIENT_KEY, hn, cn, code); CHECK(!strcmp(code, "531737"));
    CHECK(cc_pair_sign_request(client, "1766400000.25", NONCE, "post", "/api/offer?a=1", "{\"sdp\":\"x\"}", 11, text));
    printf("req %s\n", text);
    cc_sha256("abc", 3, d); cc_hex32(d, hex);
    CHECK(!strcmp(hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    cc_sha256("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 56, d); cc_hex32(d, hex);
    CHECK(!strcmp(hex, "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"));
    cc_iso8601(1766400000, iso); CHECK(!strcmp(iso, "2025-12-22T10:40:00Z"));
    cc_iso8601(951782400, iso); CHECK(!strcmp(iso, "2000-02-29T00:00:00Z"));
    CHECK(!cc_b64_decode("A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg", d, 32));
    CHECK(!cc_b64_decode("A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbh=", d, 32));
    CHECK(!cc_b64_decode("A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJV-bg=", d, 32));
}

static cc_pair_proof_t proof(int64_t skew, const char *nonce, const char *path, const char *body, bool consume)
{
    uint8_t client[32];
    char ts[32], sig[CC_B64_64];
    for (int i = 0; i < 32; i++) client[i] = (uint8_t)(200 - i);
    snprintf(ts, sizeof(ts), "%lld.75", (long long)(1766400000 + skew));
    CHECK(cc_pair_sign_request(client, ts, nonce, "POST", "/api/offer", "{}", 2, sig));
    return cc_pair_verify(&p, at(0), "device-one", ts, nonce, "POST", path, body, 2, sig, consume);
}

static void test_host(void)
{
    const cc_pair_pending_t *pending = NULL;
    const cc_pair_device_t *device = NULL;
    char id[CC_PAIR_REQUEST_CAP], nonce[CC_B64_32], commit[CC_HEX_32], sig[CC_B64_64], hk[CC_B64_32], code[7];
    uint8_t cn[32], wrong[32] = {0};
    memset(cn, 0x5A, 32); cc_b64_encode(cn, 32, nonce); cc_pair_commitment(CLIENT_KEY, cn, commit);
    next_byte = 0;
    CHECK(cc_pair_load(&p, NULL, 0, counting, save, NULL));
    cc_b64_encode(p.key, 32, hk); CHECK(!strcmp(hk, HOST_KEY));
    CHECK(cc_pair_sign_answer(&p, "session-1", OFFER, ANSWER, NONCE, sig)); printf("ans %s\n", sig);
    CHECK(!strcmp(sig, ANS_SIG) || cc_pair_check_answer(p.key, "session-1", OFFER, ANSWER, NONCE, sig));
    CHECK(cc_pair_verify(&p, at(0), "device-one", "1766400000.25", NONCE, "POST", "/api/offer?a=1", "{\"sdp\":\"x\"}", 11, REQ_SIG, true) == CC_PROOF_REVOKED);

    CHECK(cc_pair_request(&p, at(0), "short", "n", CLIENT_KEY, commit, &pending) == 400);
    CHECK(cc_pair_request(&p, at(0), "device/one", "n", CLIENT_KEY, commit, &pending) == 400);
    CHECK(cc_pair_request(&p, at(0), "device-one", "", CLIENT_KEY, commit, &pending) == 400);
    CHECK(cc_pair_request(&p, at(0), "device-one", "\xff", CLIENT_KEY, commit, &pending) == 400);
    CHECK(cc_pair_request(&p, at(0), "device-one", "n", "AAAA", commit, &pending) == 400);
    CHECK(cc_pair_request(&p, at(0), "device-one", "n", CLIENT_KEY, "abcd", &pending) == 400);

    /* Commitment must match; a wrong reveal burns the request. */
    CHECK(cc_pair_request(&p, at(0), "device-one", "n", CLIENT_KEY, commit, &pending) == 200);
    snprintf(id, sizeof(id), "%s", pending->id);
    CHECK(strlen(id) == 36 && id[14] == '4');
    CHECK(cc_pair_confirm(&p, at(1), id, NULL, &device) == 403); /* not revealed yet */
    char bad[CC_B64_32]; cc_b64_encode(wrong, 32, bad);
    CHECK(cc_pair_reveal(&p, at(1), id, bad, &pending) == 403);
    CHECK(cc_pair_reveal(&p, at(1), id, nonce, &pending) == 404);

    /* Name is cleaned: newline and right-to-left override removed. */
    CHECK(cc_pair_request(&p, at(0), "device-one", "\xE5\xB7\xA5\n\xE2\x80\xAE\xE4\xBD\x9C Pro", CLIENT_KEY, commit, &pending) == 200);
    CHECK(!strcmp(pending->name, "\xE5\xB7\xA5\xE4\xBD\x9C Pro"));
    snprintf(id, sizeof(id), "%s", pending->id);
    CHECK(cc_pair_reveal(&p, at(1), id, nonce, &pending) == 200);
    cc_pair_code(HOST_KEY, CLIENT_KEY, pending->host_nonce, cn, code); CHECK(!strcmp(code, pending->code));
    CHECK(cc_pair_reveal(&p, at(1), id, nonce, &pending) == 409);
    CHECK(cc_pair_confirm(&p, at(1), id, "xxxxxx", &device) == 403);
    save_ok = false;
    CHECK(cc_pair_confirm(&p, at(1), id, code, &device) == 503 && p.ndevices == 0 && p.npending == 1);
    save_ok = true;
    CHECK(cc_pair_confirm(&p, at(1), id, code, &device) == 200 && p.ndevices == 1 && p.npending == 0);

    /* Proofs: path, body, clock and replay are all bound. */
    CHECK(cc_pair_verify(&p, at(0), "device-one", "1766400000.25", NONCE, "POST", "/api/offer?a=1", "{\"sdp\":\"x\"}", 11, REQ_SIG, false) == CC_PROOF_VALID);
    CHECK(cc_pair_verify(&p, at(0), "device-one", "1766400000.25", NONCE, "GET", "/api/offer?a=1", "{\"sdp\":\"x\"}", 11, REQ_SIG, false) == CC_PROOF_INVALID);
    CHECK(proof(0, "nonce-0000000001", "/api/offer", "{}", true) == CC_PROOF_VALID);
    CHECK(proof(0, "nonce-0000000001", "/api/offer", "{}", true) == CC_PROOF_INVALID);
    CHECK(proof(0, "nonce-0000000002", "/api/other", "{}", true) == CC_PROOF_INVALID);
    CHECK(proof(0, "nonce-0000000003", "/api/offer", "[]", true) == CC_PROOF_INVALID);
    CHECK(proof(60, "nonce-0000000004", "/api/offer", "{}", true) == CC_PROOF_VALID);
    CHECK(proof(61, "nonce-0000000005", "/api/offer", "{}", true) == CC_PROOF_INVALID);
    CHECK(proof(-61, "nonce-0000000006", "/api/offer", "{}", true) == CC_PROOF_INVALID);
    CHECK(proof(0, "too-short", "/api/offer", "{}", true) == CC_PROOF_INVALID);
    CHECK(cc_pair_verify(&p, at(0), "device-one", "1766400000,2", NONCE, "POST", "/", "", 0, REQ_SIG, false) == CC_PROOF_INVALID);
    /* A nonce outlives the clock window in both directions. */
    CHECK(p.nonces[0].seen_s + CC_PAIR_NONCE_TTL_S > at(120).mono_s);

    /* Reload keeps identity and device; damaged text never becomes a new identity. */
    CHECK(cc_pair_load(&q, saved, saved_len, counting, save, NULL));
    CHECK(!memcmp(q.key, p.key, 32) && q.ndevices == 1 && !strcmp(q.devices[0].name, p.devices[0].name));
    char copy[4096]; memcpy(copy, saved, saved_len);
    for (size_t cut = 0; cut < saved_len; cut++) CHECK(!cc_pair_load(&q, copy, cut, counting, save, NULL) && !q.ready);
    CHECK(!strncmp(saved, copy, saved_len));

    /* Five pending at most, oldest first out, expiry after five minutes. */
    char first[CC_PAIR_REQUEST_CAP] = "";
    for (int i = 0; i < 6; i++) {
        char dev[32]; snprintf(dev, sizeof(dev), "device-%04d", i);
        CHECK(cc_pair_request(&p, at(i), dev, "n", CLIENT_KEY, commit, &pending) == 200);
        if (!i) snprintf(first, sizeof(first), "%s", pending->id);
    }
    CHECK(p.npending == 5 && !cc_pair_reject(&p, first) && cc_pair_reject(&p, pending->id) && p.npending == 4);
    cc_pair_prune(&p, at(303)); CHECK(p.npending == 1);

    CHECK(cc_pair_revoke(&p, "nobody-here") == 404);
    save_ok = false; CHECK(cc_pair_revoke(&p, "device-one") == 503 && p.ndevices == 1); save_ok = true;
    CHECK(cc_pair_revoke(&p, "device-one") == 200 && p.ndevices == 0);
    CHECK(proof(0, "nonce-0000000009", "/api/offer", "{}", true) == CC_PROOF_REVOKED);

    /* Remembering after a passcode login: clock, identity and storage all have to hold. */
    char other[CC_B64_32], other_commit[CC_HEX_32]; uint8_t seed2[32], key2[32];
    memset(seed2, 7, 32); cc_pair_public_key(seed2, key2); cc_b64_encode(key2, 32, other); cc_pair_commitment(other, cn, other_commit);
    p.npending = 0;
#define ASK(key, com) do { CHECK(cc_pair_request(&p, at(0), "device-one", "n", key, com, &pending) == 200); \
        snprintf(id, sizeof(id), "%s", pending->id); } while (0)
#define SHOW(key, com) do { ASK(key, com); CHECK(cc_pair_reveal(&p, at(0), id, nonce, &pending) == 200); } while (0)
    ASK(CLIENT_KEY, commit);
    CHECK(!strcmp(cc_pair_remember(&p, at(0), id, 1766400000, &device), "unavailable") && p.ndevices == 0); /* not revealed */
    SHOW(CLIENT_KEY, commit); CHECK(!strcmp(cc_pair_remember(&p, at(0), id, 1766400061, &device), "clock") && p.npending == 0);
    SHOW(CLIENT_KEY, commit); CHECK(!strcmp(cc_pair_remember(&p, at(0), id, -1, &device), "clock"));
    SHOW(CLIENT_KEY, commit); save_ok = false;
    CHECK(!strcmp(cc_pair_remember(&p, at(0), id, 1766400000, &device), "storage") && p.ndevices == 0 && p.npending == 0);
    save_ok = true;
    SHOW(CLIENT_KEY, commit); CHECK(!cc_pair_remember(&p, at(0), id, 1766399940.5, &device) && device && p.ndevices == 1 && p.npending == 0);
    SHOW(CLIENT_KEY, commit); CHECK(!cc_pair_remember(&p, at(0), id, 1766400000, &device) && !device && p.ndevices == 1);
    SHOW(other, other_commit);
    CHECK(!strcmp(cc_pair_remember(&p, at(0), id, 1766400000, &device), "device") && p.ndevices == 1);
    CHECK(memcmp(p.devices[0].key, key2, 32) != 0);
    CHECK(!strcmp(cc_pair_remember(&p, at(0), "no-such-request", 1766400000, &device), "unavailable"));
    cc_pair_wipe(&p); CHECK(!p.ready);
}

int main(void)
{
    test_vectors();
    test_host();
    puts("test_cc_pairing: PASS");
    return 0;
}
