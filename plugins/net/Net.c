// The net standard plugin: TCP connections and servers, TLS connections and servers, and UDP sockets, that never block the program (DESIGN 9).
// SDL_net resolves names and moves data in the background; a plugin asks for the state of a connection and takes what arrived when it wants, such as from a timer, or when a watch tells it that something arrived.

// SDL_net is compiled into this plugin (DESIGN 1); its functions stay inside it, and it finds the network interfaces with getifaddrs, as its own build does on Linux
// its socket code needs the POSIX names that strict C23 leaves out
#define _DEFAULT_SOURCE
#define SDL_DECLSPEC
#define HAVE_GETIFADDRS
// on Windows, SDL_net names its socket functions read and write, which MinGW's io.h declares too, so they get names of their own here;
// io.h comes first, so its declarations keep theirs
#ifdef _WIN32
#include <io.h>
#define read NetSocketRead
#define write NetSocketWrite
#endif
#include "src/SDL_net.c"
#ifdef _WIN32
#undef read
#undef write
#else
#include <netinet/tcp.h>
#endif

#include "OpenECS.h"

// TLS comes from mbedTLS, which is compiled into this plugin too
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/error.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/platform.h>
#include <mbedtls/ssl.h>
#include <psa/crypto.h>

// Windows keeps its trusted certificates in a store of its own, which crypt32 reads
#if defined(SDL_PLATFORM_WINDOWS)
#include <windows.h>
#include <wincrypt.h>
#endif

#define STB_DS_IMPLEMENTATION
#include "stbSDL3.h"

#pragma region Source Only

/// @brief The most hosts a UDP socket keeps resolved, so that sending to them again does not resolve them again.
#define NET_UDP_HOSTS 8

/// @brief The states of a connection, as net.status gives them.
typedef enum NetState
{
    NetState_Failed = -1, // it could not connect, or it closed
    NetState_Waiting = 0, // the name is being resolved, or the connection being made
    NetState_Connected = 1,
} NetState;

/// @brief The function that a watched connection calls on the main thread when something arrived (DESIGN 9).
typedef void (*NetArrivedFunction)(void);

/// @brief A watch of a connection: a thread that waits for its socket to have something to read, and tells the main thread.
/// Its connection and each call that waits for the main thread hold it; the last to let go frees it.
typedef struct NetWatch
{
    struct NetConnection *connection; // main thread only: nullptr once the watch stopped
    NetArrivedFunction Arrived;       // main thread only
    SDL_Thread *thread;               // nullptr until the socket exists
    Socket handle;                    // the socket's own handle, which the thread waits on; SDL_net's socket is the main thread's
    SDL_AtomicInt stop;               // the thread ends
    SDL_Semaphore *told;              // the main thread called Arrived, so the thread waits again
    SDL_AtomicInt holders;
    ECSTimer resolving; // moves a connection on while its host's name resolves, as nothing else may call it
} NetWatch;

/// @brief A TCP connection: to a host, while its name resolves, then a stream socket.
typedef struct NetConnection
{
    NET_Address *address; // nullptr for a connection that a server accepted
    u16 port;
    NET_StreamSocket *socket; // nullptr until the name resolves, and after it closes
    bool failed;
    char error[256];              // why it failed, or empty
    u8 *received;                 // what receive gave last, kept until the next receive
    mbedtls_ssl_context *tls;     // a TLS connection's state, or nullptr for plain TCP
    bool secured;                 // the TLS handshake is done
    struct NetServer *acceptedBy; // the TLS server that accepted it, whose configuration it uses, or nullptr
    NetWatch *watch;              // nullptr unless it is watched
} NetConnection;

/// @brief A server that waits for TCP connections, and for TLS, its certificate, key and configuration.
typedef struct NetServer
{
    NET_Server *server;      // nullptr once its handle is gone
    u16 port;                // the port it listens on, also when 0 asked for a free one
    mbedtls_ssl_config *tls; // nullptr for plain TCP
    mbedtls_x509_crt certificate;
    mbedtls_pk_context key;
    u32 users; // its handle, and each TLS connection it accepted, as they use its configuration
} NetServer;

/// @brief A datagram waiting for its host's name to resolve.
typedef struct NetPendingDatagram
{
    NET_Address *address;
    u16 port;
    u8 *data;
    usz size;
} NetPendingDatagram;

/// @brief A UDP socket: datagrams waiting to be sent, the hosts it resolved, and what it received last.
typedef struct NetUdp
{
    NET_DatagramSocket *socket;
    NetPendingDatagram *pending; // stb_ds array, in the order they were sent
    struct
    {
        char *host;
        NET_Address *address;
    } hosts[NET_UDP_HOSTS]; // replaced in turn once full
    usz nextHost;
    NET_Datagram *received; // what receiveFrom gave last, kept until the next receiveFrom
} NetUdp;

static struct
{
    ECSPlugin plugin;
    bool netStarted;

    // what every TLS connection shares, made at the first one
    bool tlsStarted;
    mbedtls_ssl_config tlsConfig;
    mbedtls_x509_crt certificates; // the system's trusted certificates
    mbedtls_entropy_context entropy;
    mbedtls_ctr_drbg_context random;
} NET = {0};

/// @brief Marks a connection failed, and keeps why, unless it failed before.
static void NetFailConnection(NetConnection *connection, SDL_PRINTF_FORMAT_STRING const char *format, ...) SDL_PRINTF_VARARG_FUNC(2);

static void NetFailConnection(NetConnection *connection, const char *format, ...)
{
    if (connection->failed)
    {
        return;
    }

    connection->failed = true;
    va_list arguments;
    va_start(arguments, format);
    (void)SDL_vsnprintf(connection->error, sizeof(connection->error), format, arguments);
    va_end(arguments);
}

/// @brief Checks that a port is one a connection or socket can use: from 0 to 65535, or from 1 when it is a host's.
static bool NetCheckPort(i32 port, i32 lowest)
{
    return ECS_Check(NET.plugin, port >= lowest && port <= 65535, "The port %d is not from %d to 65535.", (int)port, (int)lowest);
}

#pragma region TLS

/// @brief Gives the system's file of trusted certificates, which TLS checks servers with: SSL_CERT_FILE, or the file of a known distribution.
static const char *NetFindCertificates(void)
{
    const char *const paths[] = {
        SDL_getenv("SSL_CERT_FILE"),
        "/etc/ssl/certs/ca-certificates.crt", // Debian, Ubuntu, Arch
        "/etc/pki/tls/certs/ca-bundle.crt",   // Fedora, RHEL
        "/etc/ssl/ca-bundle.pem",             // openSUSE
        "/etc/ssl/cert.pem",                  // Alpine
    };

    for (usz i = 0; i < (usz)SDL_arraysize(paths); i++)
    {
        if (paths[i] != nullptr && SDL_GetPathInfo(paths[i], nullptr))
        {
            return paths[i];
        }
    }

    return nullptr;
}

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief Adds the certificates of Windows' store of trusted root certificates to the trusted ones. Gives how many it added.
static usz NetReadWindowsCertificates(void)
{
    HCERTSTORE store = CertOpenSystemStoreW(0, L"ROOT");
    usz count = 0;

    if (store == nullptr)
    {
        return 0;
    }

    // each call frees the certificate it is given, and the last one gives nullptr
    for (PCCERT_CONTEXT certificate = CertEnumCertificatesInStore(store, nullptr); certificate != nullptr; certificate = CertEnumCertificatesInStore(store, certificate))
    {
        if ((certificate->dwCertEncodingType & X509_ASN_ENCODING) != 0 &&
            mbedtls_x509_crt_parse_der(&NET.certificates, certificate->pbCertEncoded, certificate->cbCertEncoded) == 0)
        {
            count++;
        }
    }

    CertCloseStore(store, 0);
    return count;
}
#endif

/// @brief Frees what TLS connections share.
static void NetTlsStop(void)
{
    if (NET.tlsStarted)
    {
        mbedtls_ssl_config_free(&NET.tlsConfig);
        mbedtls_x509_crt_free(&NET.certificates);
        mbedtls_ctr_drbg_free(&NET.random);
        mbedtls_entropy_free(&NET.entropy);
        mbedtls_psa_crypto_free();
        NET.tlsStarted = false;
    }
}

/// @brief Makes what TLS connections share, once: the random generator, the trusted certificates and the configuration of a client.
/// @return false if TLS cannot start, with why in retError.
static bool NetTlsStart(const char **retError)
{
    if (NET.tlsStarted)
    {
        return true;
    }

    mbedtls_ssl_config_init(&NET.tlsConfig);
    mbedtls_x509_crt_init(&NET.certificates);
    mbedtls_entropy_init(&NET.entropy);
    mbedtls_ctr_drbg_init(&NET.random);
    NET.tlsStarted = true;

    // a file of trusted certificates comes first; Windows has none, so its store is read when SSL_CERT_FILE names none
    const char *file = NetFindCertificates();
    bool trusted = file != nullptr && mbedtls_x509_crt_parse_file(&NET.certificates, file) >= 0;

#if defined(SDL_PLATFORM_WINDOWS)
    trusted = trusted || NetReadWindowsCertificates() > 0;
#endif

    if (!trusted)
    {
        ECS_LogWarn(NET.plugin, "No trusted certificates can be read, so TLS connections fail; SSL_CERT_FILE can name a file of them");
    }

    if (psa_crypto_init() != PSA_SUCCESS ||
        mbedtls_ctr_drbg_seed(&NET.random, mbedtls_entropy_func, &NET.entropy, (const unsigned char *)"openecs.net", 11) != 0 ||
        mbedtls_ssl_config_defaults(&NET.tlsConfig, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT) != 0)
    {
        // a later connection tries again from the start
        ECS_Fail(NET.plugin, retError, "TLS cannot start");
        NetTlsStop();
        return false;
    }

    mbedtls_ssl_conf_authmode(&NET.tlsConfig, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_ca_chain(&NET.tlsConfig, &NET.certificates, nullptr);
    mbedtls_ssl_conf_rng(&NET.tlsConfig, mbedtls_ctr_drbg_random, &NET.random);
    return true;
}

/// @brief Adds the certificates of a PEM file to the trusted ones, which later TLS connections check servers with.
static bool NetTrust(const char *path, const char **retError)
{
    char *fullPath = nullptr;
    *retError = nullptr;

    if (ECSPath_GetFull(&fullPath, path) != SHUResult_Ok)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        return false;
    }

    if (!NetTlsStart(retError))
    {
        ECSPath_Free(fullPath);
        return false;
    }

    // as with the system's file, the certificates that parse are trusted, and those that do not are reported
    int failed = mbedtls_x509_crt_parse_file(&NET.certificates, fullPath);
    bool trusted = failed >= 0;

    if (!trusted)
    {
        ECS_Fail(NET.plugin, retError, "The certificates of '%s' cannot be read.", fullPath);
    }
    else if (failed > 0)
    {
        ECS_LogWarn(NET.plugin, "%d certificates of '%s' cannot be read; the others are trusted", failed, fullPath);
    }

    ECSPath_Free(fullPath);
    return trusted;
}

/// @brief Gives TLS's bytes to the socket; SDL_net queues them all.
static int NetTlsSend(void *data, const unsigned char *bytes, size_t length)
{
    NetConnection *connection = data;
    return length <= (usz)SDL_MAX_SINT32 && NET_WriteToStreamSocket(connection->socket, bytes, (int)length) ? (int)length : MBEDTLS_ERR_NET_SEND_FAILED;
}

/// @brief Takes the bytes that have arrived for TLS; none yet means TLS waits.
static int NetTlsReceive(void *data, unsigned char *bytes, size_t length)
{
    NetConnection *connection = data;
    int count = NET_ReadFromStreamSocket(connection->socket, bytes, (int)SDL_min(length, (usz)SDL_MAX_SINT32));
    return count < 0 ? MBEDTLS_ERR_NET_RECV_FAILED : count == 0 ? MBEDTLS_ERR_SSL_WANT_READ
                                                                : count;
}

/// @brief Gives a connection the state of a TLS connection with a configuration: a client's, or the server's that accepted it.
/// @return false if out of memory.
static bool NetAddTls(NetConnection *connection, const mbedtls_ssl_config *config)
{
    connection->tls = SDL_malloc(sizeof(mbedtls_ssl_context));

    if (connection->tls == nullptr)
    {
        return false;
    }

    mbedtls_ssl_init(connection->tls);

    if (mbedtls_ssl_setup(connection->tls, config) != 0)
    {
        NetFailConnection(connection, "TLS cannot start");
    }

    mbedtls_ssl_set_bio(connection->tls, connection, NetTlsSend, NetTlsReceive, nullptr);
    return true;
}

/// @brief Says in words why a handshake failed. For a refused certificate, mbedTLS's error says only that it is refused, and keeps the reasons apart.
/// @param retWords Gets the words, at most size bytes with their end.
static void NetDescribeHandshake(const mbedtls_ssl_context *tls, int error, char *retWords, usz size)
{
    static const struct
    {
        u32 flag;
        const char *words;
    } REFUSALS[] = {
        {MBEDTLS_X509_BADCERT_NOT_TRUSTED, "it is not trusted"},
        {MBEDTLS_X509_BADCERT_CN_MISMATCH, "it is for another host"},
        {MBEDTLS_X509_BADCERT_EXPIRED, "it has expired"},
        {MBEDTLS_X509_BADCERT_FUTURE, "it is not valid yet"},
    };

    // other reasons, which are rare, keep mbedTLS's words
    mbedtls_strerror(error, retWords, size);
    u32 refused = error == MBEDTLS_ERR_X509_CERT_VERIFY_FAILED ? mbedtls_ssl_get_verify_result(tls) : 0;
    usz length = 0; // of the reasons written so far

    // every bit is set when mbedTLS holds no result
    for (usz i = 0; refused != SDL_MAX_UINT32 && i < SDL_arraysize(REFUSALS); i++)
    {
        if ((refused & REFUSALS[i].flag) != 0)
        {
            int written = SDL_snprintf(retWords + length, size - length, "%s%s", length == 0 ? "the certificate is refused, as " : " and ", REFUSALS[i].words);
            length = SDL_min(length + (usz)SDL_max(written, 0), size - 1);
        }
    }
}

/// @brief Moves a TLS connection's handshake on, once its socket is connected.
static void NetTlsHandshake(NetConnection *connection)
{
    if (connection->tls == nullptr || connection->secured || connection->failed || connection->socket == nullptr || NET_GetConnectionStatus(connection->socket) != NET_SUCCESS)
    {
        return;
    }

    int result = mbedtls_ssl_handshake(connection->tls);

    if (result == 0)
    {
        connection->secured = true;
    }
    else if (result != MBEDTLS_ERR_SSL_WANT_READ && result != MBEDTLS_ERR_SSL_WANT_WRITE)
    {
        char message[sizeof(connection->error)];
        NetDescribeHandshake(connection->tls, result, message, sizeof(message));
        NetFailConnection(connection, "The TLS handshake failed: %s", message);
    }
}

#pragma endregion TLS

#pragma region Connections

/// @brief Lets go of a server, and frees it once nothing uses it.
static void NetReleaseServer(NetServer *server)
{
    if (--server->users > 0)
    {
        return;
    }

    if (server->tls != nullptr)
    {
        mbedtls_ssl_config_free(server->tls);
        SDL_free(server->tls);
    }

    mbedtls_x509_crt_free(&server->certificate);
    mbedtls_pk_free(&server->key);
    NET_DestroyServer(server->server);
    SDL_free(server);
}

/// @brief Sends each write of a connection at once (TCP_NODELAY), in place of holding a small one until the other side acknowledges the
/// last (Nagle's algorithm): a program that sends a small message while the other side has nothing to answer would wait for that
/// acknowledgement, which the system delays up to 40 ms (DESIGN 9).
static void NetSendAtOnce(NET_StreamSocket *socket)
{
    const int enabled = 1;
    setsockopt(socket->handle, IPPROTO_TCP, TCP_NODELAY, (const char *)&enabled, sizeof(enabled));
}

/// @brief Moves a connection on: makes its socket once its name resolves, then, for TLS, moves its handshake on.
static void NetAdvance(NetConnection *connection)
{
    NetTlsHandshake(connection);

    if (connection->socket != nullptr || connection->failed || connection->address == nullptr)
    {
        return;
    }

    NET_Status status = NET_GetAddressStatus(connection->address);

    if (status == NET_SUCCESS)
    {
        connection->socket = NET_CreateClient(connection->address, connection->port, 0);

        if (connection->socket == nullptr)
        {
            NetFailConnection(connection, "Cannot connect: %s", SDL_GetError());
        }
        else
        {
            NetSendAtOnce(connection->socket);
        }
    }
    else if (status == NET_FAILURE)
    {
        NetFailConnection(connection, "The host's name cannot be resolved: %s", SDL_GetError());
    }
}

#pragma region Watches

/// @brief How long the thread of a watch waits at most before it looks whether it must end, in milliseconds: stopping a watch waits
/// for it, as the socket must not close while the thread waits on its handle.
#define NET_WATCH_WAIT 20

static void NetWatchRelease(NetWatch *watch)
{
    if (SDL_AddAtomicInt(&watch->holders, -1) == 1)
    {
        SDL_DestroySemaphore(watch->told);
        SDL_free(watch);
    }
}

static void NetWatchStop(NetConnection *connection);

/// @brief On the main thread: tells the watch's function that something arrived, then lets the thread wait again. A TLS connection
/// that holds decrypted data that receive did not take is told again at the next pass, as its socket has nothing more to read.
static void NetArrive(void *data)
{
    NetWatch *watch = data;

    if (watch->connection != nullptr)
    {
        watch->Arrived();
    }

    // the function may have closed the connection, which stops the watch
    NetConnection *connection = watch->connection;

    if (connection != nullptr && connection->failed)
    {
        NetWatchStop(connection);
    }
    else if (connection != nullptr && connection->tls != nullptr && connection->secured && mbedtls_ssl_get_bytes_avail(connection->tls) > 0)
    {
        SDL_AddAtomicInt(&watch->holders, 1);

        if (ECS_RunOnMainThread(NetArrive, watch) != SHUResult_Ok)
        {
            NetWatchRelease(watch);
        }
    }

    SDL_SignalSemaphore(watch->told);
    NetWatchRelease(watch);
}

/// @brief The thread of a watch: waits until its socket has something to read, or closed, and tells the main thread; then waits until
/// the main thread has called the function, so what waits unread is told once for each pass of the main loop, not without end.
static int NetWatchRun(void *data)
{
    NetWatch *watch = data;

    while (SDL_GetAtomicInt(&watch->stop) == 0)
    {
        struct pollfd wanted = {.fd = watch->handle, .events = POLLIN};

        if (poll(&wanted, 1, NET_WATCH_WAIT) <= 0 || SDL_GetAtomicInt(&watch->stop) != 0)
        {
            continue;
        }

        SDL_AddAtomicInt(&watch->holders, 1);

        if (ECS_RunOnMainThread(NetArrive, watch) != SHUResult_Ok)
        {
            NetWatchRelease(watch);
            SDL_Delay(NET_WATCH_WAIT);
            continue;
        }

        while (SDL_GetAtomicInt(&watch->stop) == 0 && !SDL_WaitSemaphoreTimeout(watch->told, NET_WATCH_WAIT))
        {
        }
    }

    return 0;
}

static void NetWatchStart(NetConnection *connection);

/// @brief Moves on a watched connection whose host's name resolves, as nothing else may call it, until it has a socket or fails.
static void NetWatchResolve(void *data)
{
    NetConnection *connection = data;
    NetAdvance(connection);

    if (connection->socket != nullptr || connection->failed)
    {
        ECSTimer_Stop(&connection->watch->resolving);
        NetWatchStart(connection);
    }
}

/// @brief Starts the thread of a watch once its connection has a socket; until then a timer moves the connection on. A connection that
/// failed is told at once, so the watch's owner reads its status.
static void NetWatchStart(NetConnection *connection)
{
    NetWatch *watch = connection->watch;

    if (watch->thread != nullptr || watch->resolving != nullptr)
    {
        return;
    }

    if (connection->failed)
    {
        SDL_AddAtomicInt(&watch->holders, 1);

        if (ECS_RunOnMainThread(NetArrive, watch) != SHUResult_Ok)
        {
            NetWatchRelease(watch);
        }

        return;
    }

    if (connection->socket == nullptr)
    {
        if (ECSTimer_Start(NET.plugin, &watch->resolving, NET_WATCH_WAIT / 1000.0, true, NetWatchResolve, connection) != SHUResult_Ok)
        {
            ECS_LogError(NET.plugin, "A watch cannot wait for its connection: out of memory.");
        }

        return;
    }

    watch->handle = connection->socket->handle;
    watch->thread = SDL_CreateThread(NetWatchRun, "net watch", watch);

    if (watch->thread == nullptr)
    {
        ECS_LogError(NET.plugin, "A watch cannot start its thread: %s", SDL_GetError());
    }
}

/// @brief Stops a connection's watch, if it has one, before its socket closes: its thread ends, and the calls that wait for the main
/// thread call nothing.
static void NetWatchStop(NetConnection *connection)
{
    NetWatch *watch = connection->watch;

    if (watch == nullptr)
    {
        return;
    }

    connection->watch = nullptr;
    watch->connection = nullptr;
    ECSTimer_Stop(&watch->resolving);
    SDL_SetAtomicInt(&watch->stop, 1);
    SDL_SignalSemaphore(watch->told);
    SDL_WaitThread(watch->thread, nullptr);
    ECSService_ReleaseCallback((ECSFunction)watch->Arrived);
    NetWatchRelease(watch);
}

static bool NetWatchConnection(void *connectionHandle, NetArrivedFunction Arrived, const char **retError)
{
    NetConnection *connection = connectionHandle;
    *retError = nullptr;

    if (!ECS_Check(NET.plugin, Arrived != nullptr, "A watch needs an arrived function."))
    {
        return false;
    }

    // watching again replaces the function
    NetWatchStop(connection);
    NetWatch *watch = SDL_calloc(1, sizeof(NetWatch));
    SDL_Semaphore *told = watch != nullptr ? SDL_CreateSemaphore(0) : nullptr;

    if (told == nullptr)
    {
        SDL_free(watch);
        ECSService_ReleaseCallback((ECSFunction)Arrived);
        ECS_Fail(NET.plugin, retError, "out of memory");
        return false;
    }

    watch->connection = connection;
    watch->Arrived = Arrived;
    watch->told = told;
    SDL_SetAtomicInt(&watch->holders, 1);
    connection->watch = watch;
    NetAdvance(connection);
    NetWatchStart(connection);
    return true;
}

#pragma endregion Watches

static void NetConnectionDestroy(void *object);

static void *NetConnect(const char *host, i32 port, const char **retError)
{
    *retError = nullptr;

    if (!NetCheckPort(port, 1))
    {
        return nullptr;
    }

    NetConnection *connection = SDL_calloc(1, sizeof(NetConnection));

    if (connection == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        return nullptr;
    }

    connection->port = (u16)port;
    connection->address = NET_ResolveHostname(host);

    if (connection->address == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "The host's name cannot start to resolve: %s", SDL_GetError());
        NetConnectionDestroy(connection);
        return nullptr;
    }

    return connection;
}

static void NetConnectionDestroy(void *object)
{
    NetConnection *connection = object;
    NetWatchStop(connection);

    if (connection->tls != nullptr)
    {
        mbedtls_ssl_free(connection->tls);
        SDL_free(connection->tls);
    }

    NET_DestroyStreamSocket(connection->socket);
    NET_UnrefAddress(connection->address);
    SDL_free(connection->received);

    if (connection->acceptedBy != nullptr)
    {
        NetReleaseServer(connection->acceptedBy);
    }

    SDL_free(connection);
}

// a TLS connection checks the server's certificate against the name it was asked for
static void *NetConnectTls(const char *host, i32 port, const char **retError)
{
    *retError = nullptr;
    NetConnection *connection = NetCheckPort(port, 1) && NetTlsStart(retError) ? NetConnect(host, port, retError) : nullptr;

    if (connection == nullptr)
    {
        return nullptr;
    }

    if (!NetAddTls(connection, &NET.tlsConfig))
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        NetConnectionDestroy(connection);
        return nullptr;
    }

    if (mbedtls_ssl_set_hostname(connection->tls, host) != 0)
    {
        NetFailConnection(connection, "The host's name is not one TLS can check.");
    }

    return connection;
}

static i32 NetStatus(void *connectionHandle)
{
    NetConnection *connection = connectionHandle;

    NetAdvance(connection);

    if (connection->failed || (connection->socket == nullptr && connection->address == nullptr))
    {
        return NetState_Failed;
    }

    if (connection->socket == nullptr)
    {
        return NetState_Waiting;
    }

    switch (NET_GetConnectionStatus(connection->socket))
    {
    case NET_SUCCESS:
        // a TLS connection waits for its handshake
        return connection->tls == nullptr || connection->secured ? NetState_Connected : NetState_Waiting;
    case NET_WAITING:
        return NetState_Waiting;
    default:
        NetFailConnection(connection, "Cannot connect: %s", SDL_GetError());
        return NetState_Failed;
    }
}

static const char *NetError(void *connectionHandle)
{
    NetConnection *connection = connectionHandle;

    NetAdvance(connection);
    return connection->error;
}

static bool NetSend(void *connectionHandle, SHUSlice data, const char **retError)
{
    NetConnection *connection = connectionHandle;
    *retError = nullptr;

    NetAdvance(connection);

    if (!ECS_Check(NET.plugin, data.size <= (usz)SDL_MAX_SINT32, "More than 2 GiB is sent at once."))
    {
        return false;
    }

    if (connection->failed)
    {
        ECS_Fail(NET.plugin, retError, "%s", connection->error);
        return false;
    }

    // TLS encrypts the data into records, which the socket queues; nothing goes before the handshake is done
    if (connection->socket == nullptr || (connection->tls != nullptr && !connection->secured))
    {
        ECS_Fail(NET.plugin, retError, "It is not connected yet.");
        return false;
    }

    if (connection->tls == nullptr && !NET_WriteToStreamSocket(connection->socket, data.data, (int)data.size))
    {
        NetFailConnection(connection, "Cannot send: %s", SDL_GetError());
    }

    for (usz sent = 0; connection->tls != nullptr && !connection->failed && sent < data.size;)
    {
        int result = mbedtls_ssl_write(connection->tls, (const u8 *)data.data + sent, data.size - sent);

        if (result < 0)
        {
            NetFailConnection(connection, "Cannot send: TLS failed");
        }

        sent += result > 0 ? (usz)result : 0;
    }

    if (connection->failed)
    {
        ECS_Fail(NET.plugin, retError, "%s", connection->error);
        return false;
    }

    return true;
}

/// @brief Reads what arrived on a connection into a buffer.
/// @return How many bytes it read, 0 when none arrived, or -1 once the other side closed.
static int NetRead(NetConnection *connection, u8 *buffer, i32 maxBytes)
{
    if (connection->tls == nullptr)
    {
        return NET_ReadFromStreamSocket(connection->socket, buffer, maxBytes);
    }

    // TLS gives what it decrypted; nothing yet is not an error, and the other side's close is
    int count = mbedtls_ssl_read(connection->tls, buffer, (usz)maxBytes);
    return count == MBEDTLS_ERR_SSL_WANT_READ || count == MBEDTLS_ERR_SSL_WANT_WRITE ? 0 : count == 0 ? -1
                                                                                                      : count;
}

static SHUSlice NetReceive(void *connectionHandle, i32 maxBytes, const char **retError)
{
    NetConnection *connection = connectionHandle;
    *retError = nullptr;

    NetAdvance(connection);
    SDL_free(connection->received);
    connection->received = nullptr;

    bool ready = connection->socket != nullptr && !connection->failed && (connection->tls == nullptr || connection->secured);

    if (!ECS_Check(NET.plugin, maxBytes > 0, "maxBytes is %d, not above 0.", (int)maxBytes) || !ready)
    {
        return cs(nullptr, 0);
    }

    u8 *buffer = SDL_malloc((usz)maxBytes);

    if (buffer == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        return cs(nullptr, 0);
    }

    int count = NetRead(connection, buffer, maxBytes);

    // a connection that the other side closed is failed from then on
    if (count < 0)
    {
        NetFailConnection(connection, "The other side closed the connection.");
        count = 0;
    }

    connection->received = buffer;
    return cs(buffer, (usz)count);
}

static void NetClose(void *connectionHandle)
{
    NetConnection *connection = connectionHandle;

    NetWatchStop(connection);
    NET_DestroyStreamSocket(connection->socket);
    connection->socket = nullptr;
    NetFailConnection(connection, "It was closed.");
}

#pragma endregion Connections

#pragma region Servers

/// @brief Resolves a host's name or address, waiting up to a second.
/// @return The address, to let go of with NET_UnrefAddress, or nullptr if it does not resolve.
static NET_Address *NetResolveNow(const char *host)
{
    NET_Address *address = NET_ResolveHostname(host);

    if (address != nullptr && NET_WaitUntilResolved(address, 1000) != NET_SUCCESS)
    {
        NET_UnrefAddress(address);
        return nullptr;
    }

    return address;
}

/// @brief Waits for TCP connections on a port of one address, or of every address for an empty host, with SDL_net, which listens on every
/// family of addresses at once and fails if one is missing, such as IPv6; then on 0.0.0.0, every IPv4 address, alone.
/// @param reuse Whether the port may be taken while an old connection of it closes; never while probing, since Windows then shares a port that
/// another program listens on.
/// @return The server, or nullptr with why in SDL_GetError.
static NET_Server *NetCreateServer(const char *host, u16 port, bool reuse)
{
    SDL_PropertiesID properties = SDL_CreateProperties();
    (void)SDL_SetBooleanProperty(properties, NET_PROP_SERVER_REUSEADDR_BOOLEAN, reuse);
    NET_Address *address = host[0] == '\0' ? nullptr : NetResolveNow(host);
    NET_Server *server = nullptr;

    if (host[0] == '\0' || address != nullptr)
    {
        server = NET_CreateServer(address, port, properties);
    }
    else
    {
        SDL_SetError("the host '%s' does not resolve", host);
    }

    if (server == nullptr && host[0] == '\0')
    {
        address = NetResolveNow("0.0.0.0");
        server = address == nullptr ? nullptr : NET_CreateServer(address, port, properties);
    }

    if (address != nullptr)
    {
        NET_UnrefAddress(address);
    }

    SDL_DestroyProperties(properties);
    return server;
}

// SDL_net does not tell which port the system chose for port 0, so the plugin chooses: it tries ports of the range that IANA leaves for this,
// 49152 to 65535, at random, until one is free
#define NET_FREE_PORT_TRIES 64

static void *NetListen(const char *host, i32 port, const char **retError)
{
    *retError = nullptr;

    if (!NetCheckPort(port, 0))
    {
        return nullptr;
    }

    NetServer *server = SDL_calloc(1, sizeof(NetServer));

    if (server == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        return nullptr;
    }

    mbedtls_x509_crt_init(&server->certificate);
    mbedtls_pk_init(&server->key);
    server->users = 1;

    for (i32 attempt = 0; attempt < (port == 0 ? NET_FREE_PORT_TRIES : 1) && server->server == nullptr; attempt++)
    {
        server->port = port == 0 ? (u16)(49152 + SDL_rand(16384)) : (u16)port;
        server->server = NetCreateServer(host, server->port, port != 0);
    }

    if (server->server == nullptr)
    {
        if (port == 0)
        {
            ECS_Fail(NET.plugin, retError, "Cannot listen on a free port: %s", SDL_GetError());
        }
        else
        {
            ECS_Fail(NET.plugin, retError, "Cannot listen on port %d: %s", (int)port, SDL_GetError());
        }
        NetReleaseServer(server);
        return nullptr;
    }

    return server;
}

static i32 NetServerPort(void *serverHandle)
{
    return ((NetServer *)serverHandle)->port;
}

/// @brief Gives a server the configuration of TLS, with a certificate and its key from PEM files.
/// @return false if the server cannot use them, with why in retError.
static bool NetAddServerTls(NetServer *server, const char *certificatePath, const char *keyPath, const char **retError)
{
    server->tls = SDL_malloc(sizeof(mbedtls_ssl_config));

    if (server->tls == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        return false;
    }

    mbedtls_ssl_config_init(server->tls);

    if (mbedtls_x509_crt_parse_file(&server->certificate, certificatePath) != 0)
    {
        ECS_Fail(NET.plugin, retError, "The certificate '%s' cannot be read.", certificatePath);
        return false;
    }

    if (mbedtls_pk_parse_keyfile(&server->key, keyPath, nullptr, mbedtls_ctr_drbg_random, &NET.random) != 0)
    {
        ECS_Fail(NET.plugin, retError, "The key '%s' cannot be read.", keyPath);
        return false;
    }

    // with another key, each client's handshake would fail, with no word of the key
    if (mbedtls_pk_check_pair(&server->certificate.pk, &server->key, mbedtls_ctr_drbg_random, &NET.random) != 0)
    {
        ECS_Fail(NET.plugin, retError, "The key '%s' is not the one of the certificate '%s'.", keyPath, certificatePath);
        return false;
    }

    if (mbedtls_ssl_config_defaults(server->tls, MBEDTLS_SSL_IS_SERVER, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT) != 0 ||
        mbedtls_ssl_conf_own_cert(server->tls, &server->certificate, &server->key) != 0)
    {
        ECS_Fail(NET.plugin, retError, "TLS cannot start");
        return false;
    }

    mbedtls_ssl_conf_rng(server->tls, mbedtls_ctr_drbg_random, &NET.random);
    return true;
}

// a TLS server shows its certificate to the clients, and proves it with the certificate's key
static void *NetListenTls(const char *host, i32 port, const char *certificate, const char *key, const char **retError)
{
    *retError = nullptr;
    char *certificatePath = nullptr;
    char *keyPath = nullptr;
    bool found = ECSPath_GetFull(&certificatePath, certificate) == SHUResult_Ok && ECSPath_GetFull(&keyPath, key) == SHUResult_Ok;

    if (!found)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
    }

    NetServer *server = found && NetTlsStart(retError) ? NetListen(host, port, retError) : nullptr;

    if (server != nullptr && !NetAddServerTls(server, certificatePath, keyPath, retError))
    {
        NetReleaseServer(server);
        server = nullptr;
    }

    ECSPath_Free(certificatePath);
    ECSPath_Free(keyPath);
    return server;
}

// a TLS server's connection does its handshake as the client's does, and keeps the server's configuration while it lives
static void *NetAccept(void *serverHandle, const char **retError)
{
    NetServer *server = serverHandle;
    *retError = nullptr;

    NET_StreamSocket *socket = nullptr;

    if (server->server == nullptr || !NET_AcceptClient(server->server, &socket) || socket == nullptr)
    {
        return nullptr;
    }

    NetSendAtOnce(socket);

    NetConnection *connection = SDL_calloc(1, sizeof(NetConnection));

    if (connection == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        NET_DestroyStreamSocket(socket);
        return nullptr;
    }

    connection->socket = socket;

    if (server->tls == nullptr)
    {
        return connection;
    }

    if (!NetAddTls(connection, server->tls))
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        NetConnectionDestroy(connection);
        return nullptr;
    }

    connection->acceptedBy = server;
    server->users++;
    return connection;
}

/// @brief The Destroy function of the handle type net.server: it stops listening, and the server is freed once its TLS connections are.
static void NetServerDestroy(void *object)
{
    NetServer *server = object;
    NET_DestroyServer(server->server);
    server->server = nullptr;
    NetReleaseServer(server);
}

#pragma endregion Servers

#pragma region UDP

static void *NetOpenUdp(i32 port, const char **retError)
{
    *retError = nullptr;

    if (!NetCheckPort(port, 0))
    {
        return nullptr;
    }

    NetUdp *udp = SDL_calloc(1, sizeof(NetUdp));

    if (udp == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "out of memory");
        return nullptr;
    }

    // as for a server, IPv4 alone is tried when a family of addresses is missing
    u16 number = (u16)port;
    udp->socket = NET_CreateDatagramSocket(nullptr, number, 0);
    NET_Address *any = udp->socket == nullptr ? NetResolveNow("0.0.0.0") : nullptr;

    if (any != nullptr)
    {
        udp->socket = NET_CreateDatagramSocket(any, number, 0);
        NET_UnrefAddress(any);
    }

    if (udp->socket == nullptr)
    {
        ECS_Fail(NET.plugin, retError, "Cannot open a UDP socket on port %d: %s", port, SDL_GetError());
        SDL_free(udp);
        return nullptr;
    }

    return udp;
}

static void NetFreeDatagram(NetPendingDatagram *datagram)
{
    NET_UnrefAddress(datagram->address);
    SDL_free(datagram->data);
}

/// @brief Sends the waiting datagrams whose hosts resolved, in order; one whose host cannot be resolved is dropped.
static void NetUdpFlush(NetUdp *udp)
{
    usz done = 0;

    while (done < arrlenu(udp->pending))
    {
        NetPendingDatagram *datagram = &udp->pending[done];
        NET_Status status = NET_GetAddressStatus(datagram->address);

        if (status == NET_WAITING)
        {
            break;
        }

        if (status == NET_SUCCESS)
        {
            NET_SendDatagram(udp->socket, datagram->address, datagram->port, datagram->data, (int)datagram->size);
        }

        NetFreeDatagram(datagram);
        done++;
    }

    if (done > 0)
    {
        arrdeln(udp->pending, 0, done);
    }
}

/// @brief Gives a host's address, resolving it once per socket.
/// @return A reference the caller owns, or nullptr if the name cannot be resolved.
static NET_Address *NetUdpAddress(NetUdp *udp, const char *host)
{
    for (usz i = 0; i < NET_UDP_HOSTS; i++)
    {
        if (udp->hosts[i].host == nullptr || SDL_strcmp(udp->hosts[i].host, host) != 0)
        {
            continue;
        }

        // a host whose name failed to resolve is looked up again, as it may resolve now
        if (NET_GetAddressStatus(udp->hosts[i].address) != NET_FAILURE)
        {
            return NET_RefAddress(udp->hosts[i].address);
        }

        SDL_free(udp->hosts[i].host);
        NET_UnrefAddress(udp->hosts[i].address);
        udp->hosts[i].host = nullptr;
        udp->hosts[i].address = nullptr;
        break;
    }

    NET_Address *address = NET_ResolveHostname(host);
    char *copy = address == nullptr ? nullptr : SDL_strdup(host);

    if (copy != nullptr)
    {
        usz slot = udp->nextHost;
        udp->nextHost = (udp->nextHost + 1) % NET_UDP_HOSTS;
        SDL_free(udp->hosts[slot].host);
        NET_UnrefAddress(udp->hosts[slot].address);
        udp->hosts[slot].host = copy;
        udp->hosts[slot].address = NET_RefAddress(address);
    }

    return address;
}

static bool NetUdpSendTo(void *udpHandle, const char *host, i32 port, SHUSlice data, const char **retError)
{
    NetUdp *udp = udpHandle;
    *retError = nullptr;

    if (!NetCheckPort(port, 1) || !ECS_Check(NET.plugin, data.size <= (usz)SDL_MAX_SINT32, "A datagram is more than 2 GiB."))
    {
        return false;
    }

    u8 *copy = SDL_malloc(SDL_max(data.size, 1));
    NET_Address *address = copy == nullptr ? nullptr : NetUdpAddress(udp, host);

    if (address == nullptr)
    {
        ECS_Fail(NET.plugin, retError, copy == nullptr ? "out of memory" : "The host's name cannot start to resolve.");
        SDL_free(copy);
        return false;
    }

    // it waits behind the others, so that datagrams to a host leave in the order they were sent
    SDL_memcpy(copy, data.data, data.size);
    arrput(udp->pending, ((NetPendingDatagram){.address = address, .port = (u16)port, .data = copy, .size = data.size}));
    NetUdpFlush(udp);
    return true;
}

static SHUSlice NetUdpReceiveFrom(void *udpHandle, const char **retHost, i32 *retPort)
{
    NetUdp *udp = udpHandle;

    NetUdpFlush(udp);
    NET_DestroyDatagram(udp->received);
    udp->received = nullptr;
    *retHost = nullptr;
    *retPort = 0;

    if (!NET_ReceiveDatagram(udp->socket, &udp->received) || udp->received == nullptr)
    {
        return cs(nullptr, 0);
    }

    *retHost = NET_GetAddressString(udp->received->addr);
    *retPort = udp->received->port;
    return cs(udp->received->buf, (usz)udp->received->buflen);
}

static void NetUdpDestroy(void *object)
{
    NetUdp *udp = object;

    for (usz i = 0; i < arrlenu(udp->pending); i++)
    {
        NetFreeDatagram(&udp->pending[i]);
    }

    arrfree(udp->pending);

    for (usz i = 0; i < NET_UDP_HOSTS; i++)
    {
        SDL_free(udp->hosts[i].host);
        NET_UnrefAddress(udp->hosts[i].address);
    }

    NET_DestroyDatagram(udp->received);
    NET_DestroyDatagramSocket(udp->socket);
    SDL_free(udp);
}

#pragma endregion UDP

static void NetFree(void *data)
{
    (void)data;

    NetTlsStop();

    if (NET.netStarted)
    {
        NET_Quit();
    }

    SDL_zero(NET);
}

#pragma endregion Source Only

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    NET.plugin = plugin;

    // mbedTLS takes memory from SDL's allocator, as the core does
    mbedtls_platform_set_calloc_free(SDL_calloc, SDL_free);
    NET.netStarted = NET_Init();

    if (!NET.netStarted)
    {
        ECS_LogError(plugin, "Cannot start SDL_net: %s", SDL_GetError());
        return SHUResult_ErrInternal;
    }

    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "connection", NetConnectionDestroy), NetFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "server", NetServerDestroy), NetFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "udp", NetUdpDestroy), NetFree(nullptr););

    const struct
    {
        const char *name;
        ECSFunction function;
        const char *signature;
        const char *description;
    } functions[] = {
        {"connect", (ECSFunction)NetConnect, "handle<net.connection>(string host, int port, out string error)",
         "Start a TCP connection to a host and port\n"
         "@param host The host's name or address; it resolves in the background\n"
         "@param port The port, from 1 to 65535\n"
         "@param error Why there is no connection; nothing if there is\n"
         "@return The connection, whose status tells when it connects or fails, and error why it failed; nothing if it cannot start"},
        {"connectTLS", (ECSFunction)NetConnectTls, "handle<net.connection>(string host, int port, out string error)",
         "Start a TLS connection to a host and port, which checks the host's certificate against the system's trusted ones\n"
         "@param host The host's name or address; it resolves in the background, and the certificate must be for it\n"
         "@param port The port, from 1 to 65535\n"
         "@param error Why there is no connection; nothing if there is\n"
         "@return The connection, whose status is 1 once the handshake is done, and error why it failed; nothing if it or TLS cannot start"},
        {"status", (ECSFunction)NetStatus, "int(handle<net.connection> connection)",
         "Give a connection's state: 1 connected, and for TLS secured, 0 waiting, -1 failed or closed\n"
         "@param connection The connection\n"
         "@return 1 once it is connected, and for TLS its handshake done; 0 while it waits; -1 if it failed or closed"},
        {"error", (ECSFunction)NetError, "string(handle<net.connection> connection)",
         "Give why a connection failed or closed\n"
         "@param connection The connection\n"
         "@return Why it failed, as when its host's name cannot be resolved or its certificate is refused; empty while its status is not -1"},
        {"send", (ECSFunction)NetSend, "bool(handle<net.connection> connection, buffer data, out string error)",
         "Send data; it goes out in the background\n"
         "@param connection The connection\n"
         "@param data The bytes to send, at most 2 GiB; they are copied\n"
         "@param error Why the data is not sent, as when it is not connected yet or failed; nothing if it is\n"
         "@return True if the data is sent"},
        {"receive", (ECSFunction)NetReceive, "buffer(handle<net.connection> connection, int maxBytes, out string error)",
         "Take what has arrived, at most a number of bytes; nothing if nothing has\n"
         "@param connection The connection\n"
         "@param maxBytes The most bytes to take, above 0\n"
         "@param error Why nothing can be taken, as memory ran out; nothing otherwise, also when nothing has arrived\n"
         "@return What arrived, kept until the next receive on the connection; empty if nothing has"},
        {"watch", (ECSFunction)NetWatchConnection, "bool(handle<net.connection> connection, keep fn<void()> arrived, out string error)",
         "Watch a connection: arrived is called on the main thread when something arrives, so a plugin takes it at once, with no timer\n"
         "@param connection The connection; one whose host's name resolves is watched once it connects\n"
         "@param arrived Called on the main thread when data arrives, or the connection closes or fails, once for each pass of the main loop while what arrived is not taken; "
         "it replaces the function of an earlier watch, and closing the connection ends the watch\n"
         "@param error Why it cannot be watched, as memory ran out; nothing if it is\n"
         "@return True if it is watched"},
        {"close", (ECSFunction)NetClose, "void(handle<net.connection> connection)",
         "Close a connection\n"
         "@param connection The connection; its status is -1 after"},
        {"listen", (ECSFunction)NetListen, "handle<net.server>(string host, int port, out string error)",
         "Wait for TCP connections on a port of one address of this computer, or of every address\n"
         "@param host The address to listen on, such as 127.0.0.1 for this computer's programs only; empty for every address\n"
         "@param port The port, from 0 to 65535; 0 picks a free one, which port tells\n"
         "@param error Why it cannot listen; nothing if it does\n"
         "@return The server, or nothing if it cannot listen"},
        {"listenTLS", (ECSFunction)NetListenTls, "handle<net.server>(string host, int port, string certificate, string key, out string error)",
         "Wait for TLS connections on a port of one address of this computer, or of every address, with a certificate and its key from PEM files\n"
         "@param host The address to listen on, such as 127.0.0.1 for this computer's programs only; empty for every address\n"
         "@param port The port, from 0 to 65535; 0 picks a free one, which port tells\n"
         "@param certificate The path of the certificate's PEM file; a relative path starts at the executable's folder\n"
         "@param key The path of the private key's PEM file; a relative path starts at the executable's folder\n"
         "@param error Why it cannot listen; nothing if it does\n"
         "@return The server, or nothing if it cannot listen, or the certificate or key cannot be read, or the key is not the certificate's"},
        {"port", (ECSFunction)NetServerPort, "int(handle<net.server> server)",
         "Tell the port a server listens on, also the one that port 0 picked\n"
         "@param server The server, as listen or listenTLS gives it\n"
         "@return The port"},
        {"trust", (ECSFunction)NetTrust, "bool(string path, out string error)",
         "Trust the certificates of a PEM file too, beside the system's, for later TLS connections\n"
         "@param path The path of the PEM file; a relative path starts at the executable's folder\n"
         "@param error Why the file cannot be read; nothing if it is\n"
         "@return True if the certificates that can be read are trusted; the others are logged"},
        {"accept", (ECSFunction)NetAccept, "handle<net.connection>(handle<net.server> server, out string error)",
         "Take a connection that a server has, if any\n"
         "@param server The server, as listen or listenTLS gives it\n"
         "@param error Why a connection cannot be taken, as memory ran out; nothing otherwise, also when none waits\n"
         "@return A connection that a client made, or nothing if none waits"},
        {"udp", (ECSFunction)NetOpenUdp, "handle<net.udp>(int port, out string error)",
         "Open a UDP socket on a port of every address of this computer; port 0 picks a free one\n"
         "@param port The port, from 0 to 65535; 0 picks a free one\n"
         "@param error Why it cannot open; nothing if it does\n"
         "@return The socket, or nothing if it cannot open"},
        {"sendTo", (ECSFunction)NetUdpSendTo, "bool(handle<net.udp> socket, string host, int port, buffer data, out string error)",
         "Send a datagram to a host and port; it leaves once the host's name resolves, and may be lost on the way\n"
         "@param socket The UDP socket\n"
         "@param host The host's name or address; the socket keeps the last 8 it resolved\n"
         "@param port The host's port, from 1 to 65535\n"
         "@param data The datagram's bytes, at most 2 GiB; they are copied\n"
         "@param error Why it is not sent, as when the host's name cannot start to resolve; nothing if it is\n"
         "@return True if the datagram waits to leave"},
        {"receiveFrom", (ECSFunction)NetUdpReceiveFrom, "buffer(handle<net.udp> socket, out string host, out int port)",
         "Take a datagram that has arrived, with the address and port it came from; nothing if none has\n"
         "@param socket The UDP socket\n"
         "@param host The address the datagram came from, kept until the next receiveFrom; nothing if none has arrived\n"
         "@param port The port the datagram came from; 0 if none has arrived\n"
         "@return The datagram, kept until the next receiveFrom on the socket; empty if none has arrived"},
    };

    // a plugin whose Init fails is not destroyed, so it cleans up here
    const ECSPluginDesc desc = {.Destroy = NetFree};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc), NetFree(nullptr););

    for (usz i = 0; i < SDL_arraysize(functions); i++)
    {
        SHU_ReturnResult(ECSService_RegisterFunction(plugin, functions[i].name, functions[i].function, functions[i].signature, functions[i].description), NetFree(nullptr););
    }

    // Lua calls these on a handle, such as handle:status(...); C calls the functions themselves (OpenECS DESIGN 10.6)
    const struct
    {
        const char *type;
        const char *method;
        const char *function;
    } methods[] = {
        {"connection", "status", "status"},
        {"connection", "error", "error"},
        {"connection", "send", "send"},
        {"connection", "receive", "receive"},
        {"connection", "watch", "watch"},
        {"connection", "close", "close"},
        {"server", "accept", "accept"},
        {"server", "port", "port"},
        {"udp", "sendTo", "sendTo"},
        {"udp", "receiveFrom", "receiveFrom"},
    };

    for (usz i = 0; i < SDL_arraysize(methods); i++)
    {
        SHU_ReturnResult(ECSHandle_AddMethod(plugin, methods[i].type, methods[i].method, methods[i].function), NetFree(nullptr););
    }

    return SHUResult_Ok;
}
