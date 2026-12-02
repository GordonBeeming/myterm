#include "myterm_approval.h"

#include <openssl/crypto.h>
#include <openssl/curve25519.h>
#include <openssl/ec.h>
#include <openssl/hmac.h>
#include <openssl/nid.h>
#include <openssl/sha.h>
#include <stdlib.h>
#include <string.h>

enum approval_state { WAITING_FOR_MESSAGE, WAITING_FOR_CONFIRMATION, CONSUMED };

struct mt_approval {
    SPAKE2_CTX *spake;
    enum approval_state state;
    int role;
    uint8_t key[SPAKE2_MAX_KEY_SIZE];
    size_t key_len;
};

_Static_assert(MT_APPROVAL_MESSAGE_BYTES == SPAKE2_MAX_MSG_SIZE, "Unexpected SPAKE2 message width");
_Static_assert(MT_APPROVAL_CONFIRMATION_BYTES == SHA256_DIGEST_LENGTH, "Unexpected confirmation width");

static int valid_code(const uint8_t *code, size_t length) {
    if (!code || length != MT_APPROVAL_CODE_BYTES) return 0;
    for (size_t i = 0; i < length; ++i) {
        if (code[i] < '0' || code[i] > '9') return 0;
    }
    return 1;
}

static int confirmation(const mt_approval *context, int role, uint8_t *output) {
    const char *label = role == MT_APPROVAL_APPROVER ? "myterm-prototype-v0/approver-confirm"
                                                    : "myterm-prototype-v0/new-confirm";
    unsigned int length = 0;
    return HMAC(EVP_sha256(), context->key, context->key_len, (const uint8_t *)label,
                strlen(label), output, &length) && length == MT_APPROVAL_CONFIRMATION_BYTES;
}

static void consume(mt_approval *context) {
    context->state = CONSUMED;
    OPENSSL_cleanse(context->key, sizeof(context->key));
    context->key_len = 0;
    SPAKE2_CTX_free(context->spake);
    context->spake = NULL;
}

mt_approval *mt_approval_start(int role, const uint8_t *code, size_t code_len,
                               const uint8_t *binding, size_t binding_len,
                               uint8_t message[MT_APPROVAL_MESSAGE_BYTES]) {
    if ((role != MT_APPROVAL_APPLICANT && role != MT_APPROVAL_APPROVER) ||
        !valid_code(code, code_len) || !binding || binding_len == 0 ||
        binding_len > MT_APPROVAL_MAX_BINDING_BYTES || !message) return NULL;

    static const uint8_t applicant_prefix[] = "new:";
    static const uint8_t approver_prefix[] = "approver:";
    uint8_t applicant[sizeof(applicant_prefix) - 1 + MT_APPROVAL_MAX_BINDING_BYTES];
    uint8_t approver[sizeof(approver_prefix) - 1 + MT_APPROVAL_MAX_BINDING_BYTES];
    memcpy(applicant, applicant_prefix, sizeof(applicant_prefix) - 1);
    memcpy(applicant + sizeof(applicant_prefix) - 1, binding, binding_len);
    memcpy(approver, approver_prefix, sizeof(approver_prefix) - 1);
    memcpy(approver + sizeof(approver_prefix) - 1, binding, binding_len);
    const size_t applicant_len = sizeof(applicant_prefix) - 1 + binding_len;
    const size_t approver_len = sizeof(approver_prefix) - 1 + binding_len;

    mt_approval *context = calloc(1, sizeof(*context));
    if (!context) return NULL;
    context->role = role;
    context->state = WAITING_FOR_MESSAGE;
    context->spake = role == MT_APPROVAL_APPROVER
        ? SPAKE2_CTX_new(spake2_role_bob, approver, approver_len, applicant, applicant_len)
        : SPAKE2_CTX_new(spake2_role_alice, applicant, applicant_len, approver, approver_len);
    size_t message_len = 0;
    if (!context->spake || !SPAKE2_generate_msg(context->spake, message, &message_len,
                                               MT_APPROVAL_MESSAGE_BYTES, code, code_len) ||
        message_len != MT_APPROVAL_MESSAGE_BYTES) {
        mt_approval_free(context);
        return NULL;
    }
    return context;
}

int mt_approval_finish(mt_approval *context, const uint8_t *peer_message,
                       size_t peer_message_len,
                       uint8_t output[MT_APPROVAL_CONFIRMATION_BYTES]) {
    if (!context || context->state != WAITING_FOR_MESSAGE) return 0;
    if (!peer_message || peer_message_len != MT_APPROVAL_MESSAGE_BYTES || !output ||
        !SPAKE2_process_msg(context->spake, context->key, &context->key_len,
                            sizeof(context->key), peer_message, peer_message_len) ||
        !confirmation(context, context->role, output)) {
        consume(context);
        return 0;
    }
    SPAKE2_CTX_free(context->spake);
    context->spake = NULL;
    context->state = WAITING_FOR_CONFIRMATION;
    return 1;
}

int mt_approval_verify(mt_approval *context, const uint8_t *peer_confirmation,
                       size_t peer_confirmation_len) {
    if (!context || context->state != WAITING_FOR_CONFIRMATION) return 0;
    uint8_t expected[MT_APPROVAL_CONFIRMATION_BYTES];
    const int peer_role = context->role == MT_APPROVAL_APPROVER ? MT_APPROVAL_APPLICANT : MT_APPROVAL_APPROVER;
    const int verified = peer_confirmation && peer_confirmation_len == sizeof(expected) &&
        confirmation(context, peer_role, expected) &&
        CRYPTO_memcmp(peer_confirmation, expected, sizeof(expected)) == 0;
    OPENSSL_cleanse(expected, sizeof(expected));
    consume(context);
    return verified;
}

void mt_approval_free(mt_approval *context) {
    if (!context) return;
    consume(context);
    OPENSSL_cleanse(context, sizeof(*context));
    free(context);
}

int mt_approval_validate_agreement_key(const uint8_t *key, size_t key_len) {
    if (!key || key_len != 65 || key[0] != 4) return 0;
    EC_GROUP *group = EC_GROUP_new_by_curve_name(NID_X9_62_prime256v1);
    EC_POINT *point = group ? EC_POINT_new(group) : NULL;
    const int valid = point && EC_POINT_oct2point(group, point, key, key_len, NULL) &&
        !EC_POINT_is_at_infinity(group, point);
    EC_POINT_free(point);
    EC_GROUP_free(group);
    return valid;
}
