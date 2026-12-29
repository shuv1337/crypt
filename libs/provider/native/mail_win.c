// The Windows side of `extern service NativeMail` (mail_wire.h): non-blocking Winsock sockets
// under Schannel, TLS 1.2 or newer, verified by the system for the host. Needs Windows 10 1809.
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#if !defined(_WIN32_WINNT) || _WIN32_WINNT < 0x0A00
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef SECURITY_WIN32
#define SECURITY_WIN32
#endif
#ifndef SCHANNEL_USE_BLACKLISTS
#define SCHANNEL_USE_BLACKLISTS
#endif

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <subauth.h>
#include <security.h>
#include <schannel.h>
#include <wincrypt.h>

#include "mail_wire.h"
#include <limits.h>
#include <string.h>

enum {
    ConnectionLimit = 64,
    NameCapacity = 254,
    // A handshake flight can span many records. Application writes need only one.
    InputCapacity = 256 * 1024,
    PlainCapacity = 16 * 1024,
    RecordCapacity = PlainCapacity + 2048 + 5
};

typedef struct {
    SOCKET socket;
    WCHAR host[NameCapacity];
    CtxtHandle context;
    SecPkgContext_StreamSizes sizes;
    DWORD protocol;
    // Only for a server on this computer: the certificate it must show, and the one it did.
    BOOL local;
    BOOL pinned;
    uint8_t pin[BLOOD_CRYPT_MAIL_PIN];
    BOOL showed;
    uint8_t seen[BLOOD_CRYPT_MAIL_PIN];
    BOOL established;
    BOOL killed;
    BOOL eof;
    LONG64 cancel_gen;
    ULONG buffered;
    ULONG start;
    ULONG available;
    uint8_t input[InputCapacity];
    uint8_t plain[PlainCapacity];
    uint8_t output[RecordCapacity];
} Stream;

// A coarse system tick can otherwise grant several short waits the same remaining time.
static uint64_t now_ms(void) {
    LARGE_INTEGER ticks, frequency;
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&ticks);
    uint64_t t = (uint64_t)ticks.QuadPart;
    uint64_t hz = (uint64_t)frequency.QuadPart;
    return (t / hz) * 1000 + ((t % hz) * 1000) / hz;
}

static uint64_t deadline_after(uint64_t ms) {
    uint64_t now = now_ms();
    return ms > UINT64_MAX - now ? UINT64_MAX : now + ms;
}

// An oversized wait is split into finite pieces, each timed against the original deadline.
static DWORD wait_ms(uint64_t deadline) {
    uint64_t now = now_ms();
    if (now >= deadline) return 0;
    uint64_t left = deadline - now;
    return left > INT_MAX ? (DWORD)INT_MAX : (DWORD)left;
}

static BOOL copy_host(WCHAR *name, const uint8_t *host, uint64_t n) {
    if (!host || !n || n >= NameCapacity) return FALSE;
    uint64_t first = 0;
    BOOL numeric = TRUE;
    for (uint64_t i = 0; i < n; ++i) {
        WCHAR ch = host[i];
        if (ch >= L'A' && ch <= L'Z') ch = (WCHAR)(ch + (L'a' - L'A'));
        if (ch == L'.') {
            if (i == first || name[i - 1] == L'-') return FALSE;
            first = i + 1;
            numeric = TRUE;
        } else {
            if (i - first >= 63 || (ch == L'-' && i == first)) return FALSE;
            if (ch < L'0' || ch > L'9') {
                if ((ch < L'a' || ch > L'z') && ch != L'-') return FALSE;
                numeric = FALSE;
            }
        }
        name[i] = ch;
    }
    if (!first || first == n || numeric || name[n - 1] == L'-') return FALSE;
    // As in wire_host, exclude the resolver's hexadecimal numeric-address spelling.
    if (n - first >= 2 && name[first] == L'0' && name[first + 1] == L'x') {
        uint64_t i = first + 2;
        for (; i < n; ++i) {
            WCHAR ch = name[i];
            if ((ch < L'0' || ch > L'9') && (ch < L'a' || ch > L'f')) break;
        }
        if (i == n) return FALSE;
    }
    name[n] = 0;
    return TRUE;
}

static SRWLOCK init_lock = SRWLOCK_INIT;
static CONDITION_VARIABLE init_done = CONDITION_VARIABLE_INIT;
static BOOL initializing;
static BOOL initialized;
static BOOL winsock_ready;
static CredHandle credentials;
// For servers on this computer alone: Schannel leaves the certificate to check_pin.
static CredHandle local_credentials;

static BOOL acquire(DWORD validation, CredHandle *into) {
    TLS_PARAMETERS tls = {0};
    tls.grbitDisabledProtocols = ~(DWORD)(SP_PROT_TLS1_2_CLIENT | SP_PROT_TLS1_3_CLIENT);
    SCH_CREDENTIALS config = {0};
    config.dwVersion = SCH_CREDENTIALS_VERSION;
    config.dwFlags = validation | SCH_CRED_NO_DEFAULT_CREDS | SCH_USE_STRONG_CRYPTO;
    config.cTlsParameters = 1;
    config.pTlsParameters = &tls;
    TimeStamp expiry;
    return AcquireCredentialsHandleW(NULL, UNISP_NAME_W, SECPKG_CRED_OUTBOUND, NULL,
                                     &config, NULL, NULL, into, &expiry) == SEC_E_OK;
}

static BOOL configure(void) {
    if (!winsock_ready) {
        WSADATA data;
        if (WSAStartup(MAKEWORD(2, 2), &data) != 0) return FALSE;
        winsock_ready = TRUE;
    }
    if (!acquire(SCH_CRED_AUTO_CRED_VALIDATION, &credentials)) return FALSE;
    if (acquire(SCH_CRED_MANUAL_CRED_VALIDATION, &local_credentials)) return TRUE;
    FreeCredentialsHandle(&credentials);
    return FALSE;
}

// Only one caller builds the shared credential. Other callers retain their own deadlines.
static uint32_t initialize(uint64_t deadline) {
    AcquireSRWLockExclusive(&init_lock);
    while (initializing) {
        DWORD left = wait_ms(deadline);
        if (!left) {
            ReleaseSRWLockExclusive(&init_lock);
            return BLOOD_CRYPT_MAIL_TIMEOUT;
        }
        if (!SleepConditionVariableSRW(&init_done, &init_lock, left, 0) &&
            GetLastError() != ERROR_TIMEOUT) {
            ReleaseSRWLockExclusive(&init_lock);
            return BLOOD_CRYPT_MAIL_FAILED;
        }
    }
    if (!initialized && wait_ms(deadline)) {
        initializing = TRUE;
        ReleaseSRWLockExclusive(&init_lock);
        BOOL ready = configure();
        AcquireSRWLockExclusive(&init_lock);
        initialized = ready;
        initializing = FALSE;
        WakeAllConditionVariable(&init_done);
    }
    BOOL ready = initialized;
    ReleaseSRWLockExclusive(&init_lock);
    if (!wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
    return ready ? BLOOD_CRYPT_MAIL_OK : BLOOD_CRYPT_MAIL_FAILED;
}

static uint32_t socket_fault(int error) {
    switch (error) {
        case WSAENOBUFS:
        case WSAEMFILE:
        case WSA_NOT_ENOUGH_MEMORY:
        case WSA_INVALID_HANDLE:
        case WSA_INVALID_PARAMETER:
        case WSANOTINITIALISED:
        case WSAEBADF:
        case WSAEFAULT:
        case WSAEINVAL:
        case WSAENOTSOCK:
        case WSAEDESTADDRREQ:
        case WSAEPROTOTYPE:
        case WSAEMSGSIZE:
            return BLOOD_CRYPT_MAIL_FAILED;
        default:
            return BLOOD_CRYPT_MAIL_CLOSED;
    }
}

typedef struct {
    volatile LONG refs;
    HANDLE done;
    WCHAR host[NameCapacity];
    uint16_t port;
    int error;
    ADDRINFOW *addresses;
} Lookup;

static volatile LONG lookups;

// The waiting caller and the resolver each own one reference. A timeout drops only the
// caller's reference: neither the event nor the input lives on the caller's stack.
static void release_lookup(Lookup *lookup) {
    if (InterlockedDecrement(&lookup->refs) != 0) return;
    if (lookup->addresses) FreeAddrInfoW(lookup->addresses);
    if (lookup->done) CloseHandle(lookup->done);
    SecureZeroMemory(lookup, sizeof(*lookup));
    HeapFree(GetProcessHeap(), 0, lookup);
    InterlockedDecrement(&lookups);
}

static DWORD WINAPI resolve_thread(void *argument) {
    Lookup *lookup = argument;
    WCHAR service[6] = {0};
    unsigned port = lookup->port;
    unsigned at = 5;
    do {
        service[--at] = (WCHAR)(L'0' + port % 10u);
        port /= 10u;
    } while (port);
    ADDRINFOW hints = {0};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    lookup->error = GetAddrInfoW(lookup->host, service + at, &hints, &lookup->addresses);
    SetEvent(lookup->done);
    release_lookup(lookup);
    return 0;
}

static uint32_t wait_lookup(Lookup *lookup, uint64_t deadline, ADDRINFOW **addresses) {
    for (;;) {
        DWORD left = wait_ms(deadline);
        if (!left) return BLOOD_CRYPT_MAIL_TIMEOUT;
        DWORD result = WaitForSingleObject(lookup->done, left);
        if (result == WAIT_TIMEOUT) continue;
        if (result != WAIT_OBJECT_0) return BLOOD_CRYPT_MAIL_FAILED;
        if (!wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
        int error = lookup->error;
        if (error != 0) {
            if (error == EAI_MEMORY || error == EAI_BADFLAGS || error == EAI_FAMILY ||
                error == EAI_SOCKTYPE || error == EAI_SERVICE || error == WSASYSCALLFAILURE ||
                error == WSASYSNOTREADY || error == WSAEPROTONOSUPPORT ||
                socket_fault(error) == BLOOD_CRYPT_MAIL_FAILED) return BLOOD_CRYPT_MAIL_FAILED;
            return BLOOD_CRYPT_MAIL_NO_ADDRESS;
        }
        if (!lookup->addresses) return BLOOD_CRYPT_MAIL_NO_ADDRESS;
        *addresses = lookup->addresses;
        lookup->addresses = NULL;
        return BLOOD_CRYPT_MAIL_OK;
    }
}

static uint32_t resolve(const WCHAR *name, uint16_t port, uint64_t deadline, ADDRINFOW **addresses) {
    if (!wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
    if (InterlockedIncrement(&lookups) > ConnectionLimit) {
        InterlockedDecrement(&lookups);
        return BLOOD_CRYPT_MAIL_FAILED;
    }
    Lookup *lookup = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*lookup));
    if (!lookup) {
        InterlockedDecrement(&lookups);
        return BLOOD_CRYPT_MAIL_FAILED;
    }
    lookup->refs = 1;
    memcpy(lookup->host, name, sizeof(lookup->host));
    lookup->port = port;
    lookup->done = CreateEventW(NULL, TRUE, FALSE, NULL);
    uint32_t status = BLOOD_CRYPT_MAIL_FAILED;
    if (lookup->done) {
        InterlockedIncrement(&lookup->refs);
        HANDLE thread = CreateThread(NULL, 0, resolve_thread, lookup, 0, NULL);
        if (thread) {
            CloseHandle(thread);
            status = wait_lookup(lookup, deadline, addresses);
        } else {
            release_lookup(lookup);
        }
    }
    release_lookup(lookup);
    return status;
}

static volatile LONG64 g_cancel_gen = 0;

enum SocketWait { ForConnect, ForRead, ForWrite };

static BOOL cancel_gen_changed(LONG64 gen) {
    return InterlockedCompareExchange64(&g_cancel_gen, 0, 0) != gen;
}

static uint32_t wait_socket_gen(SOCKET sock, enum SocketWait operation, uint64_t deadline, LONG64 gen) {
    // select shows a reset or closed peer only as readable. A blocked writer watches for
    // that too, or it would sit out its whole timeout on a dead connection.
    BOOL watch_peer = operation == ForWrite;
    for (;;) {
        if (cancel_gen_changed(gen)) {
            return BLOOD_CRYPT_MAIL_CLOSED;
        }
        fd_set ready = {1, {sock}};
        fd_set other = {1, {sock}};
        DWORD left = wait_ms(deadline);
        if (!left) return BLOOD_CRYPT_MAIL_TIMEOUT;
        if (left > 250u) left = 250u;
        TIMEVAL timeout = {(long)(left / 1000u), (long)((left % 1000u) * 1000u)};
        int count;
        if (operation == ForRead) {
            count = select(0, &ready, NULL, NULL, &timeout);
        } else if (operation == ForConnect) {
            count = select(0, NULL, &ready, &other, &timeout);
        } else {
            count = select(0, watch_peer ? &other : NULL, &ready, NULL, &timeout);
        }
        if (count == SOCKET_ERROR) {
            int error = WSAGetLastError();
            if (error == WSAEINTR) continue;
            return socket_fault(error);
        }
        if (count == 0) continue;
        if (operation == ForConnect) {
            int error = 0;
            int size = (int)sizeof(error);
            if (getsockopt(sock, SOL_SOCKET, SO_ERROR, (char *)&error, &size) == SOCKET_ERROR) {
                error = WSAGetLastError();
                if (error == WSAEINTR) continue;
                return socket_fault(error);
            }
            if (error) return socket_fault(error);
            if (other.fd_count || !ready.fd_count) return BLOOD_CRYPT_MAIL_CLOSED;
        } else if (operation == ForWrite && !ready.fd_count) {
            char probe;
            int n = recv(sock, &probe, 1, MSG_PEEK);
            if (!n) return BLOOD_CRYPT_MAIL_CLOSED;
            if (n < 0) {
                int error = WSAGetLastError();
                if (error != WSAEWOULDBLOCK && error != WSAEINTR) return socket_fault(error);
            } else {
                // Unread input is pending and would end every later wait at once.
                watch_peer = FALSE;
            }
            continue;
        }
        return BLOOD_CRYPT_MAIL_OK;
    }
}

static BOOL usable(const ADDRINFOW *a) {
    if (!a->ai_addr || a->ai_addrlen > INT_MAX) return FALSE;
    return (a->ai_family == AF_INET && a->ai_addrlen >= sizeof(SOCKADDR_IN)) ||
           (a->ai_family == AF_INET6 && a->ai_addrlen >= sizeof(SOCKADDR_IN6));
}

static uint32_t connect_one(SOCKET sock, const ADDRINFOW *a, uint64_t deadline, LONG64 gen) {
    u_long nonblocking = 1;
    int enabled = 1;
    if (ioctlsocket(sock, (long)FIONBIO, &nonblocking) == SOCKET_ERROR ||
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, (const char *)&enabled,
                   (int)sizeof(enabled)) == SOCKET_ERROR) return socket_fault(WSAGetLastError());

    if (!wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
    if (connect(sock, a->ai_addr, (int)a->ai_addrlen) == 0) return BLOOD_CRYPT_MAIL_OK;
    int error = WSAGetLastError();
    if (error != WSAEWOULDBLOCK && error != WSAEINPROGRESS && error != WSAEALREADY &&
        error != WSAEINTR) return socket_fault(error);
    return wait_socket_gen(sock, ForConnect, deadline, gen);
}

static uint32_t dial(Stream *stream, const ADDRINFOW *addresses, uint64_t deadline) {
    uint64_t remaining = 0;
    for (const ADDRINFOW *a = addresses; a; a = a->ai_next) {
        if (usable(a)) ++remaining;
    }
    if (!remaining) return BLOOD_CRYPT_MAIL_NO_ADDRESS;
    for (const ADDRINFOW *a = addresses; a; a = a->ai_next) {
        if (!usable(a)) continue;
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        uint64_t now = now_ms();
        if (now >= deadline) return BLOOD_CRYPT_MAIL_TIMEOUT;
        uint64_t slice = (deadline - now) / remaining;
        if (!slice) slice = 1;
        if (slice > deadline - now) slice = deadline - now;
        uint64_t until = now + slice;
        --remaining;
        SOCKET sock = WSASocketW(a->ai_family, SOCK_STREAM, IPPROTO_TCP, NULL, 0,
                                 WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
        if (sock == INVALID_SOCKET) {
            if (socket_fault(WSAGetLastError()) == BLOOD_CRYPT_MAIL_FAILED)
                return BLOOD_CRYPT_MAIL_FAILED;
            continue;
        }
        uint32_t status = connect_one(sock, a, until, stream->cancel_gen);
        if (status == BLOOD_CRYPT_MAIL_OK) {
            stream->socket = sock;
            return status;
        }
        closesocket(sock);
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        if (status == BLOOD_CRYPT_MAIL_FAILED) return status;
    }
    return wait_ms(deadline) ? BLOOD_CRYPT_MAIL_CLOSED : BLOOD_CRYPT_MAIL_TIMEOUT;
}

// Only a wait is timed. Bytes the kernel takes at once are never reported as late: a caller
// told TIMEOUT for a write that was in fact sent whole could send it twice.
static uint32_t send_all(Stream *stream, const void *buffer, ULONG length, uint64_t deadline) {
    const char *bytes = buffer;
    while (length) {
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        int chunk = length > INT_MAX ? INT_MAX : (int)length;
        int n = send(stream->socket, bytes, chunk, 0);
        if (n > 0) {
            bytes += n;
            length -= (ULONG)n;
            continue;
        }
        if (!n) return BLOOD_CRYPT_MAIL_CLOSED;
        int error = WSAGetLastError();
        if (error != WSAEWOULDBLOCK && error != WSAEINTR) return socket_fault(error);
        uint32_t status = wait_socket_gen(stream->socket, ForWrite, deadline, stream->cancel_gen);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
    }
    return BLOOD_CRYPT_MAIL_OK;
}

// A writer can service queued post-handshake records but must never wait for new input.
// Bytes the kernel already holds are taken even at the deadline: only the wait is timed.
static uint32_t receive_more(Stream *stream, uint64_t deadline, BOOL wait) {
    if (stream->buffered >= InputCapacity) return BLOOD_CRYPT_MAIL_TLS;
    for (;;) {
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        int n = recv(stream->socket, (char *)stream->input + stream->buffered,
                     (int)(InputCapacity - stream->buffered), 0);
        if (n > 0) {
            stream->buffered += (ULONG)n;
            return BLOOD_CRYPT_MAIL_OK;
        }
        if (!n) return BLOOD_CRYPT_MAIL_CLOSED;
        int error = WSAGetLastError();
        if (error != WSAEWOULDBLOCK && error != WSAEINTR) return socket_fault(error);
        if (!wait) return BLOOD_CRYPT_MAIL_OK;
        uint32_t status = wait_socket_gen(stream->socket, ForRead, deadline, stream->cancel_gen);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
    }
}

static uint32_t tls_fault(SECURITY_STATUS result) {
    return result == SEC_E_INSUFFICIENT_MEMORY ? BLOOD_CRYPT_MAIL_FAILED : BLOOD_CRYPT_MAIL_TLS;
}

// Schannel describes unconsumed input by its length, not by a separately owned buffer.
static uint32_t retain_extra(Stream *stream, const SecBufferDesc *input) {
    ULONG extra = 0;
    for (ULONG i = 0; i < input->cBuffers; ++i) {
        const SecBuffer *part = &input->pBuffers[i];
        if (part->BufferType == SECBUFFER_EXTRA) extra = part->cbBuffer;
    }
    if (extra > stream->buffered) return BLOOD_CRYPT_MAIL_TLS;
    ULONG used = stream->buffered - extra;
    if (extra) memmove(stream->input, stream->input + used, extra);
    stream->buffered = extra;
    return BLOOD_CRYPT_MAIL_OK;
}

// The same target is mandatory on every round, including key updates and shutdown.
// With automatic validation, SEC_E_OK is Schannel's chain and server-name verdict. A server on
// this computer has its own credential instead, and is checked by check_pin.
static SECURITY_STATUS context_step(Stream *stream, SecBufferDesc *input, SecBuffer *token,
                                    ULONG *attributes) {
    SecBufferDesc output = {SECBUFFER_VERSION, 1, token};
    PCtxtHandle previous = SecIsValidHandle(&stream->context) ? &stream->context : NULL;
    ULONG flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                  ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_USE_SUPPLIED_CREDS;
    TimeStamp expiry;
    return InitializeSecurityContextW(stream->local ? &local_credentials : &credentials, previous,
                                      stream->host, flags, 0,
                                      SECURITY_NATIVE_DREP, input, 0, &stream->context,
                                      &output, attributes, &expiry);
}

static uint32_t exchange(Stream *stream, uint64_t deadline, SECURITY_STATUS *result) {
    SecBuffer parts[2] = {
        {stream->buffered, SECBUFFER_TOKEN, stream->input},
        {0, SECBUFFER_EMPTY, NULL}
    };
    SecBufferDesc input = {SECBUFFER_VERSION, 2, parts};
    SecBuffer token = {0, SECBUFFER_TOKEN, NULL};
    ULONG attributes = 0;
    *result = context_step(stream, SecIsValidHandle(&stream->context) ? &input : NULL,
                           &token, &attributes);
    uint32_t status = BLOOD_CRYPT_MAIL_OK;
    // Only a round that moved the handshake on has bytes the peer must see. A failed round
    // keeps its own verdict whatever became of the socket.
    if (token.cbBuffer && (*result == SEC_E_OK || *result == SEC_I_CONTINUE_NEEDED)) {
        status = token.pvBuffer ? send_all(stream, token.pvBuffer, token.cbBuffer, deadline)
                                : BLOOD_CRYPT_MAIL_TLS;
    }
    if (token.pvBuffer) FreeContextBuffer(token.pvBuffer);
    if (status != BLOOD_CRYPT_MAIL_OK) return status;
    if (!SecIsValidHandle(&stream->context)) return tls_fault(*result);
    if (*result == SEC_E_OK && !stream->established &&
        (!(attributes & ISC_RET_CONFIDENTIALITY) || !(attributes & ISC_RET_STREAM)))
        return BLOOD_CRYPT_MAIL_TLS;
    if (*result == SEC_E_OK || *result == SEC_I_CONTINUE_NEEDED)
        return retain_extra(stream, &input);
    if (*result == SEC_E_INCOMPLETE_MESSAGE || *result == SEC_I_INCOMPLETE_CREDENTIALS)
        return BLOOD_CRYPT_MAIL_OK;
    return tls_fault(*result);
}

static uint32_t check_pin(Stream *stream) {
    PCCERT_CONTEXT shown = NULL;
    SECURITY_STATUS result = QueryContextAttributesW(&stream->context, SECPKG_ATTR_REMOTE_CERT_CONTEXT,
                                                     (void *)&shown);
    if (result != SEC_E_OK) return tls_fault(result);
    if (!shown) return BLOOD_CRYPT_MAIL_TLS;
    DWORD size = (DWORD)sizeof(stream->seen);
    stream->showed = CertGetCertificateContextProperty(shown, CERT_SHA256_HASH_PROP_ID, stream->seen, &size) &&
                     size == sizeof(stream->seen);
    CertFreeCertificateContext(shown);
    return stream->showed && stream->pinned && mail_wire_pin_eq(stream->seen, stream->pin)
        ? BLOOD_CRYPT_MAIL_OK : BLOOD_CRYPT_MAIL_TLS;
}

static uint32_t check_session(Stream *stream) {
    SecPkgContext_ConnectionInfo info = {0};
    SECURITY_STATUS result = QueryContextAttributesW(&stream->context, SECPKG_ATTR_CONNECTION_INFO,
                                                     &info);
    if (result != SEC_E_OK) return tls_fault(result);
    if (info.dwProtocol != SP_PROT_TLS1_2_CLIENT && info.dwProtocol != SP_PROT_TLS1_3_CLIENT)
        return BLOOD_CRYPT_MAIL_TLS;
    if (stream->local) {
        uint32_t status = check_pin(stream);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
    }
    stream->protocol = info.dwProtocol;

    SecPkgContext_StreamSizes *sizes = &stream->sizes;
    result = QueryContextAttributesW(&stream->context, SECPKG_ATTR_STREAM_SIZES, sizes);
    if (result != SEC_E_OK) return tls_fault(result);
    if (!sizes->cbMaximumMessage || sizes->cbMaximumMessage > PlainCapacity ||
        (uint64_t)sizes->cbHeader + sizes->cbMaximumMessage + sizes->cbTrailer > RecordCapacity)
        return BLOOD_CRYPT_MAIL_TLS;
    stream->established = TRUE;
    return BLOOD_CRYPT_MAIL_OK;
}

static uint32_t handshake(Stream *stream, uint64_t deadline) {
    BOOL retried = FALSE;
    for (;;) {
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        if (!wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
        ULONG before = stream->buffered;
        SECURITY_STATUS result;
        uint32_t status = exchange(stream, deadline, &result);
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        if (!wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
        if (result == SEC_E_OK) return check_session(stream);
        if (result == SEC_I_INCOMPLETE_CREDENTIALS) {
            // Retry the same flight once with the empty client credential.
            if (retried) return BLOOD_CRYPT_MAIL_TLS;
            retried = TRUE;
            continue;
        }
        retried = FALSE;
        // Input Schannel has just shortened may hold the next message whole. Input it left
        // untouched cannot: offering it again would spin, so more is awaited instead.
        if (result == SEC_I_CONTINUE_NEEDED && stream->buffered && stream->buffered < before)
            continue;
        status = receive_more(stream, deadline, TRUE);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
    }
}

static uint32_t post_handshake(Stream *stream, uint64_t deadline) {
    if (stream->protocol != SP_PROT_TLS1_3_CLIENT) return BLOOD_CRYPT_MAIL_TLS;
    SECURITY_STATUS result;
    uint32_t status = exchange(stream, deadline, &result);
    if (status != BLOOD_CRYPT_MAIL_OK) return status;
    return result == SEC_E_OK ? BLOOD_CRYPT_MAIL_OK : BLOOD_CRYPT_MAIL_TLS;
}

// Buffered records are decoded before the clock or the socket is consulted, so a read that
// arrives late still returns what is already here.
static uint32_t advance(Stream *stream, uint64_t deadline, BOOL wait) {
    while (!stream->available && !stream->eof) {
        ULONG before = stream->buffered;
        if (before) {
            SecBuffer parts[4] = {
                {before, SECBUFFER_DATA, stream->input},
                {0, SECBUFFER_EMPTY, NULL},
                {0, SECBUFFER_EMPTY, NULL},
                {0, SECBUFFER_EMPTY, NULL}
            };
            SecBufferDesc input = {SECBUFFER_VERSION, 4, parts};
            SECURITY_STATUS result = DecryptMessage(&stream->context, &input, 0, NULL);
            if (result == SEC_I_CONTEXT_EXPIRED) {
                stream->eof = TRUE;
                return BLOOD_CRYPT_MAIL_OK;
            }
            if (result == SEC_E_OK || result == SEC_I_RENEGOTIATE) {
                if (result == SEC_E_OK) {
                    for (ULONG i = 0; i < input.cBuffers; ++i) {
                        SecBuffer *data = &parts[i];
                        if (data->BufferType != SECBUFFER_DATA || !data->cbBuffer) continue;
                        if (!data->pvBuffer || data->cbBuffer > PlainCapacity - stream->available)
                            return BLOOD_CRYPT_MAIL_TLS;
                        memcpy(stream->plain + stream->available, data->pvBuffer, data->cbBuffer);
                        stream->available += data->cbBuffer;
                    }
                    stream->start = 0;
                }
                uint32_t status = retain_extra(stream, &input);
                if (status != BLOOD_CRYPT_MAIL_OK) return status;
                if (result == SEC_I_RENEGOTIATE) {
                    status = post_handshake(stream, deadline);
                    // A read cannot promise a resumable timeout after a partial token send.
                    if (wait && status == BLOOD_CRYPT_MAIL_TIMEOUT) return BLOOD_CRYPT_MAIL_CLOSED;
                    if (status != BLOOD_CRYPT_MAIL_OK) return status;
                }
                if (stream->buffered >= before) return BLOOD_CRYPT_MAIL_TLS;
                // A peer feeding records that carry no plaintext cannot hold a caller forever.
                if (!stream->available && !stream->buffered && !wait_ms(deadline)) return BLOOD_CRYPT_MAIL_TIMEOUT;
                continue;
            }
            if (result != SEC_E_INCOMPLETE_MESSAGE) return tls_fault(result);
        }
        uint32_t status = receive_more(stream, deadline, wait);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
        if (!wait && before == stream->buffered) break;
    }
    return BLOOD_CRYPT_MAIL_OK;
}

static uint32_t send_record(Stream *stream, const uint8_t *bytes, ULONG n, uint64_t deadline) {
    const SecPkgContext_StreamSizes *sizes = &stream->sizes;
    uint8_t *data = stream->output + sizes->cbHeader;
    SecBuffer parts[4] = {
        {sizes->cbHeader, SECBUFFER_STREAM_HEADER, stream->output},
        {n, SECBUFFER_DATA, data},
        {sizes->cbTrailer, SECBUFFER_STREAM_TRAILER, data + n},
        {0, SECBUFFER_EMPTY, NULL}
    };
    SecBufferDesc message = {SECBUFFER_VERSION, 4, parts};
    memcpy(data, bytes, n);
    SECURITY_STATUS result = EncryptMessage(&stream->context, 0, &message, 0);
    if (result != SEC_E_OK) return tls_fault(result);
    if (parts[0].cbBuffer > sizes->cbHeader || parts[1].cbBuffer > n ||
        parts[2].cbBuffer > sizes->cbTrailer) return BLOOD_CRYPT_MAIL_TLS;

    // The returned pieces can be shorter than their reservations. Never send the gaps.
    ULONG length = 0;
    for (unsigned i = 0; i < 3; ++i) {
        if (!parts[i].cbBuffer) continue;
        if (!parts[i].pvBuffer) return BLOOD_CRYPT_MAIL_TLS;
        if (parts[i].pvBuffer != stream->output + length)
            memmove(stream->output + length, parts[i].pvBuffer, parts[i].cbBuffer);
        length += parts[i].cbBuffer;
    }
    if (!length) return BLOOD_CRYPT_MAIL_TLS;
    return send_all(stream, stream->output, length, deadline);
}

static uint32_t write_bytes(Stream *stream, const uint8_t *bytes, uint64_t len, uint64_t deadline) {
    if (!len) return BLOOD_CRYPT_MAIL_OK;
    if (stream->killed || stream->eof) return BLOOD_CRYPT_MAIL_CLOSED;
    while (len) {
        uint32_t status = advance(stream, deadline, FALSE);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
        if (stream->eof) return BLOOD_CRYPT_MAIL_CLOSED;
        ULONG n = stream->sizes.cbMaximumMessage;
        if (len < n) n = (ULONG)len;
        status = send_record(stream, bytes, n, deadline);
        if (status != BLOOD_CRYPT_MAIL_OK) return status;
        bytes += n;
        len -= n;
    }
    return BLOOD_CRYPT_MAIL_OK;
}

static void send_shutdown(Stream *stream) {
    DWORD shutdown_code = SCHANNEL_SHUTDOWN;
    SecBuffer control = {(ULONG)sizeof(shutdown_code), SECBUFFER_TOKEN, &shutdown_code};
    SecBufferDesc input = {SECBUFFER_VERSION, 1, &control};
    if (ApplyControlToken(&stream->context, &input) != SEC_E_OK) return;
    SecBuffer token = {0, SECBUFFER_TOKEN, NULL};
    ULONG attributes = 0;
    context_step(stream, NULL, &token, &attributes);
    if (token.pvBuffer) {
        if (token.cbBuffer && token.cbBuffer <= INT_MAX)
            send(stream->socket, token.pvBuffer, (int)token.cbBuffer, 0);
        FreeContextBuffer(token.pvBuffer);
    }
}

static void disconnect(Stream *stream) {
    if (SecIsValidHandle(&stream->context)) DeleteSecurityContext(&stream->context);
    if (stream->socket != INVALID_SOCKET) closesocket(stream->socket);
    SecureZeroMemory(stream, sizeof(*stream));
    // Zero is neither an invalid socket nor an invalid context handle.
    stream->socket = INVALID_SOCKET;
    SecInvalidateHandle(&stream->context);
    stream->killed = TRUE;
}

// A busy slot with number zero belongs to an opener or to the last user of an unlisted
// stream. It still counts against the limit until that owner has released the resources.
typedef struct {
    uint64_t number;
    Stream *stream;
    BOOL busy;
} Slot;

static SRWLOCK table_lock = SRWLOCK_INIT;
static Slot table[ConnectionLimit];
static uint64_t last_number;
static Slot *reserve_slot(void) {
    Slot *slot = NULL;
    AcquireSRWLockExclusive(&table_lock);
    for (unsigned i = 0; i < ConnectionLimit; ++i) {
        if (!table[i].number && !table[i].busy) {
            slot = &table[i];
            slot->busy = TRUE;
            break;
        }
    }
    ReleaseSRWLockExclusive(&table_lock);
    return slot;
}

static void retire(Slot *slot, Stream *stream) {
    if (stream) {
        if (!stream->killed) {
            if (stream->established) send_shutdown(stream);
            disconnect(stream);
        }
        HeapFree(GetProcessHeap(), 0, stream);
    }
    AcquireSRWLockExclusive(&table_lock);
    slot->stream = NULL;
    slot->busy = FALSE;
    ReleaseSRWLockExclusive(&table_lock);
}

static Slot *find_locked(uint64_t number) {
    if (!number) return NULL;
    for (unsigned i = 0; i < ConnectionLimit; ++i) {
        if (table[i].number == number) return &table[i];
    }
    return NULL;
}

static Slot *begin_call(uint64_t number, uint32_t *status) {
    AcquireSRWLockExclusive(&table_lock);
    Slot *slot = find_locked(number);
    if (!slot) {
        *status = BLOOD_CRYPT_MAIL_INVALID;
    } else if (slot->busy) {
        *status = BLOOD_CRYPT_MAIL_FAILED;
        slot = NULL;
    } else {
        slot->busy = TRUE;
    }
    ReleaseSRWLockExclusive(&table_lock);
    return slot;
}

static void end_call(Slot *slot, uint32_t status, BOOL writing) {
    Stream *stream = slot->stream;
    if (!stream->killed && (!stream->eof || cancel_gen_changed(stream->cancel_gen)) &&
        status != BLOOD_CRYPT_MAIL_OK && (writing || status != BLOOD_CRYPT_MAIL_TIMEOUT)) disconnect(stream);

    AcquireSRWLockExclusive(&table_lock);
    BOOL unlisted = !slot->number;
    if (!unlisted) slot->busy = FALSE;
    ReleaseSRWLockExclusive(&table_lock);
    if (unlisted) retire(slot, stream);
}

// Every address a picture host resolves to must be public on port 443. One that is not
// refuses the host whole before any socket is opened.
static BOOL public_addresses(const ADDRINFOW *addresses) {
    for (const ADDRINFOW *a = addresses; a; a = a->ai_next) {
        if (!usable(a)) return FALSE;
        if (a->ai_family == AF_INET) {
            SOCKADDR_IN v4;
            memcpy(&v4, a->ai_addr, sizeof(v4));
            if (v4.sin_family != AF_INET ||
                ntohs(v4.sin_port) != BLOOD_CRYPT_MAIL_PICTURE_PORT ||
                !mail_wire_public((const uint8_t *)&v4.sin_addr, 4)) return FALSE;
        } else {
            SOCKADDR_IN6 v6;
            memcpy(&v6, a->ai_addr, sizeof(v6));
            if (v6.sin6_family != AF_INET6 ||
                ntohs(v6.sin6_port) != BLOOD_CRYPT_MAIL_PICTURE_PORT ||
                !mail_wire_public((const uint8_t *)&v6.sin6_addr, 16)) return FALSE;
        }
    }
    return addresses != NULL;
}

static BOOL smtp_line_is_starttls(const uint8_t *line, size_t n) {
    if (n < 12) return FALSE;
    const char *kw = "STARTTLS";
    for (size_t i = 0; i < 8; i++) {
        uint8_t c = line[4 + i];
        if (c >= 'a' && c <= 'z') c = (uint8_t)(c - 32);
        if (c != (uint8_t)kw[i]) return FALSE;
    }
    return n == 12 || line[12] == ' ' || line[12] == '\t';
}

static uint32_t smtp_starttls_prelude(Stream *stream, uint64_t deadline) {
    int stage = 0;
    BOOL has_starttls = FALSE;
    uint16_t reply_code = 0;
    size_t reply_lines = 0;
    for (;;) {
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        if (stream->buffered >= 4098) return BLOOD_CRYPT_MAIL_TLS;
        uint32_t st = receive_more(stream, deadline, TRUE);
        if (st != BLOOD_CRYPT_MAIL_OK) return st;
        size_t pos = 0;
        for (size_t i = 0; i + 1 < (size_t)stream->buffered; i++) {
            if (stream->input[i] != '\r' || stream->input[i + 1] != '\n') continue;
            size_t line_len = i - pos;
            const uint8_t *line = stream->input + pos;
            pos = i + 2;
            i++;
            if (line_len < 3 || !mail_wire_line_ok(line, line_len) ||
                line[0] < '2' || line[0] > '5' || line[1] < '0' || line[1] > '9' ||
                line[2] < '0' || line[2] > '9') return BLOOD_CRYPT_MAIL_TLS;
            if (line_len > 3 && line[3] != ' ' && line[3] != '-') return BLOOD_CRYPT_MAIL_TLS;
            uint16_t code = (uint16_t)((line[0] - '0') * 100 + (line[1] - '0') * 10 + (line[2] - '0'));
            if (reply_lines == 0) reply_code = code;
            else if (reply_code != code) return BLOOD_CRYPT_MAIL_TLS;
            if (++reply_lines > 128) return BLOOD_CRYPT_MAIL_TLS;
            if (stage == 1 && code == 250 && reply_lines > 1 && smtp_line_is_starttls(line, line_len)) {
                has_starttls = TRUE;
            }
            if (line_len > 3 && line[3] == '-') continue;
            reply_lines = 0;
            if (pos != (size_t)stream->buffered) return BLOOD_CRYPT_MAIL_TLS;
            stream->buffered = 0;
            if (stage == 0) {
                if (code != 220) return BLOOD_CRYPT_MAIL_TLS;
                static const char ehlo[] = "EHLO [127.0.0.1]\r\n";
                st = send_all(stream, ehlo, (ULONG)(sizeof(ehlo) - 1), deadline);
                if (st != BLOOD_CRYPT_MAIL_OK) return st;
                stage = 1;
            } else if (stage == 1) {
                if (code != 250 || !has_starttls) return BLOOD_CRYPT_MAIL_TLS;
                static const char cmd[] = "STARTTLS\r\n";
                st = send_all(stream, cmd, (ULONG)(sizeof(cmd) - 1), deadline);
                if (st != BLOOD_CRYPT_MAIL_OK) return st;
                stage = 2;
            } else {
                if (code != 220) return BLOOD_CRYPT_MAIL_TLS;
                return BLOOD_CRYPT_MAIL_OK;
            }
            pos = 0;
            break;
        }
        if (pos > 0) {
            stream->buffered -= (ULONG)pos;
            if (stream->buffered > 0) memmove(stream->input, stream->input + pos, stream->buffered);
        }
        if (!mail_wire_partial_ok(stream->input, (size_t)stream->buffered)) return BLOOD_CRYPT_MAIL_TLS;
    }
}

static uint32_t imap_starttls_prelude(Stream *stream, uint64_t deadline) {
    MailWireImapStart state = {0, 0, 0};
    for (;;) {
        if (cancel_gen_changed(stream->cancel_gen)) return BLOOD_CRYPT_MAIL_CLOSED;
        if (stream->buffered >= 4098) return BLOOD_CRYPT_MAIL_TLS;
        uint32_t st = receive_more(stream, deadline, TRUE);
        if (st != BLOOD_CRYPT_MAIL_OK) return st;
        size_t pos = 0;
        for (size_t i = 0; i + 1 < (size_t)stream->buffered; i++) {
            if (stream->input[i] != '\r' || stream->input[i + 1] != '\n') continue;
            size_t line_len = i - pos;
            if (line_len > 4096) return BLOOD_CRYPT_MAIL_TLS;
            int next = mail_wire_imap_line(&state, stream->input + pos, line_len);
            pos = i + 2;
            i++;
            if (next == MAIL_WIRE_IMAP_MORE) continue;
            // Nothing may follow a line that is answered, least of all the last (CVE-2011-0411).
            if (next == MAIL_WIRE_IMAP_REFUSED || pos != (size_t)stream->buffered) return BLOOD_CRYPT_MAIL_TLS;
            stream->buffered = 0;
            if (next == MAIL_WIRE_IMAP_READY) return BLOOD_CRYPT_MAIL_OK;
            const char *cmd = next == MAIL_WIRE_IMAP_ASK ? BLOOD_CRYPT_MAIL_IMAP_CAPABILITY
                                                         : BLOOD_CRYPT_MAIL_IMAP_STARTTLS;
            st = send_all(stream, cmd, (ULONG)strlen(cmd), deadline);
            if (st != BLOOD_CRYPT_MAIL_OK) return st;
            pos = 0;
            break;
        }
        if (pos > 0) {
            stream->buffered -= (ULONG)pos;
            if (stream->buffered > 0) memmove(stream->input, stream->input + pos, stream->buffered);
        }
        if (!mail_wire_partial_ok(stream->input, (size_t)stream->buffered)) return BLOOD_CRYPT_MAIL_TLS;
    }
}

static uint32_t starttls_prelude(Stream *stream, uint64_t start, uint64_t deadline) {
    if (start == BLOOD_CRYPT_MAIL_START_IMAP) return imap_starttls_prelude(stream, deadline);
    if (start == BLOOD_CRYPT_MAIL_START_SMTP) return smtp_starttls_prelude(stream, deadline);
    return BLOOD_CRYPT_MAIL_OK;
}

// `seen` is NULL except for a server on this computer, whose host is a loopback address.
static uint64_t open_stream(const uint8_t *host, uint64_t host_len, uint64_t port,
                            uint64_t timeout_ms, BOOL picture, uint64_t start, const uint8_t *pin,
                            uint8_t *seen, uint32_t *status) {
    if (!status) return 0;
    LONG64 open_gen = InterlockedCompareExchange64(&g_cancel_gen, 0, 0);
    WCHAR name[NameCapacity] = {0};
    BOOL named = FALSE;
    if (!seen) {
        named = copy_host(name, host, host_len);
    } else if (mail_wire_loopback(host, host_len)) {
        for (uint64_t i = 0; i < host_len; ++i) name[i] = host[i];
        named = TRUE;
    }
    if (!port || port > 65535 || !named) {
        *status = BLOOD_CRYPT_MAIL_INVALID;
        return 0;
    }
    uint64_t deadline = deadline_after(timeout_ms);
    if (!timeout_ms) {
        *status = BLOOD_CRYPT_MAIL_TIMEOUT;
        return 0;
    }
    *status = initialize(deadline);
    if (*status != BLOOD_CRYPT_MAIL_OK) return 0;
    Slot *slot = reserve_slot();
    if (!slot) {
        *status = BLOOD_CRYPT_MAIL_FAILED;
        return 0;
    }
    Stream *stream = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*stream));
    if (!stream) {
        *status = BLOOD_CRYPT_MAIL_FAILED;
        retire(slot, NULL);
        return 0;
    }
    stream->socket = INVALID_SOCKET;
    stream->cancel_gen = open_gen;
    SecInvalidateHandle(&stream->context);
    memcpy(stream->host, name, sizeof(name));
    stream->local = seen != NULL;
    stream->pinned = pin != NULL;
    if (pin) memcpy(stream->pin, pin, sizeof(stream->pin));
    ADDRINFOW *addresses = NULL;
    *status = resolve(stream->host, (uint16_t)port, deadline, &addresses);
    if (*status == BLOOD_CRYPT_MAIL_OK) {
        // Dial the same resolved list that was just checked, with no second lookup.
        if (picture && !public_addresses(addresses)) *status = BLOOD_CRYPT_MAIL_INVALID;
        else *status = dial(stream, addresses, deadline);
        FreeAddrInfoW(addresses);
    }
    if (*status == BLOOD_CRYPT_MAIL_OK) *status = starttls_prelude(stream, start, deadline);
    if (*status == BLOOD_CRYPT_MAIL_OK) *status = handshake(stream, deadline);

    uint64_t number = 0;
    // A host refused for its addresses stays refused, however late that was settled.
    if (*status != BLOOD_CRYPT_MAIL_INVALID) {
        if (cancel_gen_changed(open_gen)) *status = BLOOD_CRYPT_MAIL_CLOSED;
        else if (!wait_ms(deadline)) *status = BLOOD_CRYPT_MAIL_TIMEOUT;
    }
    if (seen && stream->showed && (*status == BLOOD_CRYPT_MAIL_OK || *status == BLOOD_CRYPT_MAIL_TLS)) {
        memcpy(seen, stream->seen, sizeof(stream->seen));
    }
    if (*status == BLOOD_CRYPT_MAIL_OK) {
        AcquireSRWLockExclusive(&table_lock);
        if (cancel_gen_changed(open_gen)) {
            *status = BLOOD_CRYPT_MAIL_CLOSED;
        } else if (!wait_ms(deadline)) {
            *status = BLOOD_CRYPT_MAIL_TIMEOUT;
        } else if (last_number != UINT64_MAX) {
            number = ++last_number;
            slot->stream = stream;
            slot->number = number;
            slot->busy = FALSE;
        } else {
            *status = BLOOD_CRYPT_MAIL_FAILED;
        }
        ReleaseSRWLockExclusive(&table_lock);
    }
    if (!number) {
        if (cancel_gen_changed(open_gen) && !stream->killed) disconnect(stream);
        retire(slot, stream);
    }
    return number;
}

uint64_t blood_crypt_mail_open(const uint8_t *host, uint64_t host_len, uint64_t port,
                               uint64_t timeout_ms, uint32_t *status) {
    return open_stream(host, host_len, port, timeout_ms, FALSE, BLOOD_CRYPT_MAIL_START_TLS, NULL, NULL, status);
}

uint64_t blood_crypt_mail_open_picture(const uint8_t *host, uint64_t host_len,
                                       uint64_t timeout_ms, uint32_t *status) {
    return open_stream(host, host_len, BLOOD_CRYPT_MAIL_PICTURE_PORT, timeout_ms, TRUE,
                       BLOOD_CRYPT_MAIL_START_TLS, NULL, NULL, status);
}

uint64_t blood_crypt_mail_open_smtp_starttls(const uint8_t *host, uint64_t host_len, uint64_t port,
                                             uint64_t timeout_ms, uint32_t *status) {
    return open_stream(host, host_len, port, timeout_ms, FALSE, BLOOD_CRYPT_MAIL_START_SMTP, NULL, NULL, status);
}

uint64_t blood_crypt_mail_open_loopback(const uint8_t *host, uint64_t host_len, uint64_t port,
                                        uint64_t start, const uint8_t *pin, uint64_t pin_len,
                                        uint8_t *seen, uint64_t seen_cap, uint64_t timeout_ms,
                                        uint32_t *status) {
    if (!status) return 0;
    if (start > BLOOD_CRYPT_MAIL_START_SMTP || !seen || seen_cap < BLOOD_CRYPT_MAIL_PIN ||
        (pin_len && (!pin || pin_len != BLOOD_CRYPT_MAIL_PIN))) {
        *status = BLOOD_CRYPT_MAIL_INVALID;
        return 0;
    }
    return open_stream(host, host_len, port, timeout_ms, FALSE, start, pin_len ? pin : NULL, seen, status);
}

uint32_t blood_crypt_mail_write(uint64_t conn, const uint8_t *bytes, uint64_t len,
                                uint64_t timeout_ms) {
    if (len && !bytes) return BLOOD_CRYPT_MAIL_INVALID;
    uint64_t deadline = deadline_after(timeout_ms);
    uint32_t status;
    Slot *slot = begin_call(conn, &status);
    if (!slot) return status;
    // Leave killed FALSE on newly observed cancellation so end_call runs disconnect().
    status = (slot->stream->killed || cancel_gen_changed(slot->stream->cancel_gen)) ? BLOOD_CRYPT_MAIL_CLOSED : write_bytes(slot->stream, bytes, len, deadline);
    end_call(slot, status, TRUE);
    return status;
}

uint64_t blood_crypt_mail_read(uint64_t conn, uint8_t *out, uint64_t cap, uint64_t want,
                              uint64_t timeout_ms, uint32_t *status) {
    if (!status) return 0;
    uint64_t limit = cap < want ? cap : want;
    if (!out || !limit) {
        *status = BLOOD_CRYPT_MAIL_INVALID;
        return 0;
    }
    uint64_t deadline = deadline_after(timeout_ms);
    Slot *slot = begin_call(conn, status);
    if (!slot) return 0;
    Stream *stream = slot->stream;
    // Leave killed FALSE on newly observed cancellation so end_call runs disconnect().
    uint32_t result = (stream->killed || cancel_gen_changed(stream->cancel_gen)) ? BLOOD_CRYPT_MAIL_CLOSED : advance(stream, deadline, TRUE);
    ULONG n = 0;
    if (result == BLOOD_CRYPT_MAIL_OK && !stream->eof) {
        n = stream->available;
        if (limit < n) n = (ULONG)limit;
        if (!n) {
            result = BLOOD_CRYPT_MAIL_TLS;
        } else {
            memcpy(out, stream->plain + stream->start, n);
            SecureZeroMemory(stream->plain + stream->start, n);
            stream->start += n;
            stream->available -= n;
        }
    }
    end_call(slot, result, FALSE);
    *status = result;
    return n;
}

void blood_crypt_mail_close(uint64_t conn) {
    AcquireSRWLockExclusive(&table_lock);
    Slot *slot = find_locked(conn);
    if (slot) {
        slot->number = 0;
        if (slot->busy) slot = NULL;
        else slot->busy = TRUE;
    }
    ReleaseSRWLockExclusive(&table_lock);
    if (slot) retire(slot, slot->stream);
}

void blood_crypt_mail_cancel_all(void) {
    InterlockedIncrement64(&g_cancel_gen);
}
