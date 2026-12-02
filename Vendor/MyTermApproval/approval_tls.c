#include "myterm_approval.h"

#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <stdlib.h>
#include <string.h>

struct mt_approval_tls {
    SSL_CTX *context;
    SSL *tls;
    uint8_t peer_key[32];
    int authenticated;
    int failed;
};

static enum ssl_verify_result_t verify_pin(SSL *tls, uint8_t *alert) {
    mt_approval_tls *channel = SSL_get_app_data(tls);
    STACK_OF(X509) *chain = SSL_get_peer_full_cert_chain(tls);
    if (!channel || !chain || sk_X509_num(chain) != 1) {
        *alert = SSL_AD_BAD_CERTIFICATE;
        return ssl_verify_invalid;
    }
    X509 *certificate = sk_X509_value(chain, 0);
    EVP_PKEY *key = X509_get_pubkey(certificate);
    uint8_t raw[32];
    size_t length = sizeof(raw);
    const int valid = key && EVP_PKEY_id(key) == EVP_PKEY_ED25519 &&
        EVP_PKEY_get_raw_public_key(key, raw, &length) && length == sizeof(raw) &&
        CRYPTO_memcmp(raw, channel->peer_key, sizeof(raw)) == 0 &&
        X509_cmp_current_time(X509_get0_notBefore(certificate)) < 0 &&
        X509_cmp_current_time(X509_get0_notAfter(certificate)) > 0;
    EVP_PKEY_free(key);
    channel->authenticated = valid;
    if (!valid) *alert = SSL_AD_BAD_CERTIFICATE;
    return valid ? ssl_verify_ok : ssl_verify_invalid;
}

static int install_identity(SSL_CTX *context, const uint8_t *seed, size_t length) {
    EVP_PKEY *key = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL, seed, length);
    X509 *certificate = X509_new();
    X509_NAME *name = certificate ? X509_get_subject_name(certificate) : NULL;
    const int installed = key && name && X509_set_version(certificate, 2) &&
        ASN1_INTEGER_set(X509_get_serialNumber(certificate), 1) &&
        X509_gmtime_adj(X509_getm_notBefore(certificate), -60) &&
        X509_gmtime_adj(X509_getm_notAfter(certificate), 600) &&
        X509_set_pubkey(certificate, key) &&
        X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
                                  (const uint8_t *)"MyTerm approval endpoint", -1, -1, 0) &&
        X509_set_issuer_name(certificate, name) && X509_sign(certificate, key, NULL) &&
        SSL_CTX_use_certificate(context, certificate) && SSL_CTX_use_PrivateKey(context, key) &&
        SSL_CTX_check_private_key(context);
    EVP_PKEY_free(key);
    X509_free(certificate);
    return installed;
}

mt_approval_tls *mt_approval_tls_new(int role, const uint8_t *identity_seed,
                                       size_t seed_len, const uint8_t *peer_key,
                                       size_t peer_key_len) {
    if ((role != MT_APPROVAL_APPLICANT && role != MT_APPROVAL_APPROVER) ||
        !identity_seed || seed_len != 32 || !peer_key || peer_key_len != 32) return NULL;
    mt_approval_tls *channel = calloc(1, sizeof(*channel));
    if (!channel) return NULL;
    memcpy(channel->peer_key, peer_key, sizeof(channel->peer_key));
    channel->context = SSL_CTX_new(TLS_method());
    const uint16_t algorithms[] = { SSL_SIGN_ED25519 };
    if (!channel->context || !install_identity(channel->context, identity_seed, seed_len) ||
        !SSL_CTX_set_min_proto_version(channel->context, TLS1_3_VERSION) ||
        !SSL_CTX_set_max_proto_version(channel->context, TLS1_3_VERSION) ||
        !SSL_CTX_set_num_tickets(channel->context, 0) ||
        !SSL_CTX_set_signing_algorithm_prefs(channel->context, algorithms, 1) ||
        !SSL_CTX_set_verify_algorithm_prefs(channel->context, algorithms, 1)) goto fail;
    SSL_CTX_set_options(channel->context, SSL_OP_NO_TICKET);
    SSL_CTX_set_session_cache_mode(channel->context, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_early_data_enabled(channel->context, 0);
    SSL_CTX_set_custom_verify(channel->context, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, verify_pin);
    channel->tls = SSL_new(channel->context);
    if (!channel->tls || !SSL_set_app_data(channel->tls, channel)) goto fail;
    BIO *incoming = BIO_new(BIO_s_mem());
    BIO *outgoing = BIO_new(BIO_s_mem());
    if (!incoming || !outgoing) { BIO_free(incoming); BIO_free(outgoing); goto fail; }
    BIO_set_mem_eof_return(incoming, -1);
    SSL_set_bio(channel->tls, incoming, outgoing);
    if (role == MT_APPROVAL_APPROVER) SSL_set_accept_state(channel->tls);
    else SSL_set_connect_state(channel->tls);
    return channel;
fail:
    mt_approval_tls_free(channel);
    return NULL;
}

static int waiting(int error) {
    return error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE;
}

int mt_approval_tls_open(const mt_approval_tls *channel) {
    return channel && !channel->failed && channel->authenticated && SSL_is_init_finished(channel->tls) &&
        SSL_version(channel->tls) == TLS1_3_VERSION && !SSL_session_reused(channel->tls);
}

int mt_approval_tls_pump(mt_approval_tls *channel, const uint8_t *input, size_t input_len,
                        uint8_t *ciphertext, size_t cipher_capacity, size_t *cipher_len,
                        uint8_t *plaintext, size_t plain_capacity, size_t *plain_len) {
    if (!channel || channel->failed || !ciphertext || !plaintext || !cipher_len || !plain_len ||
        input_len > MT_APPROVAL_TLS_MAX_CIPHERTEXT || (input_len && !input)) return 0;
    *cipher_len = 0;
    *plain_len = 0;
    BIO *incoming = SSL_get_rbio(channel->tls);
    BIO *outgoing = SSL_get_wbio(channel->tls);
    if (BIO_ctrl_pending(incoming) > MT_APPROVAL_TLS_MAX_CIPHERTEXT - input_len ||
        (input_len && BIO_write(incoming, input, (int)input_len) != (int)input_len)) goto fail;
    if (!SSL_is_init_finished(channel->tls)) {
        ERR_clear_error();
        const int result = SSL_do_handshake(channel->tls);
        if (result != 1 && !waiting(SSL_get_error(channel->tls, result))) goto fail;
    }
    if (mt_approval_tls_open(channel)) {
        uint8_t record[16384];
        for (;;) {
            ERR_clear_error();
            const int got = SSL_read(channel->tls, record, sizeof(record));
            if (got > 0) {
                if ((size_t)got > plain_capacity - *plain_len ||
                    (size_t)got > MT_APPROVAL_TLS_MAX_PLAINTEXT - *plain_len) {
                    OPENSSL_cleanse(record, sizeof(record));
                    goto fail;
                }
                memcpy(plaintext + *plain_len, record, (size_t)got);
                *plain_len += (size_t)got;
                OPENSSL_cleanse(record, (size_t)got);
            } else {
                const int error = SSL_get_error(channel->tls, got);
                if (error != SSL_ERROR_ZERO_RETURN && !waiting(error)) goto fail;
                break;
            }
        }
    }
    const size_t pending = BIO_ctrl_pending(outgoing);
    if (pending > cipher_capacity || pending > MT_APPROVAL_TLS_MAX_CIPHERTEXT) goto fail;
    if (pending && BIO_read(outgoing, ciphertext, (int)pending) != (int)pending) goto fail;
    *cipher_len = pending;
    return 1;
fail:
    OPENSSL_cleanse(plaintext, *plain_len);
    *plain_len = 0;
    channel->failed = 1;
    return 0;
}

int mt_approval_tls_send(mt_approval_tls *channel, const uint8_t *input, size_t input_len) {
    if (!mt_approval_tls_open(channel) || !input || !input_len || input_len > MT_APPROVAL_TLS_MAX_PLAINTEXT ||
        SSL_get_shutdown(channel->tls) || BIO_ctrl_pending(SSL_get_wbio(channel->tls))) return 0;
    ERR_clear_error();
    if (SSL_write(channel->tls, input, (int)input_len) == (int)input_len) return 1;
    channel->failed = 1;
    return 0;
}

int mt_approval_tls_close(mt_approval_tls *channel) {
    if (!mt_approval_tls_open(channel)) return 0;
    ERR_clear_error();
    const int result = SSL_shutdown(channel->tls);
    if (result >= 0 || waiting(SSL_get_error(channel->tls, result))) return 1;
    channel->failed = 1;
    return 0;
}

int mt_approval_tls_peer_closed(const mt_approval_tls *channel) {
    return mt_approval_tls_open(channel) && (SSL_get_shutdown(channel->tls) & SSL_RECEIVED_SHUTDOWN) != 0;
}

void mt_approval_tls_free(mt_approval_tls *channel) {
    if (!channel) return;
    SSL_free(channel->tls);
    SSL_CTX_free(channel->context);
    OPENSSL_cleanse(channel, sizeof(*channel));
    free(channel);
}
