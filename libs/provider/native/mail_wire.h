// The C side of `extern service NativeMail` (libs/provider/wire.blood): verified implicit-TLS
// byte streams by connection number. Keep the numbers and prototypes in step with wire.blood.
#ifndef BLOOD_CRYPT_MAIL_WIRE_H
#define BLOOD_CRYPT_MAIL_WIRE_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

// Status classes, the same numbers as WIRE_OK .. WIRE_FAILED in wire.blood. Nothing but one of
// these ever leaves the transport: no host name, address, certificate detail or error text.
enum {
    BLOOD_CRYPT_MAIL_OK = 0,
    // Nothing happened within the time allowed.
    BLOOD_CRYPT_MAIL_TIMEOUT = 1,
    // The peer closed or reset the connection, or could not be reached.
    BLOOD_CRYPT_MAIL_CLOSED = 2,
    // The host name did not resolve.
    BLOOD_CRYPT_MAIL_NO_ADDRESS = 3,
    // The TLS handshake failed or the certificate could not be verified for the host.
    BLOOD_CRYPT_MAIL_TLS = 4,
    // Refused before anything was dialed: not a DNS host name, port 0, an unknown connection.
    BLOOD_CRYPT_MAIL_INVALID = 5,
    // The transport itself failed (no memory, too many connections).
    BLOOD_CRYPT_MAIL_FAILED = 6,
};

// Connect to host:port and complete a verified TLS 1.2+ handshake within timeout_ms. Returns the
// connection's number (never 0), or 0 with *status saying why not.
uint64_t blood_crypt_mail_open(const uint8_t *host, uint64_t host_len, uint64_t port,
                               uint64_t timeout_ms, uint32_t *status);

// The only port a picture is fetched from.
enum { BLOOD_CRYPT_MAIL_PICTURE_PORT = 443 };

// Whether the first `bits` bits of `address` are those of `lead`.
static inline int mail_wire_within(const uint8_t *address, const uint8_t *lead, unsigned bits) {
    unsigned whole = bits / 8, rest = bits % 8;
    for (unsigned i = 0; i < whole; i++) {
        if (address[i] != lead[i]) return 0;
    }
    return !rest || ((address[whole] ^ lead[whole]) >> (8 - rest)) == 0;
}

typedef struct {
    uint32_t net;
    uint32_t mask;
} MailWireV4Cidr;

// Big-endian IPv4 CIDR entry for prefix lengths 0..32. Shifting in 64 bits avoids
// undefined behavior when bits == 0 before truncating to the 32-bit mask.
#define MAIL_WIRE_V4_CIDR(a, b, c, d, bits)                                        \
    {                                                                              \
        ((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) |                            \
            ((uint32_t)(c) << 8) | (uint32_t)(d),                                  \
        (uint32_t)(UINT64_C(0xffffffff) << (32u - (unsigned)(bits))),              \
    }

// Non-public and special-purpose IPv4 blocks (RFC 6890 / IANA registry).
static const MailWireV4Cidr mail_wire_v4_reserved[] = {
    MAIL_WIRE_V4_CIDR(0, 0, 0, 0, 8),       // this network, unspecified
    MAIL_WIRE_V4_CIDR(10, 0, 0, 0, 8),      // private
    MAIL_WIRE_V4_CIDR(100, 64, 0, 0, 10),   // shared (carrier NAT)
    MAIL_WIRE_V4_CIDR(127, 0, 0, 0, 8),     // loopback
    MAIL_WIRE_V4_CIDR(169, 254, 0, 0, 16),  // link-local
    MAIL_WIRE_V4_CIDR(172, 16, 0, 0, 12),   // private
    MAIL_WIRE_V4_CIDR(192, 0, 0, 0, 24),    // IETF protocol assignments
    MAIL_WIRE_V4_CIDR(192, 0, 2, 0, 24),    // TEST-NET-1
    MAIL_WIRE_V4_CIDR(192, 31, 196, 0, 24), // AS112
    MAIL_WIRE_V4_CIDR(192, 52, 193, 0, 24), // AMT
    MAIL_WIRE_V4_CIDR(192, 88, 99, 0, 24),  // 6to4 relays
    MAIL_WIRE_V4_CIDR(192, 168, 0, 0, 16),  // private
    MAIL_WIRE_V4_CIDR(192, 175, 48, 0, 24), // AS112
    MAIL_WIRE_V4_CIDR(198, 18, 0, 0, 15),   // benchmarking
    MAIL_WIRE_V4_CIDR(198, 51, 100, 0, 24), // TEST-NET-2
    MAIL_WIRE_V4_CIDR(203, 0, 113, 0, 24),  // TEST-NET-3
    MAIL_WIRE_V4_CIDR(224, 0, 0, 0, 3),     // multicast, reserved, broadcast
};

// Whether `address`, in network byte order (4 bytes of IPv4 or 16 of IPv6), is on the public
// internet: the only kind a message may make the app reach. The person's own machine and
// network are refused however they are written, and so is every special-purpose block:
// nothing but ordinary global unicast space is left. One rule for every platform.
static inline int mail_wire_public(const uint8_t *address, unsigned length) {
    // Inside 2000::/3. Everything outside it is refused whole: unspecified, loopback, IPv4
    // mapped or compatible, NAT64, discard, unique-local, link-local, site-local, multicast.
    static const struct { uint8_t lead[6]; uint8_t bits; } v6[] = {
        {{0x20, 0x01, 0x00, 0x00, 0x00, 0x00}, 23},  // 2001::/23 protocol assignments, Teredo
        {{0x20, 0x01, 0x0d, 0xb8, 0x00, 0x00}, 32},  // 2001:db8::/32 documentation
        {{0x20, 0x02, 0x00, 0x00, 0x00, 0x00}, 16},  // 2002::/16 6to4
        {{0x26, 0x20, 0x00, 0x4f, 0x80, 0x00}, 48},  // 2620:4f:8000::/48 AS112
        {{0x3f, 0xff, 0x00, 0x00, 0x00, 0x00}, 20},  // 3fff::/20 documentation
    };
    if (length == 4) {
        uint32_t ip = ((uint32_t)address[0] << 24) | ((uint32_t)address[1] << 16) |
                      ((uint32_t)address[2] << 8) | (uint32_t)address[3];
        for (size_t i = 0; i < sizeof(mail_wire_v4_reserved) / sizeof(mail_wire_v4_reserved[0]); i++) {
            if ((ip & mail_wire_v4_reserved[i].mask) == mail_wire_v4_reserved[i].net) return 0;
        }
        return 1;
    }
    if (length == 16 && (address[0] & 0xe0) == 0x20) {
        for (unsigned i = 0; i < sizeof(v6) / sizeof(v6[0]); i++) {
            if (mail_wire_within(address, v6[i].lead, v6[i].bits)) return 0;
        }
        return 1;
    }
    return 0;
}

// As blood_crypt_mail_open, for a picture a message names: always port 443, and only a host
// whose every address is public. The name is resolved once. If any address it resolved to
// fails mail_wire_public, nothing is dialed and *status is INVALID. Otherwise those addresses,
// and no others, are dialed, the name is the TLS server name and the name the certificate must
// carry, and no proxy stands in. The connection's number is read, written and closed like any
// other.
uint64_t blood_crypt_mail_open_picture(const uint8_t *host, uint64_t host_len,
                                       uint64_t timeout_ms, uint32_t *status);

// Connect to host:port over TCP, perform the strict RFC 3207 SMTP STARTTLS prelude (220 greeting,
// EHLO, 250 advertising STARTTLS, STARTTLS, 220 with no trailing pipelined bytes), and complete a
// verified TLS 1.2+ handshake within timeout_ms. The caller must issue EHLO again over TLS.
uint64_t blood_crypt_mail_open_smtp_starttls(const uint8_t *host, uint64_t host_len, uint64_t port,
                                             uint64_t timeout_ms, uint32_t *status);

// How a connection to a mail server on this computer comes to TLS: from the first byte, or by
// the server's own STARTTLS. The same numbers as WireStart in wire.blood.
enum {
    BLOOD_CRYPT_MAIL_START_TLS = 0,
    BLOOD_CRYPT_MAIL_START_IMAP = 1,
    BLOOD_CRYPT_MAIL_START_SMTP = 2,
};

// The size of a certificate's SHA-256, which is what it is pinned by.
enum { BLOOD_CRYPT_MAIL_PIN = 32 };

// The only addresses a pinned certificate is accepted from, exactly as wire_loopback writes them.
static inline int mail_wire_loopback(const uint8_t *host, uint64_t len) {
    return host && ((len == 9 && memcmp(host, "127.0.0.1", 9) == 0) || (len == 3 && memcmp(host, "::1", 3) == 0));
}

// Constant-time comparison of two SHA-256 certificate pins.
static inline int mail_wire_pin_eq(const uint8_t a[BLOOD_CRYPT_MAIL_PIN],
                                   const uint8_t b[BLOOD_CRYPT_MAIL_PIN]) {
    uint8_t diff = 0;
    for (size_t i = 0; i < BLOOD_CRYPT_MAIL_PIN; i++) diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

// The plaintext part of an IMAP STARTTLS upgrade (RFC 9051, 6.2.1), one line at a time without
// its CRLF, in a state that starts as zeroes: greeting, CAPABILITY, STARTTLS. The server must
// greet with OK (never PREAUTH), offer STARTTLS and agree to it; nothing else goes on.
#define BLOOD_CRYPT_MAIL_IMAP_CAPABILITY "S1 CAPABILITY\r\n"
#define BLOOD_CRYPT_MAIL_IMAP_STARTTLS "S2 STARTTLS\r\n"

typedef struct {
    int stage, offered;
    unsigned lines;
} MailWireImapStart;

enum {
    MAIL_WIRE_IMAP_REFUSED = -1,
    MAIL_WIRE_IMAP_MORE = 0,
    MAIL_WIRE_IMAP_ASK = 1,     // send CAPABILITY
    MAIL_WIRE_IMAP_UPGRADE = 2, // send STARTTLS
    MAIL_WIRE_IMAP_READY = 3,   // begin the TLS handshake
};

// Whether the word at `at` is `word` (upper case) in any case, ended by a space or the line.
static inline int mail_wire_word(const uint8_t *line, size_t n, size_t at, const char *word) {
    for (; *word; word++, at++) {
        if (at >= n) return 0;
        uint8_t c = line[at];
        if (c >= 'a' && c <= 'z') c = (uint8_t)(c - 32);
        if (c != (uint8_t)*word) return 0;
    }
    return at == n || line[at] == ' ';
}

// Whether an incomplete STARTTLS prelude line (no CRLF yet) can still fit within 4096 bytes:
// up to 4096 payload bytes, plus one trailing CR awaiting its LF.
static inline int mail_wire_partial_ok(const uint8_t *buf, size_t len) {
    return len <= 4096 || (len == 4097 && buf[4096] == '\r');
}

// Whether a STARTTLS prelude line (without its trailing CRLF) fits within 4096 bytes and holds no
// bare CR, LF, or NUL bytes.
static inline int mail_wire_line_ok(const uint8_t *line, size_t n) {
    if (n > 4096) return 0;
    for (size_t i = 0; i < n; i++) {
        if (line[i] == 0 || line[i] == '\r' || line[i] == '\n') return 0;
    }
    return 1;
}

static inline int mail_wire_imap_line(MailWireImapStart *st, const uint8_t *line, size_t n) {
    if (!mail_wire_line_ok(line, n) || ++st->lines > 128) return MAIL_WIRE_IMAP_REFUSED;
    if (st->stage == 0) {
        if (!mail_wire_word(line, n, 0, "* OK")) return MAIL_WIRE_IMAP_REFUSED;
        st->stage = 1;
        return MAIL_WIRE_IMAP_ASK;
    }
    if (n >= 2 && line[0] == '*' && line[1] == ' ') {
        if (mail_wire_word(line, n, 2, "BYE")) return MAIL_WIRE_IMAP_REFUSED;
        if (st->stage == 1 && mail_wire_word(line, n, 2, "CAPABILITY")) {
            for (size_t i = 12; i < n; i++) {
                if (line[i] == ' ' && mail_wire_word(line, n, i + 1, "STARTTLS")) st->offered = 1;
            }
        }
        return MAIL_WIRE_IMAP_MORE;
    }
    if (st->stage == 1 && st->offered && mail_wire_word(line, n, 0, "S1 OK")) {
        st->stage = 2;
        return MAIL_WIRE_IMAP_UPGRADE;
    }
    if (st->stage == 2 && mail_wire_word(line, n, 0, "S2 OK")) return MAIL_WIRE_IMAP_READY;
    return MAIL_WIRE_IMAP_REFUSED;
}

// Connect to a mail server on this computer, such as Proton Mail Bridge, begun as `start` says.
// `host` is one of mail_wire_loopback's addresses, or *status is INVALID and nothing is dialed.
// No authority vouches for such a server, so the system is not asked: the SHA-256 of the
// certificate it shows must be the 32 bytes at `pin`, or *status is TLS. That hash is copied to
// `seen` (at least 32 bytes) once known. With pin_len 0 nothing opens and *status is TLS.
uint64_t blood_crypt_mail_open_loopback(const uint8_t *host, uint64_t host_len, uint64_t port,
                                        uint64_t start, const uint8_t *pin, uint64_t pin_len,
                                        uint8_t *seen, uint64_t seen_cap, uint64_t timeout_ms,
                                        uint32_t *status);

// Hand all len bytes to the connection, in order, within timeout_ms. Returns a status.
uint32_t blood_crypt_mail_write(uint64_t conn, const uint8_t *bytes, uint64_t len,
                                uint64_t timeout_ms);

// Copy the next bytes the peer sent into out: at least 1, at most min(cap, want). Returns how
// many. 0 with *status OK is the end of the stream; 0 with any other *status is a fault.
// A TIMEOUT leaves the connection usable.
uint64_t blood_crypt_mail_read(uint64_t conn, uint8_t *out, uint64_t cap, uint64_t want,
                               uint64_t timeout_ms, uint32_t *status);

// Close the connection and forget its number. An unknown number is ignored.
void blood_crypt_mail_close(uint64_t conn);

// Abort all currently blocking or open mail connections (used on shutdown and preemption).
void blood_crypt_mail_cancel_all(void);

#endif
