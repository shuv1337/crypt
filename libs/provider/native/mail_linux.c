// Linux transport for `extern service NativeMail` (mail_wire.h): non-blocking TCP sockets
// paired with system OpenSSL 3.0+ implicit TLS 1.2+ and system certificate verification.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "mail_wire.h"

#include <errno.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/opensslv.h>
#include <openssl/ssl.h>
#include <openssl/x509_vfy.h>
#include <openssl/x509v3.h>

#if !defined(OPENSSL_VERSION_NUMBER) || OPENSSL_VERSION_NUMBER < 0x30000000L
#error "OpenSSL 3.0 or newer is required"
#endif

enum {
    MAIL_MAX_CONNS = 64,
    MAIL_MAX_LOOKUPS = 64,
    MAIL_HOST_MAX = 253
};

enum {
    SLOT_FREE = 0,
    SLOT_OPENING = 1,
    SLOT_LIVE = 2
};

struct mail_conn {
    uint64_t id;
    SSL *ssl;
    int fd;
    int bio_eof;
    int bio_errno;
    int handshake_done;
    int eof;
    int killed;
    int busy;
    int closing;
    uint64_t cancel_gen;
};

struct table_slot {
    int state;
    uint64_t id;
    struct mail_conn *conn;
};

struct lookup_req {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    char host[MAIL_HOST_MAX + 1];
    char port[6];
    struct addrinfo *res;
    int gai_rc;
    int done;
    int refs;
};

static pthread_mutex_t g_init_lock = PTHREAD_MUTEX_INITIALIZER;
static BIO_METHOD *g_bio_meth = NULL;
static SSL_CTX *g_ssl_ctx = NULL;

static pthread_mutex_t g_table_lock = PTHREAD_MUTEX_INITIALIZER;
static struct table_slot g_table[MAIL_MAX_CONNS];
static uint64_t g_next_conn_id = 1;
static _Atomic uint64_t g_cancel_gen = 0;

static pthread_mutex_t g_lookup_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t g_active_lookups = 0;

static size_t clamp_u64_to_size(uint64_t v) {
#if UINT64_MAX > SIZE_MAX
    if (v > (uint64_t)SIZE_MAX) {
        return SIZE_MAX;
    }
#endif
    return (size_t)v;
}

static int monotonic_now_ns(uint64_t *out_ns) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0) {
        return 0;
    }
    uint64_t sec = (uint64_t)ts.tv_sec;
    uint64_t nsec = (uint64_t)ts.tv_nsec;
    if (sec > (UINT64_MAX - nsec) / 1000000000ULL) {
        *out_ns = UINT64_MAX;
    } else {
        *out_ns = sec * 1000000000ULL + nsec;
    }
    return 1;
}

static uint64_t compute_deadline_ns(uint64_t now_ns, uint64_t timeout_ms) {
    if (timeout_ms > UINT64_MAX / 1000000ULL) {
        return UINT64_MAX;
    }
    uint64_t span_ns = timeout_ms * 1000000ULL;
    if (span_ns > UINT64_MAX - now_ns) {
        return UINT64_MAX;
    }
    return now_ns + span_ns;
}

static struct timespec ns_to_timespec(uint64_t ns) {
    struct timespec ts;
    uint64_t sec = ns / 1000000000ULL;
    uint64_t nsec = ns % 1000000000ULL;
    uint64_t max_sec = (uint64_t)LONG_MAX;
    if (sec > max_sec) {
        ts.tv_sec = (time_t)max_sec;
        ts.tv_nsec = 999999999L;
    } else {
        ts.tv_sec = (time_t)sec;
        ts.tv_nsec = (long)nsec;
    }
    return ts;
}

// Same DNS host grammar and ASCII lowering as `wire_host` in wire.blood.
static int validate_and_lower_host(const uint8_t *host, uint64_t host_len,
                                   char out[MAIL_HOST_MAX + 1]) {
    if (host == NULL || host_len == 0 || host_len > (uint64_t)MAIL_HOST_MAX) {
        return 0;
    }
    size_t n = (size_t)host_len;
    size_t dots = 0;
    size_t label = 0;
    int digits = 1;
    uint8_t prev = (uint8_t)'.';

    for (size_t i = 0; i < n; i++) {
        uint8_t c = host[i];
        if (c == (uint8_t)'.') {
            if (label == 0 || prev == (uint8_t)'-') {
                return 0;
            }
            dots++;
            label = 0;
            digits = 1;
            out[i] = '.';
        } else {
            int upper = (c >= (uint8_t)'A' && c <= (uint8_t)'Z');
            int lower = (c >= (uint8_t)'a' && c <= (uint8_t)'z');
            int digit = (c >= (uint8_t)'0' && c <= (uint8_t)'9');
            if (!upper && !lower && !digit && c != (uint8_t)'-') {
                return 0;
            }
            if ((c == (uint8_t)'-' && label == 0) || label >= 63) {
                return 0;
            }
            if (!digit) {
                digits = 0;
            }
            label++;
            uint8_t low = upper ? (uint8_t)(c + 32u) : c;
            out[i] = (char)low;
        }
        prev = c;
    }

    if (label == 0 || prev == (uint8_t)'-' || digits || dots == 0) {
        return 0;
    }

    size_t last = n - label;
    if (label >= 2 && out[last] == '0' && out[last + 1] == 'x') {
        int hex = 1;
        for (size_t i = last + 2; i < n; i++) {
            char ch = out[i];
            if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))) {
                hex = 0;
            }
        }
        if (hex) {
            return 0;
        }
    }

    out[n] = '\0';
    return 1;
}

static void format_port(uint16_t port, char out[6]) {
    char tmp[5];
    size_t count = 0;
    unsigned int v = (unsigned int)port;
    while (v > 0u) {
        tmp[count++] = (char)('0' + (v % 10u));
        v /= 10u;
    }
    for (size_t i = 0; i < count; i++) {
        out[i] = tmp[count - 1u - i];
    }
    out[count] = '\0';
}

static int is_exhaustion_or_bug_errno(int err, int during_connect) {
    if (err == ENOMEM || err == ENOBUFS || err == EMFILE || err == ENFILE) {
        return 1;
    }
    if (err == EBADF || err == ENOTSOCK || err == EFAULT ||
        err == EISCONN || err == EDESTADDRREQ) {
        return 1;
    }
    if (!during_connect && err == EINVAL) {
        return 1;
    }
    return 0;
}

static uint32_t map_gai_error(int rc) {
    if (rc == EAI_MEMORY || rc == EAI_SYSTEM || rc == EAI_BADFLAGS ||
        rc == EAI_FAMILY || rc == EAI_SOCKTYPE || rc == EAI_SERVICE
#ifdef EAI_OVERFLOW
        || rc == EAI_OVERFLOW
#endif
    ) {
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    return (uint32_t)BLOOD_CRYPT_MAIL_NO_ADDRESS;
}

static int mail_bio_create(BIO *bio) {
    BIO_set_data(bio, NULL);
    BIO_set_init(bio, 0);
    return 1;
}

static int mail_bio_destroy(BIO *bio) {
    if (bio == NULL) {
        return 0;
    }
    BIO_set_data(bio, NULL);
    BIO_set_init(bio, 0);
    return 1;
}

static int mail_bio_write(BIO *bio, const char *buf, int len) {
    BIO_clear_retry_flags(bio);
    struct mail_conn *c = (struct mail_conn *)BIO_get_data(bio);
    if (c == NULL || c->fd < 0 || buf == NULL) {
        if (c != NULL && c->bio_errno == 0) {
            c->bio_errno = EBADF;
        }
        return -1;
    }
    if (len <= 0) {
        return 0;
    }
    ssize_t n;
    do {
        n = send(c->fd, buf, (size_t)len, (int)MSG_NOSIGNAL);
    } while (n < 0 && errno == EINTR);

    if (n >= 0) {
        return (int)n;
    }
    int err = errno;
    if (err == EAGAIN || err == EWOULDBLOCK) {
        BIO_set_retry_write(bio);
        return -1;
    }
    if (c->bio_errno == 0) {
        c->bio_errno = err;
    }
    return -1;
}

static int mail_bio_read(BIO *bio, char *buf, int len) {
    BIO_clear_retry_flags(bio);
    struct mail_conn *c = (struct mail_conn *)BIO_get_data(bio);
    if (c == NULL || c->fd < 0 || buf == NULL) {
        if (c != NULL && c->bio_errno == 0) {
            c->bio_errno = EBADF;
        }
        return -1;
    }
    if (len <= 0 || c->bio_eof != 0) {
        return 0;
    }
    ssize_t n;
    do {
        n = recv(c->fd, buf, (size_t)len, 0);
    } while (n < 0 && errno == EINTR);

    if (n > 0) {
        return (int)n;
    }
    if (n == 0) {
        c->bio_eof = 1;
        return 0;
    }
    int err = errno;
    if (err == EAGAIN || err == EWOULDBLOCK) {
        BIO_set_retry_read(bio);
        return -1;
    }
    if (c->bio_errno == 0) {
        c->bio_errno = err;
    }
    return -1;
}

static long mail_bio_ctrl(BIO *bio, int cmd, long num, void *ptr) {
    (void)num;
    (void)ptr;
    if (cmd == BIO_CTRL_FLUSH) {
        return 1L;
    }
    if (cmd == BIO_CTRL_EOF) {
        struct mail_conn *c = (struct mail_conn *)BIO_get_data(bio);
        return (c != NULL && c->bio_eof != 0) ? 1L : 0L;
    }
    return 0L;
}

// Retried on later opens if an earlier init failed; read-only once published and never freed.
static int ensure_tls_init(void) {
    if (pthread_mutex_lock(&g_init_lock) != 0) {
        return 0;
    }
    if (g_ssl_ctx != NULL && g_bio_meth != NULL) {
        pthread_mutex_unlock(&g_init_lock);
        return 1;
    }

    ERR_clear_error();

    if (g_bio_meth == NULL) {
        int idx = BIO_get_new_index();
        if (idx < 0) {
            ERR_clear_error();
            pthread_mutex_unlock(&g_init_lock);
            return 0;
        }
        int bio_type = (int)((unsigned int)idx | (unsigned int)BIO_TYPE_SOURCE_SINK);
        BIO_METHOD *meth = BIO_meth_new(bio_type, "blood_crypt_mail");
        if (meth == NULL) {
            ERR_clear_error();
            pthread_mutex_unlock(&g_init_lock);
            return 0;
        }
        if (BIO_meth_set_write(meth, mail_bio_write) != 1 ||
            BIO_meth_set_read(meth, mail_bio_read) != 1 ||
            BIO_meth_set_ctrl(meth, mail_bio_ctrl) != 1 ||
            BIO_meth_set_create(meth, mail_bio_create) != 1 ||
            BIO_meth_set_destroy(meth, mail_bio_destroy) != 1) {
            BIO_meth_free(meth);
            ERR_clear_error();
            pthread_mutex_unlock(&g_init_lock);
            return 0;
        }
        g_bio_meth = meth;
    }

    const SSL_METHOD *tls_meth = TLS_client_method();
    if (tls_meth == NULL) {
        ERR_clear_error();
        pthread_mutex_unlock(&g_init_lock);
        return 0;
    }
    SSL_CTX *ctx = SSL_CTX_new(tls_meth);
    if (ctx == NULL) {
        ERR_clear_error();
        pthread_mutex_unlock(&g_init_lock);
        return 0;
    }
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1L ||
        SSL_CTX_set_default_verify_paths(ctx) != 1) {
        SSL_CTX_free(ctx);
        ERR_clear_error();
        pthread_mutex_unlock(&g_init_lock);
        return 0;
    }
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    uint64_t opts = (uint64_t)(SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION);
    if ((SSL_CTX_set_options(ctx, opts) & opts) != opts) {
        SSL_CTX_free(ctx);
        ERR_clear_error();
        pthread_mutex_unlock(&g_init_lock);
        return 0;
    }

    g_ssl_ctx = ctx;
    ERR_clear_error();
    pthread_mutex_unlock(&g_init_lock);
    return 1;
}

static uint32_t map_ssl_failure(const struct mail_conn *c) {
    if (c->bio_errno != 0) {
        if (is_exhaustion_or_bug_errno(c->bio_errno, 0)) {
            return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        }
        return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
    }
    if (c->bio_eof != 0) {
        return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
    }
    return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
}

static int cancel_gen_changed(uint64_t gen) {
    return atomic_load_explicit(&g_cancel_gen, memory_order_acquire) != gen;
}

static int wait_fd_gen(int fd, short events, uint64_t deadline_ns, uint64_t gen,
                       short *out_revents, uint32_t *out_status) {
    for (;;) {
        if (cancel_gen_changed(gen)) {
            *out_status = (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
            return 0;
        }
        uint64_t now = 0;
        if (!monotonic_now_ns(&now)) {
            *out_status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            return 0;
        }
        if (now >= deadline_ns) {
            *out_status = (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
            return 0;
        }
        uint64_t rem_ms = (deadline_ns - now) / 1000000ULL;
        if (rem_ms == 0) {
            rem_ms = 1;
        }
        int timeout = (rem_ms > 250ULL) ? 250 : (int)rem_ms;

        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = events;
        pfd.revents = 0;

        int rc = poll(&pfd, (nfds_t)1, timeout);
        if (rc > 0) {
            if ((pfd.revents & (short)POLLNVAL) != 0) {
                *out_status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
                return 0;
            }
            if (out_revents != NULL) {
                *out_revents = pfd.revents;
            }
            return 1;
        }
        if (rc == 0) {
            continue;
        }
        if (errno == EINTR) {
            continue;
        }
        if (is_exhaustion_or_bug_errno(errno, 0)) {
            *out_status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        } else {
            *out_status = (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        return 0;
    }
}

static void release_lookup_slot(void) {
    pthread_mutex_lock(&g_lookup_lock);
    if (g_active_lookups > 0) {
        g_active_lookups--;
    }
    pthread_mutex_unlock(&g_lookup_lock);
}

static void lookup_req_free(struct lookup_req *req) {
    if (req->res != NULL) {
        freeaddrinfo(req->res);
        req->res = NULL;
    }
    pthread_cond_destroy(&req->cv);
    pthread_mutex_destroy(&req->mu);
    OPENSSL_cleanse(req, sizeof(*req));
    free(req);
}

static void *lookup_thread_main(void *arg) {
    struct lookup_req *req = (struct lookup_req *)arg;

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = (int)AF_UNSPEC;
    hints.ai_socktype = (int)SOCK_STREAM;
    hints.ai_protocol = (int)IPPROTO_TCP;
    hints.ai_flags = 0;

    struct addrinfo *res = NULL;
    int rc = getaddrinfo(req->host, req->port, &hints, &res);

    pthread_mutex_lock(&req->mu);
    req->res = res;
    req->gai_rc = rc;
    req->done = 1;
    req->refs--;
    int should_free = (req->refs == 0);
    if (!should_free) {
        pthread_cond_signal(&req->cv);
    }
    pthread_mutex_unlock(&req->mu);

    if (should_free) {
        lookup_req_free(req);
    }
    release_lookup_slot();
    return NULL;
}

static uint32_t resolve_host(const char *host_copy, size_t host_len, uint16_t port,
                             uint64_t timeout_ms, uint64_t deadline_ns,
                             struct addrinfo **out_res) {
    *out_res = NULL;
    if (timeout_ms == 0) {
        return (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
    }
    uint64_t now = 0;
    if (!monotonic_now_ns(&now)) {
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (now >= deadline_ns) {
        return (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
    }

    if (pthread_mutex_lock(&g_lookup_lock) != 0) {
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (g_active_lookups >= (uint32_t)MAIL_MAX_LOOKUPS) {
        pthread_mutex_unlock(&g_lookup_lock);
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    g_active_lookups++;
    pthread_mutex_unlock(&g_lookup_lock);

    struct lookup_req *req = (struct lookup_req *)calloc(1, sizeof(*req));
    if (req == NULL) {
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (pthread_mutex_init(&req->mu, NULL) != 0) {
        free(req);
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }

    pthread_condattr_t cattr;
    if (pthread_condattr_init(&cattr) != 0) {
        pthread_mutex_destroy(&req->mu);
        free(req);
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC) != 0 ||
        pthread_cond_init(&req->cv, &cattr) != 0) {
        pthread_condattr_destroy(&cattr);
        pthread_mutex_destroy(&req->mu);
        free(req);
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    pthread_condattr_destroy(&cattr);

    memcpy(req->host, host_copy, host_len + 1u);
    format_port(port, req->port);
    req->res = NULL;
    req->gai_rc = 0;
    req->done = 0;
    req->refs = 2;

    pthread_attr_t tattr;
    if (pthread_attr_init(&tattr) != 0) {
        lookup_req_free(req);
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (pthread_attr_setdetachstate(&tattr, (int)PTHREAD_CREATE_DETACHED) != 0) {
        pthread_attr_destroy(&tattr);
        lookup_req_free(req);
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }

    pthread_t tid;
    int create_rc = pthread_create(&tid, &tattr, lookup_thread_main, req);
    pthread_attr_destroy(&tattr);
    if (create_rc != 0) {
        lookup_req_free(req);
        release_lookup_slot();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }

    struct timespec deadline_ts = ns_to_timespec(deadline_ns);
    uint32_t wait_err = (uint32_t)BLOOD_CRYPT_MAIL_OK;

    pthread_mutex_lock(&req->mu);
    while (!req->done) {
        if (!monotonic_now_ns(&now)) {
            wait_err = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            break;
        }
        if (now >= deadline_ns) {
            wait_err = (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
            break;
        }
        int wrc = pthread_cond_timedwait(&req->cv, &req->mu, &deadline_ts);
        if (wrc == ETIMEDOUT) {
            if (!req->done) {
                wait_err = (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
            }
            break;
        }
        if (wrc != 0 && wrc != EINTR) {
            wait_err = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            break;
        }
    }

    struct addrinfo *res = NULL;
    int gai_rc = 0;
    int have_result = 0;
    if (wait_err == (uint32_t)BLOOD_CRYPT_MAIL_OK && req->done) {
        res = req->res;
        req->res = NULL;
        gai_rc = req->gai_rc;
        have_result = 1;
    }
    req->refs--;
    int should_free = (req->refs == 0);
    pthread_mutex_unlock(&req->mu);

    if (should_free) {
        lookup_req_free(req);
    }

    if (!have_result) {
        return (wait_err != (uint32_t)BLOOD_CRYPT_MAIL_OK)
                   ? wait_err
                   : (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (gai_rc != 0) {
        if (res != NULL) {
            freeaddrinfo(res);
        }
        return map_gai_error(gai_rc);
    }
    if (res == NULL) {
        return (uint32_t)BLOOD_CRYPT_MAIL_NO_ADDRESS;
    }
    *out_res = res;
    return (uint32_t)BLOOD_CRYPT_MAIL_OK;
}

static uint32_t connect_addresses(const struct addrinfo *list, uint64_t deadline_ns, uint64_t gen, int *out_fd) {
    *out_fd = -1;
    size_t total = 0;
    for (const struct addrinfo *ai = list; ai != NULL; ai = ai->ai_next) {
        total++;
    }
    if (total == 0) {
        return (uint32_t)BLOOD_CRYPT_MAIL_NO_ADDRESS;
    }

    int sock_type = (int)((unsigned int)SOCK_STREAM |
                          (unsigned int)SOCK_NONBLOCK |
                          (unsigned int)SOCK_CLOEXEC);

    size_t idx = 0;
    for (const struct addrinfo *ai = list; ai != NULL; ai = ai->ai_next, idx++) {
        uint64_t now = 0;
        if (!monotonic_now_ns(&now)) {
            return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        }
        if (cancel_gen_changed(gen)) {
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        if (now >= deadline_ns) {
            return (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
        }

        size_t untried = total - idx;
        uint64_t rem = deadline_ns - now;
        uint64_t slice = rem / (uint64_t)untried;
        uint64_t attempt_deadline = (slice == 0) ? (now + 1ULL)
                                                 : ((slice >= rem) ? deadline_ns : (now + slice));

        int fd = socket(ai->ai_family, sock_type, ai->ai_protocol);
        if (fd < 0) {
            if (is_exhaustion_or_bug_errno(errno, 1)) {
                return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            }
            continue;
        }

        int one = 1;
        if (setsockopt(fd, (int)IPPROTO_TCP, (int)TCP_NODELAY, &one, (socklen_t)sizeof(one)) != 0) {
            int err = errno;
            int close_rc = close(fd);
            (void)close_rc;
            if (is_exhaustion_or_bug_errno(err, 0)) {
                return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            }
            continue;
        }

        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc == 0) {
            *out_fd = fd;
            return (uint32_t)BLOOD_CRYPT_MAIL_OK;
        }
        int cerr = errno;
        if (cerr != EINPROGRESS && cerr != EINTR) {
            int close_rc = close(fd);
            (void)close_rc;
            if (is_exhaustion_or_bug_errno(cerr, 1)) {
                return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            }
            continue;
        }

        short revents = 0;
        uint32_t wait_st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        if (!wait_fd_gen(fd, (short)POLLOUT, attempt_deadline, gen, &revents, &wait_st)) {
            int close_rc = close(fd);
            (void)close_rc;
            if (cancel_gen_changed(gen)) {
                return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
            }
            if (wait_st == (uint32_t)BLOOD_CRYPT_MAIL_FAILED) {
                return wait_st;
            }
            if (wait_st == (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT && untried == 1u) {
                return (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
            }
            continue;
        }

        int so_err = 0;
        socklen_t err_len = (socklen_t)sizeof(so_err);
        if (getsockopt(fd, (int)SOL_SOCKET, (int)SO_ERROR, &so_err, &err_len) != 0) {
            int gerr = errno;
            int close_rc = close(fd);
            (void)close_rc;
            if (is_exhaustion_or_bug_errno(gerr, 0)) {
                return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            }
            continue;
        }
        if (so_err != 0 || (revents & (short)POLLOUT) == 0) {
            int close_rc = close(fd);
            (void)close_rc;
            if (so_err != 0 && is_exhaustion_or_bug_errno(so_err, 1)) {
                return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            }
            continue;
        }

        *out_fd = fd;
        return (uint32_t)BLOOD_CRYPT_MAIL_OK;
    }

    uint64_t end_now = 0;
    if (monotonic_now_ns(&end_now) && end_now >= deadline_ns) {
        return (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
    }
    return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
}

// What a server on this computer must show, and did: SHA-256 of its certificate.
struct mail_pin {
    int pinned;
    uint8_t want[BLOOD_CRYPT_MAIL_PIN];
    int showed;
    uint8_t seen[BLOOD_CRYPT_MAIL_PIN];
};

static int matches_pin(SSL *ssl, struct mail_pin *pin) {
    X509 *leaf = SSL_get0_peer_certificate(ssl);
    unsigned int len = 0;
    if (leaf == NULL || X509_digest(leaf, EVP_sha256(), pin->seen, &len) != 1 ||
        len != (unsigned int)BLOOD_CRYPT_MAIL_PIN) {
        return 0;
    }
    pin->showed = 1;
    return pin->pinned && CRYPTO_memcmp(pin->seen, pin->want, sizeof(pin->want)) == 0;
}

// `pin` is NULL except for a server on this computer, whose host is a loopback address.
static uint32_t handshake_tls(struct mail_conn *c, char *host_copy, size_t host_len,
                              struct mail_pin *pin, uint64_t deadline_ns) {
    uint64_t start_now = 0;
    if (!monotonic_now_ns(&start_now)) {
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    if (start_now >= deadline_ns) {
        return (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT;
    }

    ERR_clear_error();
    SSL *ssl = SSL_new(g_ssl_ctx);
    if (ssl == NULL) {
        ERR_clear_error();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }

    if (pin != NULL) {
        // No authority vouches for it: matches_pin decides below, before the connection is used.
        SSL_set_verify(ssl, SSL_VERIFY_NONE, NULL);
    } else {
        X509_VERIFY_PARAM *vpm = SSL_get0_param(ssl);
        if (vpm == NULL) {
            SSL_free(ssl);
            ERR_clear_error();
            return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        }
        X509_VERIFY_PARAM_set_hostflags(vpm, (unsigned int)X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
        if (X509_VERIFY_PARAM_set1_host(vpm, host_copy, host_len) != 1 ||
            SSL_set_tlsext_host_name(ssl, host_copy) != 1L) {
            SSL_free(ssl);
            ERR_clear_error();
            return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        }
    }

    BIO *bio = BIO_new(g_bio_meth);
    if (bio == NULL) {
        SSL_free(ssl);
        ERR_clear_error();
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    BIO_set_data(bio, c);
    BIO_set_init(bio, 1);
    SSL_set_bio(ssl, bio, bio);
    c->ssl = ssl;

    for (;;) {
        if (cancel_gen_changed(c->cancel_gen)) {
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        ERR_clear_error();
        int rc = SSL_connect(c->ssl);
        int ssl_err = SSL_get_error(c->ssl, rc);
        ERR_clear_error();

        if (rc == 1) {
            break;
        }
        if (cancel_gen_changed(c->cancel_gen)) {
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
            short ev = (ssl_err == SSL_ERROR_WANT_READ) ? (short)POLLIN : (short)POLLOUT;
            uint32_t wait_st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            if (!wait_fd_gen(c->fd, ev, deadline_ns, c->cancel_gen, NULL, &wait_st)) {
                return wait_st;
            }
            continue;
        }
        return map_ssl_failure(c);
    }

    if (SSL_version(c->ssl) < TLS1_2_VERSION ||
        SSL_get0_peer_certificate(c->ssl) == NULL ||
        (pin != NULL ? !matches_pin(c->ssl, pin)
                     : SSL_get_verify_result(c->ssl) != (long)X509_V_OK)) {
        ERR_clear_error();
        return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
    }

    return (uint32_t)BLOOD_CRYPT_MAIL_OK;
}

static void close_and_free_conn(struct mail_conn *c) {
    if (c == NULL) {
        return;
    }
    if (c->ssl != NULL) {
        if (c->handshake_done && !c->killed) {
            ERR_clear_error();
            int rc = SSL_shutdown(c->ssl);
            int ssl_err = SSL_get_error(c->ssl, rc);
            (void)ssl_err;
            ERR_clear_error();
        }
        SSL_free(c->ssl);
        c->ssl = NULL;
        ERR_clear_error();
    }
    if (c->fd >= 0) {
        int close_rc = close(c->fd);
        (void)close_rc;
        c->fd = -1;
    }
    OPENSSL_cleanse(c, sizeof(*c));
    free(c);
}

static int reserve_slot(size_t *out_slot) {
    if (pthread_mutex_lock(&g_table_lock) != 0) {
        return 0;
    }
    if (g_next_conn_id == 0) {
        pthread_mutex_unlock(&g_table_lock);
        return 0;
    }
    for (size_t i = 0; i < (size_t)MAIL_MAX_CONNS; i++) {
        if (g_table[i].state == SLOT_FREE) {
            g_table[i].state = SLOT_OPENING;
            g_table[i].id = 0;
            g_table[i].conn = NULL;
            pthread_mutex_unlock(&g_table_lock);
            *out_slot = i;
            return 1;
        }
    }
    pthread_mutex_unlock(&g_table_lock);
    return 0;
}

static void release_reserved_slot(size_t slot) {
    pthread_mutex_lock(&g_table_lock);
    g_table[slot].state = SLOT_FREE;
    g_table[slot].id = 0;
    g_table[slot].conn = NULL;
    pthread_mutex_unlock(&g_table_lock);
}

static uint64_t publish_slot(size_t slot, struct mail_conn *c) {
    if (pthread_mutex_lock(&g_table_lock) != 0) {
        return 0;
    }
    if (g_next_conn_id == 0 || cancel_gen_changed(c->cancel_gen)) {
        pthread_mutex_unlock(&g_table_lock);
        return 0;
    }
    uint64_t id = g_next_conn_id;
    g_next_conn_id = (g_next_conn_id == UINT64_MAX) ? 0ULL : (g_next_conn_id + 1ULL);
    c->id = id;
    g_table[slot].state = SLOT_LIVE;
    g_table[slot].id = id;
    g_table[slot].conn = c;
    pthread_mutex_unlock(&g_table_lock);
    return id;
}

static struct mail_conn *acquire_conn(uint64_t id, uint32_t *out_status) {
    if (pthread_mutex_lock(&g_table_lock) != 0) {
        *out_status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return NULL;
    }
    for (size_t i = 0; i < (size_t)MAIL_MAX_CONNS; i++) {
        if (g_table[i].state == SLOT_LIVE && g_table[i].id == id) {
            struct mail_conn *c = g_table[i].conn;
            if (c->busy) {
                pthread_mutex_unlock(&g_table_lock);
                *out_status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
                return NULL;
            }
            c->busy = 1;
            pthread_mutex_unlock(&g_table_lock);
            return c;
        }
    }
    pthread_mutex_unlock(&g_table_lock);
    *out_status = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
    return NULL;
}

static void finish_conn(struct mail_conn *c) {
    pthread_mutex_lock(&g_table_lock);
    int do_close = c->closing;
    c->busy = 0;
    pthread_mutex_unlock(&g_table_lock);

    if (do_close) {
        close_and_free_conn(c);
    }
}

// One unsafe address rules out the whole host, even if a public address came first.
static int valid_picture_addresses(const struct addrinfo *list) {
    uint16_t port = htons((uint16_t)BLOOD_CRYPT_MAIL_PICTURE_PORT);
    for (const struct addrinfo *ai = list; ai != NULL; ai = ai->ai_next) {
        if (ai->ai_addr == NULL) {
            return 0;
        }
        if (ai->ai_family == (int)AF_INET) {
            struct sockaddr_in addr;
            if (ai->ai_addrlen < (socklen_t)sizeof(addr)) {
                return 0;
            }
            memcpy(&addr, ai->ai_addr, sizeof(addr));
            if (addr.sin_family != (sa_family_t)AF_INET || addr.sin_port != port ||
                !mail_wire_public((const uint8_t *)&addr.sin_addr, 4u)) {
                return 0;
            }
        } else if (ai->ai_family == (int)AF_INET6) {
            struct sockaddr_in6 addr;
            if (ai->ai_addrlen < (socklen_t)sizeof(addr)) {
                return 0;
            }
            memcpy(&addr, ai->ai_addr, sizeof(addr));
            if (addr.sin6_family != (sa_family_t)AF_INET6 || addr.sin6_port != port ||
                !mail_wire_public((const uint8_t *)&addr.sin6_addr, 16u)) {
                return 0;
            }
        } else {
            return 0;
        }
    }
    return list != NULL;
}

static int smtp_line_is_starttls(const uint8_t *line, size_t n) {
    if (n < 12) return 0;
    const char *kw = "STARTTLS";
    for (size_t i = 0; i < 8; i++) {
        uint8_t c = line[4 + i];
        if (c >= 'a' && c <= 'z') c = (uint8_t)(c - 32);
        if (c != (uint8_t)kw[i]) return 0;
    }
    return n == 12 || line[12] == ' ' || line[12] == '\t';
}

static uint32_t smtp_plain_write_all(int fd, const uint8_t *buf, size_t len, uint64_t deadline_ns, uint64_t gen) {
    size_t sent = 0;
    while (sent < len) {
        if (cancel_gen_changed(gen)) return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        ssize_t n = send(fd, buf + sent, len - sent, MSG_NOSIGNAL);
        if (n > 0) { sent += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            uint32_t st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            if (!wait_fd_gen(fd, (short)POLLOUT, deadline_ns, gen, NULL, &st)) return st;
            continue;
        }
        return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
    }
    return (uint32_t)BLOOD_CRYPT_MAIL_OK;
}

static uint32_t smtp_starttls_prelude(int fd, uint64_t deadline_ns, uint64_t gen) {
    uint8_t buf[4099];
    size_t len = 0;
    int stage = 0; // 0 = greeting, 1 = ehlo, 2 = starttls
    int has_starttls = 0;
    uint16_t reply_code = 0;
    size_t reply_lines = 0;
    for (;;) {
        if (cancel_gen_changed(gen)) return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        if (len >= sizeof(buf)) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
        ssize_t n = recv(fd, buf + len, sizeof(buf) - len, 0);
        if (n == 0) return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                uint32_t st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
                if (!wait_fd_gen(fd, (short)POLLIN, deadline_ns, gen, NULL, &st)) return st;
                continue;
            }
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        len += (size_t)n;
        size_t pos = 0;
        for (size_t i = 0; i + 1 < len; i++) {
            if (buf[i] != '\r' || buf[i + 1] != '\n') continue;
            size_t line_len = i - pos;
            const uint8_t *line = buf + pos;
            pos = i + 2;
            i++;
            if (line_len < 3 || !mail_wire_line_ok(line, line_len) ||
                line[0] < '2' || line[0] > '5' || line[1] < '0' || line[1] > '9' ||
                line[2] < '0' || line[2] > '9') return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            if (line_len > 3 && line[3] != ' ' && line[3] != '-') return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            uint16_t code = (uint16_t)((line[0] - '0') * 100 + (line[1] - '0') * 10 + (line[2] - '0'));
            if (reply_lines == 0) reply_code = code;
            else if (reply_code != code) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            if (++reply_lines > 128) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            if (stage == 1 && code == 250 && reply_lines > 1 && smtp_line_is_starttls(line, line_len)) {
                has_starttls = 1;
            }
            if (line_len > 3 && line[3] == '-') continue;
            reply_lines = 0;
            if (pos != len) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            if (stage == 0) {
                if (code != 220) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
                static const uint8_t ehlo[] = "EHLO [127.0.0.1]\r\n";
                uint32_t wst = smtp_plain_write_all(fd, ehlo, sizeof(ehlo) - 1, deadline_ns, gen);
                if (wst != (uint32_t)BLOOD_CRYPT_MAIL_OK) return wst;
                stage = 1;
            } else if (stage == 1) {
                if (code != 250 || !has_starttls) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
                static const uint8_t cmd[] = "STARTTLS\r\n";
                uint32_t wst = smtp_plain_write_all(fd, cmd, sizeof(cmd) - 1, deadline_ns, gen);
                if (wst != (uint32_t)BLOOD_CRYPT_MAIL_OK) return wst;
                stage = 2;
            } else {
                if (code != 220) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
                return (uint32_t)BLOOD_CRYPT_MAIL_OK;
            }
        }
        if (pos > 0) {
            len -= pos;
            if (len > 0) memmove(buf, buf + pos, len);
        }
        if (!mail_wire_partial_ok(buf, len)) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
    }
}

static uint32_t imap_starttls_prelude(int fd, uint64_t deadline_ns, uint64_t gen) {
    uint8_t buf[4099];
    size_t len = 0;
    MailWireImapStart state = {0, 0, 0};
    for (;;) {
        if (cancel_gen_changed(gen)) return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        if (len >= sizeof(buf)) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
        ssize_t n = recv(fd, buf + len, sizeof(buf) - len, 0);
        if (n == 0) return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                uint32_t st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
                if (!wait_fd_gen(fd, (short)POLLIN, deadline_ns, gen, NULL, &st)) return st;
                continue;
            }
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        len += (size_t)n;
        size_t pos = 0;
        for (size_t i = 0; i + 1 < len; i++) {
            if (buf[i] != '\r' || buf[i + 1] != '\n') continue;
            size_t line_len = i - pos;
            if (line_len > 4096) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            int next = mail_wire_imap_line(&state, buf + pos, line_len);
            pos = i + 2;
            i++;
            if (next == MAIL_WIRE_IMAP_MORE) continue;
            // Nothing may follow a line that is answered, least of all the last (CVE-2011-0411).
            if (next == MAIL_WIRE_IMAP_REFUSED || pos != len) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
            if (next == MAIL_WIRE_IMAP_READY) return (uint32_t)BLOOD_CRYPT_MAIL_OK;
            const char *cmd = next == MAIL_WIRE_IMAP_ASK ? BLOOD_CRYPT_MAIL_IMAP_CAPABILITY
                                                         : BLOOD_CRYPT_MAIL_IMAP_STARTTLS;
            uint32_t wst = smtp_plain_write_all(fd, (const uint8_t *)cmd, strlen(cmd), deadline_ns, gen);
            if (wst != (uint32_t)BLOOD_CRYPT_MAIL_OK) return wst;
        }
        if (pos > 0) {
            len -= pos;
            if (len > 0) memmove(buf, buf + pos, len);
        }
        if (!mail_wire_partial_ok(buf, len)) return (uint32_t)BLOOD_CRYPT_MAIL_TLS;
    }
}

static uint32_t starttls_prelude(int fd, uint64_t start, uint64_t deadline_ns, uint64_t gen) {
    if (start == (uint64_t)BLOOD_CRYPT_MAIL_START_IMAP) return imap_starttls_prelude(fd, deadline_ns, gen);
    if (start == (uint64_t)BLOOD_CRYPT_MAIL_START_SMTP) return smtp_starttls_prelude(fd, deadline_ns, gen);
    return (uint32_t)BLOOD_CRYPT_MAIL_OK;
}

static uint64_t open_mail(const uint8_t *host, uint64_t host_len, uint64_t port,
                          uint64_t timeout_ms, int picture, uint64_t start, struct mail_pin *pin,
                          uint32_t *status) {
    if (status == NULL) {
        return 0;
    }
    uint64_t open_gen = atomic_load_explicit(&g_cancel_gen, memory_order_acquire);

    char host_copy[MAIL_HOST_MAX + 1];
    memset(host_copy, 0, sizeof(host_copy));
    int named = 0;
    if (pin == NULL) {
        named = validate_and_lower_host(host, host_len, host_copy);
    } else if (mail_wire_loopback(host, host_len)) {
        memcpy(host_copy, host, (size_t)host_len);
        named = 1;
    }
    if (port == 0 || port > 65535ULL || !named) {
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
        return 0;
    }

    uint64_t start_ns = 0;
    if (!monotonic_now_ns(&start_ns)) {
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }
    uint64_t deadline_ns = compute_deadline_ns(start_ns, timeout_ms);
    size_t hlen = (size_t)host_len;
    uint16_t port16 = (uint16_t)port;

    if (!ensure_tls_init()) {
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }

    size_t slot = 0;
    if (!reserve_slot(&slot)) {
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }

    struct addrinfo *addrs = NULL;
    uint32_t st = resolve_host(host_copy, hlen, port16, timeout_ms, deadline_ns, &addrs);
    if (st != (uint32_t)BLOOD_CRYPT_MAIL_OK) {
        release_reserved_slot(slot);
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = cancel_gen_changed(open_gen) ? (uint32_t)BLOOD_CRYPT_MAIL_CLOSED : st;
        return 0;
    }

    int fd = -1;
    if (picture && !valid_picture_addresses(addrs)) {
        st = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
    } else {
        st = connect_addresses(addrs, deadline_ns, open_gen, &fd);
    }
    freeaddrinfo(addrs);
    addrs = NULL;
    if (st != (uint32_t)BLOOD_CRYPT_MAIL_OK) {
        release_reserved_slot(slot);
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = (st != (uint32_t)BLOOD_CRYPT_MAIL_INVALID && cancel_gen_changed(open_gen))
            ? (uint32_t)BLOOD_CRYPT_MAIL_CLOSED : st;
        return 0;
    }

    struct mail_conn *c = (struct mail_conn *)calloc(1, sizeof(*c));
    if (c == NULL) {
        int close_rc = close(fd);
        (void)close_rc;
        release_reserved_slot(slot);
        OPENSSL_cleanse(host_copy, sizeof(host_copy));
        *status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }
    c->fd = fd;
    c->cancel_gen = open_gen;

    st = starttls_prelude(c->fd, start, deadline_ns, open_gen);
    if (st == (uint32_t)BLOOD_CRYPT_MAIL_OK) {
        st = handshake_tls(c, host_copy, hlen, pin, deadline_ns);
    }
    OPENSSL_cleanse(host_copy, sizeof(host_copy));
    if (st != (uint32_t)BLOOD_CRYPT_MAIL_OK) {
        if (cancel_gen_changed(open_gen)) {
            c->killed = 1;
            st = (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        close_and_free_conn(c);
        release_reserved_slot(slot);
        *status = st;
        return 0;
    }

    if (cancel_gen_changed(open_gen)) {
        c->killed = 1;
        close_and_free_conn(c);
        release_reserved_slot(slot);
        *status = (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        return 0;
    }
    c->handshake_done = 1;
    uint64_t id = publish_slot(slot, c);
    if (id == 0) {
        release_reserved_slot(slot);
        c->killed = 1;
        close_and_free_conn(c);
        *status = cancel_gen_changed(open_gen)
            ? (uint32_t)BLOOD_CRYPT_MAIL_CLOSED : (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }

    *status = (uint32_t)BLOOD_CRYPT_MAIL_OK;
    return id;
}

uint64_t blood_crypt_mail_open(const uint8_t *host, uint64_t host_len, uint64_t port,
                               uint64_t timeout_ms, uint32_t *status) {
    return open_mail(host, host_len, port, timeout_ms, 0, (uint64_t)BLOOD_CRYPT_MAIL_START_TLS, NULL, status);
}

uint64_t blood_crypt_mail_open_picture(const uint8_t *host, uint64_t host_len,
                                       uint64_t timeout_ms, uint32_t *status) {
    return open_mail(host, host_len, (uint64_t)BLOOD_CRYPT_MAIL_PICTURE_PORT,
                     timeout_ms, 1, (uint64_t)BLOOD_CRYPT_MAIL_START_TLS, NULL, status);
}

uint64_t blood_crypt_mail_open_smtp_starttls(const uint8_t *host, uint64_t host_len, uint64_t port,
                                             uint64_t timeout_ms, uint32_t *status) {
    return open_mail(host, host_len, port, timeout_ms, 0, (uint64_t)BLOOD_CRYPT_MAIL_START_SMTP, NULL, status);
}

uint64_t blood_crypt_mail_open_loopback(const uint8_t *host, uint64_t host_len, uint64_t port,
                                        uint64_t start, const uint8_t *pin, uint64_t pin_len,
                                        uint8_t *seen, uint64_t seen_cap, uint64_t timeout_ms,
                                        uint32_t *status) {
    if (status == NULL) {
        return 0;
    }
    if (start > (uint64_t)BLOOD_CRYPT_MAIL_START_SMTP || seen == NULL ||
        seen_cap < (uint64_t)BLOOD_CRYPT_MAIL_PIN ||
        (pin_len != 0 && (pin == NULL || pin_len != (uint64_t)BLOOD_CRYPT_MAIL_PIN))) {
        *status = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
        return 0;
    }
    struct mail_pin local;
    memset(&local, 0, sizeof(local));
    local.pinned = pin_len != 0;
    if (local.pinned) {
        memcpy(local.want, pin, sizeof(local.want));
    }
    uint64_t id = open_mail(host, host_len, port, timeout_ms, 0, start, &local, status);
    if (local.showed && (*status == (uint32_t)BLOOD_CRYPT_MAIL_OK ||
                         *status == (uint32_t)BLOOD_CRYPT_MAIL_TLS)) {
        memcpy(seen, local.seen, sizeof(local.seen));
    }
    return id;
}

uint32_t blood_crypt_mail_write(uint64_t conn, const uint8_t *bytes, uint64_t len,
                                uint64_t timeout_ms) {
    if (conn == 0 || (bytes == NULL && len > 0)) {
        return (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
    }

    uint32_t acq_st = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
    struct mail_conn *c = acquire_conn(conn, &acq_st);
    if (c == NULL) {
        return acq_st;
    }

    if (len == 0) {
        finish_conn(c);
        return (uint32_t)BLOOD_CRYPT_MAIL_OK;
    }
    if (c->killed || c->eof || cancel_gen_changed(c->cancel_gen)) {
        if (cancel_gen_changed(c->cancel_gen)) c->killed = 1;
        finish_conn(c);
        return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
    }

#if UINT64_MAX > SIZE_MAX
    if (len > (uint64_t)SIZE_MAX) {
        c->killed = 1;
        finish_conn(c);
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
#endif
    size_t total = (size_t)len;

    uint64_t now = 0;
    if (!monotonic_now_ns(&now)) {
        c->killed = 1;
        finish_conn(c);
        return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
    }
    uint64_t deadline_ns = compute_deadline_ns(now, timeout_ms);

    for (;;) {
        if (cancel_gen_changed(c->cancel_gen)) {
            c->killed = 1;
            finish_conn(c);
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }
        size_t written = 0;
        ERR_clear_error();
        int rc = SSL_write_ex(c->ssl, bytes, total, &written);
        int ssl_err = SSL_get_error(c->ssl, rc);
        ERR_clear_error();

        if (rc == 1) {
            if (written != total) {
                c->killed = 1;
                finish_conn(c);
                return (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            }
            finish_conn(c);
            return (uint32_t)BLOOD_CRYPT_MAIL_OK;
        }

        if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
            short ev = (ssl_err == SSL_ERROR_WANT_READ) ? (short)POLLIN : (short)POLLOUT;
            uint32_t wait_st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            if (!wait_fd_gen(c->fd, ev, deadline_ns, c->cancel_gen, NULL, &wait_st)) {
                c->killed = 1;
                finish_conn(c);
                return wait_st;
            }
            continue;
        }

        if (ssl_err == SSL_ERROR_ZERO_RETURN) {
            c->eof = 1;
            c->killed = 1;
            finish_conn(c);
            return (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        }

        uint32_t fail_st = map_ssl_failure(c);
        c->killed = 1;
        finish_conn(c);
        return fail_st;
    }
}

uint64_t blood_crypt_mail_read(uint64_t conn, uint8_t *out, uint64_t cap, uint64_t want,
                               uint64_t timeout_ms, uint32_t *status) {
    if (status == NULL) {
        return 0;
    }
    if (conn == 0 || out == NULL || cap == 0 || want == 0) {
        *status = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
        return 0;
    }

    uint64_t limit64 = (cap < want) ? cap : want;
    size_t limit = clamp_u64_to_size(limit64);

    uint32_t acq_st = (uint32_t)BLOOD_CRYPT_MAIL_INVALID;
    struct mail_conn *c = acquire_conn(conn, &acq_st);
    if (c == NULL) {
        *status = acq_st;
        return 0;
    }

    if (c->killed || cancel_gen_changed(c->cancel_gen)) {
        c->killed = 1;
        finish_conn(c);
        *status = (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
        return 0;
    }
    if (SSL_pending(c->ssl) == 0 && c->eof) {
        finish_conn(c);
        *status = (uint32_t)BLOOD_CRYPT_MAIL_OK;
        return 0;
    }

    uint64_t now = 0;
    if (!monotonic_now_ns(&now)) {
        c->killed = 1;
        finish_conn(c);
        *status = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }
    uint64_t deadline_ns = compute_deadline_ns(now, timeout_ms);

    for (;;) {
        if (cancel_gen_changed(c->cancel_gen)) {
            c->killed = 1;
            finish_conn(c);
            *status = (uint32_t)BLOOD_CRYPT_MAIL_CLOSED;
            return 0;
        }
        size_t got = 0;
        ERR_clear_error();
        int rc = SSL_read_ex(c->ssl, out, limit, &got);
        int ssl_err = SSL_get_error(c->ssl, rc);
        ERR_clear_error();

        if (rc == 1) {
            if (got == 0) {
                continue;
            }
            finish_conn(c);
            *status = (uint32_t)BLOOD_CRYPT_MAIL_OK;
            return (uint64_t)got;
        }

        if (ssl_err == SSL_ERROR_ZERO_RETURN) {
            c->eof = 1;
            finish_conn(c);
            *status = (uint32_t)BLOOD_CRYPT_MAIL_OK;
            return 0;
        }

        if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
            short ev = (ssl_err == SSL_ERROR_WANT_READ) ? (short)POLLIN : (short)POLLOUT;
            uint32_t wait_st = (uint32_t)BLOOD_CRYPT_MAIL_FAILED;
            if (!wait_fd_gen(c->fd, ev, deadline_ns, c->cancel_gen, NULL, &wait_st)) {
                if (wait_st != (uint32_t)BLOOD_CRYPT_MAIL_TIMEOUT) {
                    c->killed = 1;
                }
                finish_conn(c);
                *status = wait_st;
                return 0;
            }
            continue;
        }

        uint32_t fail_st = map_ssl_failure(c);
        c->killed = 1;
        finish_conn(c);
        *status = fail_st;
        return 0;
    }
}

void blood_crypt_mail_close(uint64_t conn) {
    if (conn == 0) {
        return;
    }
    if (pthread_mutex_lock(&g_table_lock) != 0) {
        return;
    }
    struct mail_conn *to_close = NULL;
    for (size_t i = 0; i < (size_t)MAIL_MAX_CONNS; i++) {
        if (g_table[i].state == SLOT_LIVE && g_table[i].id == conn) {
            struct mail_conn *c = g_table[i].conn;
            g_table[i].state = SLOT_FREE;
            g_table[i].id = 0;
            g_table[i].conn = NULL;
            if (c->busy) {
                c->closing = 1;
            } else {
                to_close = c;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_table_lock);

    if (to_close != NULL) {
        close_and_free_conn(to_close);
    }
}

void blood_crypt_mail_cancel_all(void) {
    atomic_fetch_add_explicit(&g_cancel_gen, 1, memory_order_acq_rel);
}
