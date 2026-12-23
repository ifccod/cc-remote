#ifndef CC_PAIRING_H
#define CC_PAIRING_H
/*
 * Device pairing shared by the Windows and Linux hosts and the desktop viewer.
 * Wire-compatible with macos/Sources/TailRemote/Pairing.swift and the
 * /api/pairing routes in HostController.swift; keep the three in step.
 *
 * Not thread-safe: hosts call it under their own state lock.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CC_PAIR_MAX_DEVICES 64
#define CC_PAIR_MAX_PENDING 5
#define CC_PAIR_MAX_NONCES 4096
#define CC_PAIR_ID_CAP 129
#define CC_PAIR_NAME_CAP 321 /* 80 code points of UTF-8 */
#define CC_PAIR_REQUEST_CAP 37
#define CC_PAIR_PENDING_TTL_S 300
#define CC_PAIR_CLOCK_SKEW_S 60
#define CC_PAIR_NONCE_TTL_S (CC_PAIR_CLOCK_SKEW_S * 2 + 5)

#define CC_B64_32 45 /* base64 of 32 bytes, with NUL */
#define CC_B64_64 89
#define CC_HEX_32 65

/* Cryptographically secure random bytes; false aborts the operation. */
typedef bool (*cc_pair_random_fn)(uint8_t *out, size_t len);
/* Persist the serialized state before it takes effect. */
typedef bool (*cc_pair_save_fn)(void *ctx, const char *text, size_t len);

typedef struct {
    char id[CC_PAIR_ID_CAP];
    char name[CC_PAIR_NAME_CAP];
    uint8_t key[32];
    int64_t paired_at;
} cc_pair_device_t;

typedef struct {
    char id[CC_PAIR_REQUEST_CAP];
    char device_id[CC_PAIR_ID_CAP];
    char name[CC_PAIR_NAME_CAP];
    uint8_t key[32];
    uint8_t commitment[32];
    uint8_t host_nonce[32];
    bool revealed;
    bool prompted; /* for the host's own dialog; the core never reads it */
    char code[7];
    uint64_t deadline_s; /* monotonic */
    int64_t expires_at;  /* wall clock, for display */
} cc_pair_pending_t;

typedef struct {
    uint8_t digest[32];
    uint64_t seen_s;
} cc_pair_nonce_t;

typedef struct {
    bool ready;
    uint8_t seed[32], secret[64], key[32];
    cc_pair_device_t devices[CC_PAIR_MAX_DEVICES];
    size_t ndevices;
    cc_pair_pending_t pending[CC_PAIR_MAX_PENDING];
    size_t npending;
    cc_pair_nonce_t nonces[CC_PAIR_MAX_NONCES];
    size_t nnonces;
    cc_pair_random_fn random;
    cc_pair_save_fn save;
    void *save_ctx;
} cc_pairing_t;

typedef struct {
    int64_t unix_s;
    uint64_t mono_s;
} cc_pair_time_t;

typedef enum { CC_PROOF_VALID, CC_PROOF_REVOKED, CC_PROOF_INVALID } cc_pair_proof_t;

/* ---------- host ---------- */

/* text == NULL creates and saves a new identity. Unreadable text fails and
 * never replaces the stored identity. */
bool cc_pair_load(cc_pairing_t *p, const char *text, size_t len, cc_pair_random_fn random,
                  cc_pair_save_fn save, void *save_ctx);
void cc_pair_wipe(cc_pairing_t *p);
void cc_pair_prune(cc_pairing_t *p, cc_pair_time_t now);

/* These return the HTTP status the route answers with; 200 is success. */
int cc_pair_request(cc_pairing_t *p, cc_pair_time_t now, const char *device_id, const char *name,
                    const char *key_b64, const char *commitment_hex, const cc_pair_pending_t **out);
int cc_pair_reveal(cc_pairing_t *p, cc_pair_time_t now, const char *request_id, const char *nonce_b64,
                   const cc_pair_pending_t **out);
/* code may be NULL when the user confirmed the exact request on this machine. */
int cc_pair_confirm(cc_pairing_t *p, cc_pair_time_t now, const char *request_id, const char *code,
                    const cc_pair_device_t **out);
/* The device logged in with the passcode, already checked by the caller, and sent it again with the
 * reveal: trust it without comparing codes. Returns NULL when it is remembered, otherwise the "reason"
 * to answer with. The request is gone either way. *fresh is the device if it was not known before. */
const char *cc_pair_remember(cc_pairing_t *p, cc_pair_time_t now, const char *request_id, double timestamp,
                             const cc_pair_device_t **fresh);
bool cc_pair_reject(cc_pairing_t *p, const char *request_id);
int cc_pair_revoke(cc_pairing_t *p, const char *device_id);
const cc_pair_device_t *cc_pair_find(const cc_pairing_t *p, const char *device_id);

/* path includes the raw query. consume records the nonce against replay. */
cc_pair_proof_t cc_pair_verify(cc_pairing_t *p, cc_pair_time_t now, const char *device_id, const char *timestamp,
                               const char *nonce, const char *method, const char *path, const void *body,
                               size_t body_len, const char *signature_b64, bool consume);
bool cc_pair_sign_answer(const cc_pairing_t *p, const char *session_id, const char *offer, const char *answer,
                         const char *request_nonce, char out[CC_B64_64]);

/* ---------- viewer ---------- */

void cc_pair_public_key(const uint8_t seed[32], uint8_t key[32]);
void cc_pair_commitment(const char *client_key_b64, const uint8_t client_nonce[32], char out[CC_HEX_32]);
void cc_pair_code(const char *host_key_b64, const char *client_key_b64, const uint8_t host_nonce[32],
                  const uint8_t client_nonce[32], char out[7]);
bool cc_pair_sign_request(const uint8_t seed[32], const char *timestamp, const char *nonce, const char *method,
                          const char *path, const void *body, size_t body_len, char out[CC_B64_64]);
bool cc_pair_check_answer(const uint8_t host_key[32], const char *session_id, const char *offer, const char *answer,
                          const char *request_nonce, const char *signature_b64);

/* ---------- encoding ---------- */

void cc_sha256(const void *data, size_t len, uint8_t out[32]);
void cc_hex32(const uint8_t in[32], char out[CC_HEX_32]);
void cc_b64_encode(const uint8_t *in, size_t len, char *out); /* out: 4 * ceil(len / 3) + 1 */
bool cc_b64_decode(const char *in, uint8_t *out, size_t len); /* exactly len bytes, canonical padding */
void cc_iso8601(int64_t unix_s, char out[21]);

#ifdef __cplusplus
}
#endif
#endif
