#ifndef MYTERM_APPROVAL_H
#define MYTERM_APPROVAL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mt_approval mt_approval;
typedef struct mt_approval_tls mt_approval_tls;

enum {
    MT_APPROVAL_APPLICANT = 0,
    MT_APPROVAL_APPROVER = 1,
    MT_APPROVAL_CODE_BYTES = 8,
    MT_APPROVAL_MESSAGE_BYTES = 32,
    MT_APPROVAL_CONFIRMATION_BYTES = 32,
    MT_APPROVAL_MAX_BINDING_BYTES = 4096,
    MT_APPROVAL_TLS_MAX_PLAINTEXT = 65536,
    MT_APPROVAL_TLS_MAX_CIPHERTEXT = 69632
};

// The binding is the caller's validated, canonical transcript context.
mt_approval *mt_approval_start(int role, const uint8_t *code, size_t code_len,
                               const uint8_t *binding, size_t binding_len,
                               uint8_t message[MT_APPROVAL_MESSAGE_BYTES]);

int mt_approval_finish(mt_approval *context, const uint8_t *peer_message,
                       size_t peer_message_len,
                       uint8_t confirmation[MT_APPROVAL_CONFIRMATION_BYTES]);

int mt_approval_verify(mt_approval *context, const uint8_t *peer_confirmation,
                       size_t peer_confirmation_len);

void mt_approval_free(mt_approval *context);
int mt_approval_validate_agreement_key(const uint8_t *key, size_t key_len);

// Both peers authenticate the Ed25519 keys from their completed PAKE exchange.
mt_approval_tls *mt_approval_tls_new(int role, const uint8_t *identity_seed,
                                       size_t seed_len, const uint8_t *peer_key,
                                       size_t peer_key_len);
int mt_approval_tls_pump(mt_approval_tls *context, const uint8_t *input, size_t input_len,
                         uint8_t *ciphertext, size_t cipher_capacity, size_t *cipher_len,
                         uint8_t *plaintext, size_t plain_capacity, size_t *plain_len);
int mt_approval_tls_open(const mt_approval_tls *context);
int mt_approval_tls_send(mt_approval_tls *context, const uint8_t *input, size_t input_len);
int mt_approval_tls_close(mt_approval_tls *context);
int mt_approval_tls_peer_closed(const mt_approval_tls *context);
void mt_approval_tls_free(mt_approval_tls *context);

#ifdef __cplusplus
}
#endif

#endif
