#ifndef TAILRTC_CNG_ECP_ALT_H
#define TAILRTC_CNG_ECP_ALT_H

typedef struct mbedtls_ecp_group {
    mbedtls_ecp_group_id id;
    mbedtls_mpi P;
    mbedtls_mpi A;
    mbedtls_mpi B;
    mbedtls_ecp_point G;
    mbedtls_mpi N;
    size_t pbits;
    size_t nbits;
    /* CNG imports a complete X || Y || d blob. Keep the generated public
     * coordinates bound to their own group, including Mbed TLS group copies. */
    unsigned char has_cached_key;
    unsigned char cached_d[32];
    unsigned char cached_pub[64];
} mbedtls_ecp_group;

#endif /* TAILRTC_CNG_ECP_ALT_H */
